import Foundation

/// An exact slice of one supplied source. The byte range is half-open and is
/// measured in supplied UTF-8 bytes, including any request-only projection.
/// The message ID and role retain the canonical source identity.
public struct NativeChatArchiveMessageFragment: Equatable, Sendable {
    public let messageID: UUID
    public let role: NativeChatMessageRole
    public let ordinal: Int
    public let byteRange: Range<Int>
    public let content: String

    fileprivate init(messageID: UUID, role: NativeChatMessageRole, ordinal: Int,
                     byteRange: Range<Int>, content: String) {
        self.messageID = messageID
        self.role = role
        self.ordinal = ordinal
        self.byteRange = byteRange
        self.content = content
    }
}

public enum NativeChatArchiveMessageScalarChunkerError: Error, Equatable, Sendable {
    case invalidPayloadCapacity
    case scalarExceedsPayloadCapacity(byteOffset: Int, scalarUTF8Bytes: Int)
}

/// Pure payload splitting for later bounded archive-summary planning. The
/// caller must separately reserve request framing, prior summary and output.
public enum NativeChatArchiveMessageScalarChunker {
    public static func split(_ message: NativeChatMessageRecord,
                             maximumPayloadUTF8Bytes: Int) throws -> [NativeChatArchiveMessageFragment] {
        try split(messageID: message.id, role: message.role, content: message.content,
                  maximumPayloadUTF8Bytes: maximumPayloadUTF8Bytes)
    }

    /// Request-only projections can exceed canonical message storage limits.
    /// Ranges describe these supplied bytes; callers retain canonical provenance.
    public static func split(messageID: UUID, role: NativeChatMessageRole, content source: String,
                             maximumPayloadUTF8Bytes: Int) throws -> [NativeChatArchiveMessageFragment] {
        guard !source.isEmpty, maximumPayloadUTF8Bytes > 0 else {
            throw NativeChatArchiveMessageScalarChunkerError.invalidPayloadCapacity
        }

        var fragments: [NativeChatArchiveMessageFragment] = []
        var content = ""
        var fragmentStart = 0
        var fragmentBytes = 0

        for scalar in source.unicodeScalars {
            let scalarBytes = utf8Count(of: scalar)
            guard scalarBytes <= maximumPayloadUTF8Bytes else {
                throw NativeChatArchiveMessageScalarChunkerError.scalarExceedsPayloadCapacity(
                    byteOffset: fragmentStart + fragmentBytes, scalarUTF8Bytes: scalarBytes)
            }
            if fragmentBytes > maximumPayloadUTF8Bytes - scalarBytes {
                fragments.append(NativeChatArchiveMessageFragment(
                    messageID: messageID, role: role, ordinal: fragments.count,
                    byteRange: fragmentStart..<(fragmentStart + fragmentBytes), content: content))
                fragmentStart += fragmentBytes
                fragmentBytes = 0
                content = ""
            }
            content.unicodeScalars.append(scalar)
            fragmentBytes += scalarBytes
        }

        // NativeChatMessageRecord requires nonempty content.
        fragments.append(NativeChatArchiveMessageFragment(
            messageID: messageID, role: role, ordinal: fragments.count,
            byteRange: fragmentStart..<(fragmentStart + fragmentBytes), content: content))
        return fragments
    }

    private static func utf8Count(of scalar: Unicode.Scalar) -> Int {
        switch scalar.value {
        case 0...0x7f: 1
        case 0x80...0x7ff: 2
        case 0x800...0xffff: 3
        default: 4
        }
    }
}
