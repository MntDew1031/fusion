import Foundation

/// Wire bytes, not normalized display strings, identify Git paths. This value
/// grants no filesystem/argv authority; the native repository lease owns that.
public struct GitStatusPath: Hashable, Sendable {
    public let bytes: Data
    public var displayName: String { Self.escaped(bytes) }
    public var utf8String: String? { String(data: bytes, encoding: .utf8) }

    public static func escaped(_ data: Data) -> String {
        guard let text = String(data: data, encoding: .utf8) else {
            return data.map { byte in
                (32...126).contains(byte) && byte != 92 ? String(UnicodeScalar(byte)) : String(format: "\\x%02X", byte)
            }.joined()
        }
        return text.unicodeScalars.map { scalar in
            if scalar.value == 92 { return "\\\\" }
            if CharacterSet.controlCharacters.contains(scalar) || CharacterSet.illegalCharacters.contains(scalar)
                || scalar.properties.generalCategory == .format
                || scalar.value == 0x2028 || scalar.value == 0x2029 {
                return "\\u{\(String(scalar.value, radix: 16).uppercased())}"
            }
            return String(scalar)
        }.joined()
    }
}

public struct GitStatusEntry: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case ordinary, renamed, copied, unmerged, untracked, ignored }
    public let kind: Kind
    public let path: GitStatusPath
    public let originalPath: GitStatusPath?
    public let indexStatus: UInt8?
    public let worktreeStatus: UInt8?
    public let submodule: String?
    /// HEAD/index/worktree, or stages 1/2/3/worktree for conflicts.
    public let modes: [String]
    /// SHA-1 hex values in HEAD/index, or stages 1/2/3 for conflicts.
    public let objectIDs: [String]
    public let similarity: Int?
}

public struct GitStatusSnapshot: Equatable, Sendable {
    public enum Head: Equatable, Sendable { case unborn, commit(String) }
    public let head: Head
    /// nil denotes detached HEAD; names remain byte-exact.
    public let branch: Data?
    public let upstream: Data?
    public let ahead: UInt64?
    public let behind: UInt64?
    public let entries: [GitStatusEntry]
    public var hasChanges: Bool { entries.contains { $0.kind != .ignored } }
}

public enum GitStatusParseError: Error, Equatable, Sendable {
    case malformed, unsupported, tooLarge
}
