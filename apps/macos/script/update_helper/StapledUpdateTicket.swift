import CryptoKit
import Darwin
import Foundation
import Security

enum StapledUpdateTicket {
    private static let maximumSize = 4 * 1024 * 1024
    // The fingerprint of Apple's published Apple Root CA - G3 certificate.
    private static let appleRoot = "63343abfb89a6a03ebb57e9b3f5fa7be7c4f5c756f3017b3a8c488c3653e9179"
    private static let ticketSignerMarker = "1.2.840.113635.100.6.1.30"
    private static let ticketIssuerMarker = "1.2.840.113635.100.6.2.17"
    private static let invalid = GuardFailure("update has no valid stapled notarization ticket for its code signature")

    static func verify(_ bundle: String) throws {
        let bytes = try readTicket(bundle)
        let envelope = try parse(bytes)
        let expected = try codeDirectoryHash(bundle)
        guard stride(from: envelope.payloadStart + 24, to: envelope.signatureStart, by: 21)
            .contains(where: { Data(bytes[($0 + 1)..<($0 + 21)]) == expected }) else { throw invalid }
        try validateSignature(bytes, envelope)
    }

    private static func readTicket(_ bundle: String) throws -> [UInt8] {
        try GuardFS.directory(bundle.guardJoin("Contents")) { directory in
            let name = "CodeResources"
            let descriptor = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard descriptor >= 0 else { throw invalid }
            defer { close(descriptor) }
            let before = try GuardFS.statFD(descriptor)
            guard GuardFS.file(before), before.st_size > 0, before.st_size <= maximumSize else { throw invalid }
            let data = try GuardFS.read(descriptor, limit: maximumSize + 1)
            let after = try GuardFS.statAt(directory, name)
            guard data.count == before.st_size, GuardFS.id(before) == GuardFS.id(after),
                  before.st_size == after.st_size,
                  before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
                  before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else { throw invalid }
            return Array(data)
        }
    }

    private struct Envelope {
        let certificateBytes: Range<Int>
        let payloadStart: Int
        let signatureStart: Int
        let issuedAt: Date
    }

    // Apple has used this envelope for stapled apps. Unknown formats refuse
    // the update so the system assessment cannot substitute a cached ticket.
    private static func parse(_ bytes: [UInt8]) throws -> Envelope {
        guard bytes.count >= 16, bytes[0..<4].elementsEqual("s8ch".utf8),
              littleEndian(bytes, at: 4, count: 4) == 1 else { throw invalid }
        let endOfCertificates = 16 + Int(littleEndian(bytes, at: 8, count: 4))
        let payloadSize = Int(littleEndian(bytes, at: 12, count: 4))
        let endOfPayload = endOfCertificates + payloadSize
        guard endOfCertificates > 16, payloadSize >= 24, endOfPayload < bytes.count,
              bytes.count - endOfPayload <= 144,
              bytes[endOfCertificates..<(endOfCertificates + 4)].elementsEqual("g8tk".utf8),
              littleEndian(bytes, at: endOfCertificates + 4, count: 2) == 2,
              littleEndian(bytes, at: endOfCertificates + 6, count: 2) == 20,
              littleEndian(bytes, at: endOfCertificates + 12, count: 4) == 0 else { throw invalid }
        let count = Int(littleEndian(bytes, at: endOfCertificates + 8, count: 4))
        guard count > 0, count <= 100_000, 24 + count * 21 == payloadSize,
              stride(from: endOfCertificates + 24, to: endOfPayload, by: 21).allSatisfy({ bytes[$0] == 2 })
        else { throw invalid }
        let seconds = littleEndian(bytes, at: endOfCertificates + 16, count: 8)
        guard seconds >= 946684800, Double(seconds) <= Date().timeIntervalSince1970 + 300 else { throw invalid }
        return Envelope(certificateBytes: 16..<endOfCertificates, payloadStart: endOfCertificates,
                        signatureStart: endOfPayload, issuedAt: Date(timeIntervalSince1970: Double(seconds)))
    }

    private static func littleEndian(_ bytes: [UInt8], at offset: Int, count: Int) -> UInt64 {
        (0..<count).reduce(0) { $0 | UInt64(bytes[offset + $1]) << ($1 * 8) }
    }

    private static func validateSignature(_ bytes: [UInt8], _ envelope: Envelope) throws {
        let certSequence = try sequence(bytes, at: envelope.certificateBytes.lowerBound,
                                        limit: envelope.certificateBytes.upperBound)
        guard certSequence.upperBound == envelope.certificateBytes.upperBound else { throw invalid }
        var offset = certSequence.lowerBound
        var certificates: [SecCertificate] = []
        while offset < certSequence.upperBound {
            let cert = try sequence(bytes, at: offset, limit: certSequence.upperBound)
            guard certificates.count < 8,
                  let certificate = SecCertificateCreateWithData(nil, Data(bytes[offset..<cert.upperBound]) as CFData)
            else { throw invalid }
            certificates.append(certificate)
            offset = cert.upperBound
        }
        guard let leaf = certificates.first, authorizedSigner(leaf), let key = SecCertificateCopyKey(leaf),
              let attributes = SecKeyCopyAttributes(key) as? [String: Any],
              (attributes[kSecAttrKeyType as String] as? String) == (kSecAttrKeyTypeECSECPrimeRandom as String),
              (attributes[kSecAttrKeySizeInBits as String] as? Int) == 256 else { throw invalid }

        let signature = try sequence(bytes, at: envelope.signatureStart, limit: bytes.count)
        guard (bytes.count - envelope.signatureStart) % 4 == 0,
              bytes.count - signature.upperBound < 4,
              bytes[signature.upperBound...].allSatisfy({ $0 == 0 }),
              SecKeyVerifySignature(key, .ecdsaSignatureMessageX962SHA256,
                                    Data(bytes[..<envelope.signatureStart]) as CFData,
                                    Data(bytes[envelope.signatureStart..<signature.upperBound]) as CFData, nil)
        else { throw invalid }

        var result: SecTrust?
        guard SecTrustCreateWithCertificates(certificates as CFArray, SecPolicyCreateBasicX509(), &result) == errSecSuccess,
              let trust = result, SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustSetVerifyDate(trust, envelope.issuedAt as CFDate) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil),
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], chain.count == 3,
              hasMarker(chain[1], ticketIssuerMarker),
              SHA256.hash(data: SecCertificateCopyData(chain[2]) as Data).map({ String(format: "%02x", $0) }).joined() == appleRoot
        else { throw invalid }
    }

    private static func authorizedSigner(_ cert: SecCertificate) -> Bool {
        let keyUsage = kSecOIDKeyUsage as String
        guard let values = SecCertificateCopyValues(cert, [keyUsage] as CFArray, nil)
                as? [String: [String: Any]],
              let usage = values[keyUsage]?[kSecPropertyKeyValue as String] as? NSNumber,
              usage.uint32Value & 1 == 1, usage.uint32Value & (1 << 5) == 0
        else { return false }
        return hasMarker(cert, ticketSignerMarker)
    }

    private static func hasMarker(_ cert: SecCertificate, _ oid: String) -> Bool {
        let valueKey = kSecPropertyKeyValue as String
        guard let values = SecCertificateCopyValues(cert, [oid] as CFArray, nil) as? [String: [String: Any]],
              let extensionValues = values[oid]?[valueKey] as? [[String: Any]] else { return false }
        return extensionValues.contains { ($0[valueKey] as? Data) == Data([5, 0]) }
    }

    // Returns the content of one bounded DER SEQUENCE. Security.framework
    // validates the certificates and ECDSA signature itself.
    private static func sequence(_ bytes: [UInt8], at offset: Int, limit: Int) throws -> Range<Int> {
        guard limit - offset >= 2, bytes[offset] == 0x30 else { throw invalid }
        let marker = Int(bytes[offset + 1])
        let lengthBytes = marker < 128 ? 0 : marker - 128
        let start = offset + 2 + lengthBytes
        guard marker != 128, lengthBytes <= 3, start <= limit else { throw invalid }
        let length = lengthBytes == 0 ? marker
            : bytes[(offset + 2)..<start].reduce(0) { ($0 << 8) | Int($1) }
        guard length > 0, length <= limit - start,
              lengthBytes == 0 || (bytes[offset + 2] != 0 && length >= 128) else { throw invalid }
        return start..<(start + length)
    }

    private static func codeDirectoryHash(_ bundle: String) throws -> Data {
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: bundle) as CFURL, SecCSFlags(), &code) == errSecSuccess,
              let code, SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let fields = info as? [String: Any], let hash = fields[kSecCodeInfoUnique as String] as? Data,
              hash.count == 20 else { throw invalid }
        return hash
    }
}
