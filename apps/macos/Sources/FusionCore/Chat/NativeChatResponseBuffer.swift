import Foundation

/// A bounded value for visible provider text admitted by an external run owner.
/// This type performs no persistence, publication, ownership, or authorization.
public struct NativeChatResponseBuffer: Sendable {
    /// Immutable retained text state. A snapshot is unfinished response data; it
    /// is not provider completion and cannot grant tool or runtime authority.
    public struct Snapshot: Equatable, Sendable {
        public let sequence: UInt64
        public let content: String
        public let isTruncated: Bool

        fileprivate init(sequence: UInt64, content: String, isTruncated: Bool) {
            self.sequence = sequence
            self.content = content
            self.isTruncated = isTruncated
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.sequence == rhs.sequence &&
                lhs.isTruncated == rhs.isTruncated &&
                lhs.content.utf8.elementsEqual(rhs.content.utf8)
        }
    }

    public enum AppendOutcome: Equatable, Sendable {
        case unchanged
        case appended
        case overflowedAndFrozen
    }

    public enum Rejection: Error, Equatable, Sendable {
        case frozen
        case sequenceOverflow
    }

    public private(set) var snapshot: Snapshot
    public private(set) var isFrozen = false
    private var retainedUTF8Bytes = 0
    private let maximumUTF8Bytes: Int

    public init(maximumUTF8Bytes: Int = NativeChatLibraryLimits.maximumMessageBytes) {
        self.maximumUTF8Bytes = max(0, maximumUTF8Bytes)
        snapshot = Snapshot(sequence: 0, content: "", isTruncated: false)
    }

    /// Internal arithmetic-boundary seam. Public buffers always begin empty at
    /// sequence zero; no caller can inject retained text or a privileged state.
    init(initialSequence: UInt64) {
        maximumUTF8Bytes = NativeChatLibraryLimits.maximumMessageBytes
        snapshot = Snapshot(sequence: initialSequence, content: "", isTruncated: false)
    }

    /// Appends exact visible text. Overflow retains the longest Unicode-scalar
    /// prefix within the configured byte limit and irreversibly freezes further append admission.
    @discardableResult
    public mutating func append(_ visibleText: String) throws -> AppendOutcome {
        guard !isFrozen else { throw Rejection.frozen }
        guard !visibleText.isEmpty else { return .unchanged }
        guard snapshot.sequence < UInt64.max else { throw Rejection.sequenceOverflow }

        let remaining = maximumUTF8Bytes - retainedUTF8Bytes
        let incomingBytes = visibleText.utf8.count
        if incomingBytes <= remaining {
            var content = snapshot.content
            content.append(visibleText)
            snapshot = Snapshot(sequence: snapshot.sequence + 1, content: content, isTruncated: false)
            retainedUTF8Bytes += incomingBytes
            return .appended
        }
        var accepted = ""
        accepted.reserveCapacity(min(remaining, visibleText.utf8.count))
        var acceptedBytes = 0
        var overflowed = false
        for scalar in visibleText.unicodeScalars {
            let scalarBytes = Self.utf8Count(of: scalar)
            guard acceptedBytes <= remaining - scalarBytes else {
                overflowed = true
                break
            }
            accepted.unicodeScalars.append(scalar)
            acceptedBytes += scalarBytes
        }

        let nextSequence = snapshot.sequence + 1
        var content = snapshot.content
        content.append(accepted)
        snapshot = Snapshot(sequence: nextSequence, content: content, isTruncated: overflowed)
        retainedUTF8Bytes += acceptedBytes
        if overflowed {
            isFrozen = true
            return .overflowedAndFrozen
        }
        return .appended
    }

    /// Irreversibly closes append admission. Repeated Stop freezes are safe and
    /// return the same retained snapshot without advancing its append sequence.
    @discardableResult
    public mutating func freeze() -> Snapshot {
        isFrozen = true
        return snapshot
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
