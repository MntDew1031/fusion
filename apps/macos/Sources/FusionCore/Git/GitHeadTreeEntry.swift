import Foundation

/// One captured regular-file tree entry. Raw path bytes are identity, never a
/// display string or permission to open a path. Object IDs are 20 SHA-1 bytes,
/// matching the index entry projection and whole-file replacement contract.
public struct GitHeadTreeEntry: Equatable, Sendable {
    public let rawPath: Data
    public let mode: UInt32
    public let objectID: Data

    public static let maximumPathBytes = GitIndexValidation.maximumPathBytes
    /// Six mode bytes, two spaces, "blob", forty hex bytes, TAB and final NUL.
    public static let maximumBytes = maximumPathBytes + 54

    public enum Rejection: Error, Equatable, Sendable {
        case malformed, unsupported, tooLarge
    }

    /// The default `ls-tree -z --full-tree <captured-OID> -- <literal-path>`
    /// format: `<mode> <type> <object-id> TAB <raw-path> NUL`. Only the first
    /// TAB is metadata; later TAB/LF bytes are part of the path. Empty output
    /// means an absent entry ONLY after the caller proves successful complete
    /// process capture. Unborn HEAD, literal argv admission, fresh repository
    /// authority, blob existence and currentness are separate caller checks.
    public static func parse(_ data: Data, expectedPath: Data) throws -> GitHeadTreeEntry? {
        guard data.count <= maximumBytes, expectedPath.count <= maximumPathBytes else {
            throw Rejection.tooLarge
        }
        guard !expectedPath.isEmpty, !expectedPath.contains(0) else { throw Rejection.malformed }
        for component in expectedPath.split(separator: 47, omittingEmptySubsequences: false) {
            let lower = component.map { (65...90).contains($0) ? $0 + 32 : $0 }
            guard !component.isEmpty, lower != [46], lower != [46, 46],
                  lower != [46, 103, 105, 116] else { throw Rejection.malformed }
        }
        if data.isEmpty { return nil }
        // Copy only bounded input. Array indices are zero-based even when the
        // caller supplies a Data slice with a nonzero startIndex.
        let bytes = [UInt8](data)
        guard bytes.last == 0, !bytes.dropLast().contains(0),
              bytes.firstIndex(of: 9) == 52,
              bytes[6] == 32, bytes[11] == 32,
              bytes.count >= 55 else { throw Rejection.malformed }
        let path = Data(bytes[53..<(bytes.count - 1)])
        guard path == expectedPath else { throw Rejection.malformed }
        let mode: UInt32
        if bytes[..<6].elementsEqual("100644".utf8) { mode = 0o100644 }
        else if bytes[..<6].elementsEqual("100755".utf8) { mode = 0o100755 }
        else { throw Rejection.unsupported }
        guard bytes[7..<11].elementsEqual("blob".utf8) else { throw Rejection.unsupported }
        var objectID = Data()
        objectID.reserveCapacity(20)
        for index in stride(from: 12, to: 52, by: 2) {
            guard let high = nibble(bytes[index]), let low = nibble(bytes[index + 1]) else {
                throw Rejection.malformed
            }
            objectID.append(high * 16 + low)
        }
        // A null object ID is not a captured regular HEAD blob and must not
        // become a replacement accepted by the index-entry delta validator.
        guard objectID.contains(where: { $0 != 0 }) else { throw Rejection.malformed }
        return GitHeadTreeEntry(rawPath: path, mode: mode, objectID: objectID)
    }

    private static func nibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: return byte - 48
        case 65...70: return byte - 65 + 10
        case 97...102: return byte - 97 + 10
        default: return nil
        }
    }
}
