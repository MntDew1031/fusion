import Foundation

/// Inert text choices, never a write or approval capability. The caller must
/// prepare and approve the selected bytes against its original native binding.
public struct NativeAgentMutationHunkPlan: Equatable, Sendable {
    public static let maximumBytes = 262_144
    private static let optimalDiffLineLimit = 2_048

    public enum Failure: Error, Equatable { case tooLarge, invalidText, invalidSelection }

    public struct Hunk: Equatable, Sendable, Identifiable {
        public let id: Int
        public let originalLines: Range<Int>
        public let proposedLines: Range<Int>
        public let originalBytes: Data
        public let proposedBytes: Data
        fileprivate let originalByteRange: Range<Int>
    }

    public let hunks: [Hunk]
    private let original: Data

    public init(originalText: String, proposedText: String) throws {
        let original = Data(originalText.utf8), proposed = Data(proposedText.utf8)
        guard original.count <= Self.maximumBytes, proposed.count <= Self.maximumBytes else { throw Failure.tooLarge }
        guard !original.contains(0), !proposed.contains(0) else { throw Failure.invalidText }
        let before = Self.lines(original), after = Self.lines(proposed)
        let (removed, inserted) = Self.changedLines(before: before, after: after)
        var oldLine = 0, newLine = 0, oldByte = 0
        var hunks: [Hunk] = []
        while oldLine < before.count || newLine < after.count {
            if removed.contains(oldLine) || inserted.contains(newLine) {
                let oldStart = oldLine, newStart = newLine, byteStart = oldByte
                var oldBytes = Data(), newBytes = Data()
                while removed.contains(oldLine) {
                    oldBytes.append(before[oldLine]); oldByte += before[oldLine].count; oldLine += 1
                }
                while inserted.contains(newLine) {
                    newBytes.append(after[newLine]); newLine += 1
                }
                hunks.append(.init(id: hunks.count, originalLines: oldStart..<oldLine,
                    proposedLines: newStart..<newLine, originalBytes: oldBytes, proposedBytes: newBytes,
                    originalByteRange: byteStart..<oldByte))
            } else {
                assert(oldLine < before.count && newLine < after.count && before[oldLine] == after[newLine])
                oldByte += before[oldLine].count; oldLine += 1; newLine += 1
            }
        }
        self.original = original; self.hunks = hunks
    }

    public func selectedText(hunkIDs: Set<Int>) throws -> String {
        guard !hunkIDs.isEmpty, hunkIDs.allSatisfy({ hunks.indices.contains($0) }) else { throw Failure.invalidSelection }
        var result = Data(), cursor = 0
        for hunk in hunks where hunkIDs.contains(hunk.id) {
            result.append(original[cursor..<hunk.originalByteRange.lowerBound])
            result.append(hunk.proposedBytes)
            cursor = hunk.originalByteRange.upperBound
        }
        result.append(original[cursor...])
        guard result.count <= Self.maximumBytes else { throw Failure.tooLarge }
        return String(decoding: result, as: UTF8.self)
    }

    private static func changedLines(before: [Data], after: [Data]) -> (Set<Int>, Set<Int>) {
        var removed = Set<Int>(), inserted = Set<Int>()
        // Data equality preserves canonically equivalent but byte-distinct text.
        if max(before.count, after.count) <= optimalDiffLineLimit {
            for change in after.difference(from: before) {
                switch change {
                case .remove(let offset, _, _): removed.insert(offset)
                case .insert(let offset, _, _): inserted.insert(offset)
                }
            }
            return (removed, inserted)
        }

        // Prefer nearby exact anchors in longer files so repetitive input cannot
        // make planning quadratic.
        let beforeOffsets = Dictionary(grouping: before.indices, by: { before[$0] })
        let afterOffsets = Dictionary(grouping: after.indices, by: { after[$0] })
        var old = 0, new = 0
        while old < before.count, new < after.count {
            if before[old] == after[new] {
                old += 1
                new += 1
                continue
            }
            let deletionEnd = nextOffset(after[new], beyond: old, in: beforeOffsets)
            let insertionEnd = nextOffset(before[old], beyond: new, in: afterOffsets)
            if let deletionEnd, insertionEnd.map({ deletionEnd - old <= $0 - new }) ?? true {
                removed.formUnion(old..<deletionEnd)
                old = deletionEnd
            } else if let insertionEnd {
                inserted.formUnion(new..<insertionEnd)
                new = insertionEnd
            } else {
                removed.insert(old)
                inserted.insert(new)
                old += 1
                new += 1
            }
        }
        removed.formUnion(old..<before.count)
        inserted.formUnion(new..<after.count)
        return (removed, inserted)
    }

    private static func nextOffset(_ line: Data, beyond offset: Int, in offsets: [Data: [Int]]) -> Int? {
        guard let matches = offsets[line] else { return nil }
        var left = matches.startIndex, right = matches.endIndex
        while left < right {
            let middle = left + (right - left) / 2
            if matches[middle] <= offset { left = middle + 1 }
            else { right = middle }
        }
        return left < matches.endIndex ? matches[left] : nil
    }

    private static func lines(_ data: Data) -> [Data] {
        var result: [Data] = [], start = 0, cursor = 0
        while cursor < data.count {
            let byte = data[cursor]; cursor += 1
            if byte == 13, cursor < data.count, data[cursor] == 10 { cursor += 1 }
            if byte == 10 || byte == 13 {
                result.append(data[start..<cursor]); start = cursor
            }
        }
        if start < data.count {
            result.append(data[start..<data.count])
        }
        return result
    }
}
