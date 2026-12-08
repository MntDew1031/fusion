import Foundation

/// Verifies only the entry semantics of one whole-file candidate change. This
/// is not a complete mutation admission check: extension/configuration policy,
/// blob availability, native authority and publication currentness are separate.
public enum GitIndexEntryDelta {
    public enum Rejection: Error, Equatable, Sendable {
        case invalidSelection, invalidReplacement, unsupportedIndex
        case pathCollision, unexpectedSelectedEntry, unrelatedEntryChanged
    }

    public enum Replacement: Equatable, Sendable {
        case remove
        /// Raw SHA-1 object bytes from the independently verified blob/HEAD entry.
        /// Candidate preparation must pin core.ignorestat=false: cacheinfo can
        /// otherwise set assume-valid. Expected replacement flags are cleared.
        case file(mode: UInt32, objectID: Data)
    }

    /// Both projections must originate from the complete index parser. `nil`
    /// means an observed absent original index, never an unreadable index.
    /// Stat caches, physical encoding and extensions are deliberately excluded;
    /// success here must never be used as permission to ignore extension policy.
    public static func validate(original: GitIndexValidation.Projection?,
                                candidate: GitIndexValidation.Projection,
                                selectedPath: Data, replacement: Replacement,
                                resolvingConflict: Bool = false,
                                check: () throws -> Void = {}) throws {
        try check()
        try validateSelection(selectedPath)
        switch replacement {
        case .remove: break
        case let .file(mode, objectID):
            guard (mode == 0o100644 || mode == 0o100755), validObjectID(objectID) else {
                throw Rejection.invalidReplacement
            }
        }
        let before = original?.entries ?? []
        try validateDomain(before, selectedPath: selectedPath, resolvingConflict: resolvingConflict, check: check)
        try validateDomain(candidate.entries, selectedPath: selectedPath, resolvingConflict: resolvingConflict, check: check)

        var oldIndex = 0
        var foundSelected = false
        for entry in candidate.entries {
            try check()
            if entry.rawPath == selectedPath {
                guard case let .file(mode, objectID) = replacement,
                      entry.mode == mode, entry.objectID == objectID,
                      !entry.assumeValid, !entry.intentToAdd, entry.stage == 0 else {
                    throw Rejection.unexpectedSelectedEntry
                }
                foundSelected = true
                continue
            }
            while oldIndex < before.count && before[oldIndex].rawPath == selectedPath { oldIndex += 1 }
            guard oldIndex < before.count, before[oldIndex] == entry else {
                throw Rejection.unrelatedEntryChanged
            }
            oldIndex += 1
        }
        while oldIndex < before.count && before[oldIndex].rawPath == selectedPath { oldIndex += 1 }
        guard oldIndex == before.count else { throw Rejection.unrelatedEntryChanged }
        if case .file = replacement, !foundSelected { throw Rejection.unexpectedSelectedEntry }
        try check()
    }

    private static func validObjectID(_ value: Data) -> Bool {
        value.count == 20 && value.contains(where: { $0 != 0 })
    }

    private static func validateSelection(_ path: Data) throws {
        guard !path.isEmpty, path.count <= GitIndexValidation.maximumPathBytes,
              !path.contains(0), String(data: path, encoding: .utf8)?.utf8.elementsEqual(path) == true else {
            throw Rejection.invalidSelection
        }
        for part in path.split(separator: 47, omittingEmptySubsequences: false) {
            let lower = part.map { (65...90).contains($0) ? $0 + 32 : $0 }
            guard !part.isEmpty, lower != [46], lower != [46, 46], lower != [46, 103, 105, 116] else {
                throw Rejection.invalidSelection
            }
        }
    }

    private static func validateDomain(_ entries: [GitIndexValidation.Entry], selectedPath: Data,
                                       resolvingConflict: Bool = false,
                                       check: () throws -> Void) throws {
        for entry in entries {
            try check()
            guard (entry.stage == 0 || resolvingConflict && (1...3).contains(entry.stage)),
                  !entry.intentToAdd, validObjectID(entry.objectID),
                  entry.rawPath != selectedPath || entry.mode != 0o120000 else {
                throw Rejection.unsupportedIndex
            }
            // A file can sort before intervening siblings (a, a.b, a/c), so
            // comparing adjacent entries is insufficient. Search the sorted raw
            // names for the first possible descendant without decoding names or
            // materializing all ancestor prefixes.
            let prefix = entry.rawPath + Data([47])
            var low = 0, high = entries.count
            while low < high {
                try check()
                let middle = low + (high - low) / 2
                if entries[middle].rawPath.lexicographicallyPrecedes(prefix) { low = middle + 1 }
                else { high = middle }
            }
            if low < entries.count, entries[low].rawPath.starts(with: prefix) {
                throw Rejection.pathCollision
            }
        }
    }
}
