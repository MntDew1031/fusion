import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeGitIndexRetentionManifestTests: XCTestCase {
    typealias M = NativeGitIndexRetentionManifest
    typealias C = NativeGitIndexRetentionCodec
    typealias R = NativeGitIndexJournalRecord

    func testCanonicalTerminalManifestsRoundTripForAllSupportedGraphs() throws {
        for prepared in [false, true] {
            for original in [false, true] {
                let manifest = try make(prepared: prepared, original: original)
                let bytes = try C.encode(manifest)
                XCTAssertEqual(try C.decode(bytes), manifest)
                XCTAssertEqual(try C.encode(C.decode(bytes)), bytes)
            }
        }
        let committed = try make(committed: true, prepared: true, original: true)
        XCTAssertEqual(try C.decode(C.encode(committed)), committed)
    }

    func testOnlyExactDeletionPrefixesAreAccepted() throws {
        let manifest = try make(prepared: true, original: true)
        let order = manifest.removalOrder
        for count in 0...order.count {
            XCTAssertEqual(try manifest.remainingPrefix(names: Set(order.dropFirst(count))), count)
        }
        var hole = Set(order); hole.remove("intent.bin")
        XCTAssertThrowsError(try manifest.remainingPrefix(names: hole))
        XCTAssertThrowsError(try manifest.remainingPrefix(names: ["unknown"]))
        XCTAssertTrue(order.contains("candidate.index")); XCTAssertTrue(order.contains("original.index"))
    }

    func testAllocatedPreparedAndUnsynchronizedCommitNeverAuthorizeRetentionCleanup() throws {
        let valid = try make(committed: true, prepared: true)
        for state in 0..<3 {
            var records = valid.records
            records.removeValue(forKey: "committed.bin")
            if state == 0 { records.removeValue(forKey: "prepared.bin") }
            if state == 2, case .committed(let old) = try NativeGitIndexJournalCodec.decode(valid.records["committed.bin"]!) {
                records["committed.bin"] = try NativeGitIndexJournalCodec.encode(.committed(.init(operationID: old.operationID,
                    preparedSHA256: old.preparedSHA256, installedIdentity: old.installedIdentity, namespaceSynchronized: false)))
            }
            let bad = M(version: 1, operationID: valid.operationID, rootIdentity: valid.rootIdentity,
                attemptIdentity: valid.attemptIdentity, records: records, files: valid.files)
            XCTAssertThrowsError(try C.encode(bad))
        }
    }

    func testIdentityAndOperationSubstitutionRefuse() throws {
        let valid = try make()
        let foreign = try identity(type: S_IFDIR, inode: 4, device: 9)
        XCTAssertThrowsError(try C.encode(M(version: 1, operationID: UUID(), rootIdentity: valid.rootIdentity,
            attemptIdentity: valid.attemptIdentity, records: valid.records, files: valid.files)))
        XCTAssertThrowsError(try C.encode(M(version: 1, operationID: valid.operationID, rootIdentity: foreign,
            attemptIdentity: valid.attemptIdentity, records: valid.records, files: valid.files)))
    }

    func testMissingExtraAndChangedFileBindingsRefuse() throws {
        let valid = try make()
        for kind in 0..<3 {
            var files = valid.files
            if kind == 0 { files.removeValue(forKey: "candidate.index") }
            if kind == 1 { files["extra"] = files["candidate.index"] }
            if kind == 2 {
                var metadata = stat(); metadata.st_dev = 1; metadata.st_ino = 55
                metadata.st_mode = S_IFREG | 0o600; metadata.st_nlink = 1; metadata.st_size = 32
                files["candidate.index"] = M.File(.init(metadata: try ProjectContentMetadata(metadata), sha256: Data(repeating: 0, count: 32)))
            }
            XCTAssertThrowsError(try C.encode(M(version: 1, operationID: valid.operationID, rootIdentity: valid.rootIdentity,
                attemptIdentity: valid.attemptIdentity, records: valid.records, files: files)))
        }
    }

    func testTruncationCorruptionAndOversizedEnvelopeRefuse() throws {
        let encoded = try C.encode(make())
        for count in [0, 8, 43, encoded.count - 1] { XCTAssertThrowsError(try C.decode(encoded.prefix(count))) }
        var corrupt = encoded; corrupt[20] ^= 1
        XCTAssertThrowsError(try C.decode(corrupt))
        XCTAssertThrowsError(try C.decode(Data(repeating: 0, count: C.maximumBytes + 1)))
    }

    func testUnknownVersionAndNoncanonicalEnvelopeRefuse() throws {
        let valid = try make()
        XCTAssertThrowsError(try C.encode(M(version: 2, operationID: valid.operationID, rootIdentity: valid.rootIdentity,
            attemptIdentity: valid.attemptIdentity, records: valid.records, files: valid.files)))
        let encoded = try C.encode(valid), body = encoded.subdata(in: 12..<(encoded.count - 32))
        let altered = Data(" ".utf8) + body
        var envelope = encoded.prefix(8)
        let count = UInt32(altered.count)
        for shift in stride(from: 0, to: 32, by: 8) { envelope.append(UInt8(truncatingIfNeeded: count >> shift)) }
        envelope.append(altered); envelope.append(Data(SHA256.hash(data: envelope)))
        XCTAssertThrowsError(try C.decode(envelope)) { XCTAssertEqual($0 as? C.Failure, .noncanonical) }
    }

    private func identity(type: mode_t, inode: ino_t, device: dev_t = 1) throws -> Data {
        var metadata = stat(); metadata.st_dev = device; metadata.st_ino = inode; metadata.st_mode = type
        return try ProjectDescriptorIdentity(metadata: metadata).fileIdentity.bytes
    }
    private func make(committed: Bool = false, prepared: Bool = false, original: Bool = false) throws -> M {
        let id = UUID(), payload = Data(repeating: 7, count: 32)
        let link = R.Payload(byteCount: 32, sha256: NativeGitIndexJournalCodec.digest(payload))
        let indexIdentity = try identity(type: S_IFREG, inode: 10)
        let intent = R.Intent(operationID: id, generation: UUID(), profileID: UUID(), projectID: UUID(),
            rootIdentity: try identity(type: S_IFDIR, inode: 1), gitIdentity: try identity(type: S_IFDIR, inode: 2),
            action: .unstage, rawPath: Data("saved.txt".utf8), capturedHead: nil,
            original: original ? .init(identity: indexIdentity, payload: link) : nil, candidate: link, plannedBlob: nil)
        let intentBytes = try NativeGitIndexJournalCodec.encode(.intent(intent))
        var records = ["intent.bin": intentBytes]
        var preparedHash: Data?
        if prepared {
            let bytes = try NativeGitIndexJournalCodec.encode(.prepared(.init(operationID: id,
                intentSHA256: NativeGitIndexJournalCodec.digest(intentBytes), lockIdentity: indexIdentity, verifiedBlob: nil)))
            records["prepared.bin"] = bytes; preparedHash = NativeGitIndexJournalCodec.digest(bytes)
        }
        if committed {
            records["committed.bin"] = try NativeGitIndexJournalCodec.encode(.committed(.init(operationID: id,
                preparedSHA256: preparedHash!, installedIdentity: indexIdentity, namespaceSynchronized: true)))
        } else {
            records["aborted.bin"] = try NativeGitIndexJournalCodec.encode(.aborted(.init(operationID: id,
                intentSHA256: NativeGitIndexJournalCodec.digest(intentBytes), preparedSHA256: preparedHash, cleanupCompleted: true)))
        }
        var rawFiles = records; rawFiles["candidate.index"] = payload
        if original { rawFiles["original.index"] = payload }
        var files: [String: M.File] = [:]
        for (offset, pair) in rawFiles.sorted(by: { $0.key < $1.key }).enumerated() {
            var metadata = stat(); metadata.st_dev = 1; metadata.st_ino = ino_t(20 + offset)
            metadata.st_mode = S_IFREG | 0o600; metadata.st_nlink = 1; metadata.st_size = off_t(pair.value.count)
            files[pair.key] = M.File(.init(metadata: try ProjectContentMetadata(metadata), sha256: NativeGitIndexJournalCodec.digest(pair.value)))
        }
        return M(version: 1, operationID: id, rootIdentity: try identity(type: S_IFDIR, inode: 3),
            attemptIdentity: try identity(type: S_IFDIR, inode: 4), records: records, files: files)
    }
}
