import Foundation
import FusionCore

/// Git's list is display data, never authority to open or delete its paths.
struct NativeGitWorktreeSnapshot: Equatable, Sendable {
    enum Failure: Error { case malformed, tooLarge }
    struct Entry: Equatable, Sendable, Identifiable {
        let id: Data
        let head: String?
        let branch: Data?
        let isMain: Bool
        let isBare: Bool
        let isDetached: Bool
        let lockedReason: Data?
        let prunableReason: Data?

        var folderLabel: String { GitStatusPath.escaped(id) }
        var branchLabel: String {
            if isBare { return "Bare repository" }
            return branch.map { GitStatusPath.escaped(Data($0.dropFirst("refs/heads/".utf8.count))) } ?? "Detached HEAD"
        }
        var folderURL: URL? {
            guard let path = String(data: id, encoding: .utf8), Data(path.utf8) == id else { return nil }
            let url = URL(fileURLWithPath: path, isDirectory: true)
            return Data(url.path.utf8) == id ? url : nil
        }
        /// Only a UI eligibility hint. Removal still needs a fresh folder grant,
        /// repository binding and Git's own clean-worktree check without force.
        var isRemovalCandidate: Bool {
            !isMain && !isBare && lockedReason == nil && prunableReason == nil && folderURL != nil
        }
        var removalMessage: String {
            "Remove worktree folder \(folderLabel)? Git will refuse removal if it contains changes or untracked files. The branch will be kept."
        }
    }
    let entries: [Entry]

    static func parse(_ data: Data) throws -> Self {
        guard data.count <= 4 * 1_048_576 else { throw Failure.tooLarge }
        guard data.count >= 2, data.suffix(2) == Data([0, 0]) else { throw Failure.malformed }
        let fields = data.dropLast().split(separator: 0, omittingEmptySubsequences: false)
        var records: [[Data]] = [], record: [Data] = []
        for field in fields {
            if field.isEmpty {
                guard !record.isEmpty else { throw Failure.malformed }
                records.append(record); record = []
                guard records.count <= 4096 else { throw Failure.tooLarge }
            } else { record.append(Data(field)) }
        }
        guard record.isEmpty, !records.isEmpty else { throw Failure.malformed }
        var seen = Set<Data>(), entries: [Entry] = []
        for record in records {
            guard let first = record.first, first.starts(with: Data("worktree ".utf8)) else { throw Failure.malformed }
            let path = Data(first.dropFirst(9))
            guard path.first == 47, path.count > 1, path.count <= 4096,
                  !path.dropFirst().split(separator: 47, omittingEmptySubsequences: false).contains(where: {
                      $0.isEmpty || $0 == Data(".".utf8) || $0 == Data("..".utf8)
                  }), seen.insert(path).inserted else { throw Failure.malformed }
            var values: [String: Data] = [:]
            for field in record.dropFirst() {
                let split = field.firstIndex(of: 32)
                let keyBytes = split.map { field.prefix(upTo: $0) } ?? field[...]
                guard let key = String(data: keyBytes, encoding: .ascii),
                      ["HEAD", "branch", "bare", "detached", "locked", "prunable"].contains(key),
                      values[key] == nil else { throw Failure.malformed }
                let value = split.map { Data(field.suffix(from: field.index(after: $0))) } ?? Data()
                if ["bare", "detached"].contains(key), split != nil { throw Failure.malformed }
                values[key] = value
            }
            let bare = values["bare"] != nil, detached = values["detached"] != nil
            let head: String?
            if bare {
                guard values["HEAD"] == nil, values["branch"] == nil, !detached else { throw Failure.malformed }
                head = nil
            } else {
                guard let raw = values["HEAD"], [40, 64].contains(raw.count),
                      raw.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                      detached != (values["branch"] != nil) else { throw Failure.malformed }
                head = String(decoding: raw, as: UTF8.self)
                if let branch = values["branch"] {
                    guard branch.starts(with: Data("refs/heads/".utf8)), branch.count > 11,
                          !branch.contains(where: { $0 < 32 || $0 == 127 }) else { throw Failure.malformed }
                }
            }
            entries.append(Entry(id: path, head: head, branch: values["branch"], isMain: entries.isEmpty,
                                 isBare: bare, isDetached: detached,
                                 lockedReason: values["locked"], prunableReason: values["prunable"]))
        }
        return Self(entries: entries)
    }
}
