import CryptoKit
import Foundation
import zlib

/// Pure verification of captured loose-object bytes. Neither the result nor a
/// matching digest grants path, object-installation, or repository authority.
/// The future publisher must retain/revalidate the exact compressed bytes bound
/// by compressedSHA256; this value does not authorize a later path reread.
enum NativeGitLooseBlobVerification {
    static let maximumContentBytes = 1_048_576
    // Deliberately bounded compatibility: pathological but legal zlib encodings
    // exceeding this allowance are refused, never retried with a larger budget.
    static let maximumCompressedBytes = maximumContentBytes + 65_536
    static let chunkBytes = 16_384

    enum Failure: Error, Equatable {
        case tooLarge, invalidExpectedDigest, invalidStream, contentMismatch
        case digestMismatch, decompressionFailed
    }

    struct Verified: Equatable, Sendable {
        let byteCount: Int
        let gitSHA1: Data
        /// SHA-256 of captured content, excluding the Git object header.
        let nativeSHA256: Data
        let compressedByteCount: Int
        let compressedSHA256: Data
        fileprivate init(byteCount: Int, gitSHA1: Data, nativeSHA256: Data,
                         compressedByteCount: Int, compressedSHA256: Data) {
            self.byteCount = byteCount; self.gitSHA1 = gitSHA1
            self.nativeSHA256 = nativeSHA256; self.compressedByteCount = compressedByteCount
            self.compressedSHA256 = compressedSHA256
        }
    }

    /// Requires one complete zlib-wrapped stream, including its checksum, with
    /// exact canonical `blob <decimal size>\0<captured bytes>` output. No gzip,
    /// raw deflate, preset dictionary, trailing bytes or concatenated streams.
    /// Input bounds precede buffer/decompressor allocation. Additional storage is
    /// one 16 KiB output buffer plus bounded SDK zlib state and hash/header state;
    /// no complete inflated copy is allocated. Every inflate call receives at
    /// most 16 KiB input and output, with cancellation checked between calls.
    static func verify(compressed: Data, capturedBytes: Data,
                       expectedGitSHA1: Data, expectedNativeSHA256: Data,
                       check: () throws -> Void = {}) throws -> Verified {
        try check()
        guard capturedBytes.count <= maximumContentBytes,
              compressed.count <= maximumCompressedBytes else { throw Failure.tooLarge }
        guard expectedGitSHA1.count == 20, expectedNativeSHA256.count == 32 else {
            throw Failure.invalidExpectedDigest
        }
        guard !compressed.isEmpty else { throw Failure.invalidStream }
        let header = Array("blob \(capturedBytes.count)\0".utf8)
        let expectedOutputBytes = header.count + capturedBytes.count
        var stream = z_stream()
        // inflateInit uses MAX_WBITS, admitting zlib framing only. The installed
        // SDK declares inflateInit_ rather than exposing the C function macro.
        guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw Failure.decompressionFailed
        }
        defer { inflateEnd(&stream) }
        var output = [UInt8](repeating: 0, count: chunkBytes)
        var objectHash = Insecure.SHA1(), contentHash = SHA256(), compressedHash = SHA256()
        var supplied = 0, decoded = 0
        return try compressed.withUnsafeBytes { inputRaw in
            try capturedBytes.withUnsafeBytes { contentRaw in
                let input = inputRaw.bindMemory(to: UInt8.self)
                let content = contentRaw.bindMemory(to: UInt8.self)
                while true {
                    try check()
                    if stream.avail_in == 0, supplied < compressed.count {
                        let count = min(chunkBytes, compressed.count - supplied)
                        stream.next_in = UnsafeMutablePointer(mutating: input.baseAddress!.advanced(by: supplied))
                        stream.avail_in = uInt(count)
                        compressedHash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: inputRaw[supplied..<(supplied + count)]))
                        supplied += count
                    }
                    let beforeInput = stream.total_in
                    let status: Int32 = output.withUnsafeMutableBytes { buffer in
                        stream.next_out = buffer.bindMemory(to: UInt8.self).baseAddress!
                        stream.avail_out = uInt(chunkBytes)
                        return inflate(&stream, Z_NO_FLUSH)
                    }
                    let produced = chunkBytes - Int(stream.avail_out)
                    // Reject expansion before retaining or hashing excess bytes.
                    // A single fixed output chunk is the maximum excess scratch.
                    guard produced <= expectedOutputBytes - decoded else { throw Failure.contentMismatch }
                    try output.withUnsafeBytes { buffer in
                        let bytes = buffer.bindMemory(to: UInt8.self)
                        for index in 0..<produced {
                            let position = decoded + index
                            let expected = position < header.count ? header[position] : content[position - header.count]
                            guard bytes[index] == expected else { throw Failure.contentMismatch }
                        }
                        objectHash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[..<produced]))
                        let contentStart = min(produced, max(0, header.count - decoded))
                        if contentStart < produced {
                            contentHash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[contentStart..<produced]))
                        }
                    }
                    decoded += produced
                    if status == Z_STREAM_END {
                        guard Int(stream.total_in) == compressed.count, stream.avail_in == 0,
                              decoded == expectedOutputBytes else { throw Failure.invalidStream }
                        try check()
                        let gitSHA1 = Data(objectHash.finalize()), nativeSHA256 = Data(contentHash.finalize())
                        guard gitSHA1 == expectedGitSHA1, nativeSHA256 == expectedNativeSHA256 else {
                            throw Failure.digestMismatch
                        }
                        return Verified(byteCount: capturedBytes.count, gitSHA1: gitSHA1,
                                        nativeSHA256: nativeSHA256, compressedByteCount: compressed.count,
                                        compressedSHA256: Data(compressedHash.finalize()))
                    }
                    guard status == Z_OK else {
                        if status == Z_MEM_ERROR || status == Z_STREAM_ERROR { throw Failure.decompressionFailed }
                        throw Failure.invalidStream
                    }
                    guard produced > 0 || stream.total_in > beforeInput else { throw Failure.invalidStream }
                }
            }
        }
    }
}
