import Foundation
import FusionCore

/// Bounded, display-only parsing of fixed Git read commands. These values do
/// not authorize a later ref or working-tree mutation.
enum NativeGitBranchHistory {
    enum Failure: Error, Equatable { case malformed, tooLarge }

    struct Branch: Identifiable, Equatable, Sendable {
        let ref: Data
        let oid: String?
        let isCurrent: Bool
        let isRemoteTracking: Bool
        var id: Data { ref }
        var displayName: String {
            let prefix = isRemoteTracking ? Data("refs/remotes/".utf8) : Data("refs/heads/".utf8)
            return GitStatusPath.escaped(ref.dropFirst(prefix.count))
        }
    }

    struct Commit: Identifiable, Equatable, Sendable {
        let hash: String
        let subjectBytes: Data
        let authorBytes: Data
        let relativeDateBytes: Data
        var id: String { hash }
        var subject: String { GitStatusPath.escaped(subjectBytes) }
        var author: String { GitStatusPath.escaped(authorBytes) }
        var relativeDate: String { GitStatusPath.escaped(relativeDateBytes) }
    }

    struct ChangedFile: Identifiable, Equatable, Sendable {
        let code: UInt8
        let path: Data
        var id: Data { path }
        var displayPath: String { GitStatusPath.escaped(path) }
        var status: String {
            switch code {
            case 65: "Added"
            case 68: "Deleted"
            case 77: "Modified"
            default: "Type changed"
            }
        }
    }

    static func parseBranches(_ data: Data, current: Data?) throws -> [Branch] {
        let records = try lines(data, maximumBytes: 1_048_576, maximumRows: 10_000)
        let localPrefix = Data("refs/heads/".utf8), remotePrefix = Data("refs/remotes/".utf8)
        var rows: [Branch] = try records.compactMap { record in
            let fields = record.split(separator: 0, omittingEmptySubsequences: false)
            guard fields.count == 3, let hash = oid(fields[1]) else { throw Failure.malformed }
            let ref = Data(fields[0])
            let remote = ref.starts(with: remotePrefix)
            let prefix = remote ? remotePrefix : localPrefix
            guard ref.starts(with: prefix), ref.count > prefix.count, ref.count <= 4096,
                  !ref.contains(where: { $0 < 33 || $0 == 127 }) else { throw Failure.malformed }
            if !fields[2].isEmpty { return nil } // symbolic remote HEAD is an alias, not a branch
            return Branch(ref: ref, oid: hash, isCurrent: !remote && current.map { ref == localPrefix + $0 } == true,
                          isRemoteTracking: remote)
        }
        if let current, !rows.contains(where: { $0.isCurrent }) {
            let ref = localPrefix + current
            guard !current.isEmpty, ref.count <= 4096,
                  !current.contains(where: { $0 < 33 || $0 == 127 }) else { throw Failure.malformed }
            rows.insert(Branch(ref: ref, oid: nil, isCurrent: true, isRemoteTracking: false), at: 0)
        }
        return rows
    }

    static func parseHistory(_ data: Data) throws -> [Commit] {
        try lines(data, maximumBytes: 4 * 1_048_576, maximumRows: 50).map { record in
            let fields = record.split(separator: 0, omittingEmptySubsequences: false)
            guard fields.count == 5, fields[4].isEmpty, let hash = oid(fields[0]),
                  fields[1].count <= 4096, fields[2].count <= 4096,
                  !fields[3].isEmpty, fields[3].count <= 256 else { throw Failure.malformed }
            return Commit(hash: hash, subjectBytes: Data(fields[1]), authorBytes: Data(fields[2]),
                          relativeDateBytes: Data(fields[3]))
        }
    }

    static func parseChangedFiles(_ data: Data) throws -> [ChangedFile] {
        guard data.count <= 4 * 1_048_576 else { throw Failure.tooLarge }
        if data.isEmpty { return [] }
        guard data.last == 0 else { throw Failure.malformed }
        let fields = data.dropLast().split(separator: 0, omittingEmptySubsequences: false)
        guard fields.count.isMultiple(of: 2), fields.count / 2 <= 10_000 else { throw Failure.malformed }
        return try stride(from: 0, to: fields.count, by: 2).map { index in
            guard fields[index].count == 1, let code = fields[index].first,
                  [UInt8(65), 68, 77, 84].contains(code),
                  !fields[index + 1].isEmpty,
                  (try? NativeGitReadSandbox.argumentPath(Data(fields[index + 1]))) != nil else { throw Failure.malformed }
            return ChangedFile(code: code, path: Data(fields[index + 1]))
        }
    }

    private static func lines(_ data: Data, maximumBytes: Int, maximumRows: Int) throws -> [Data.SubSequence] {
        guard data.count <= maximumBytes else { throw Failure.tooLarge }
        if data.isEmpty { return [] }
        guard data.last == 10 else { throw Failure.malformed }
        let records = data.dropLast().split(separator: 10, omittingEmptySubsequences: false)
        guard records.count <= maximumRows, records.allSatisfy({ !$0.isEmpty }) else { throw Failure.malformed }
        return records
    }

    private static func oid(_ bytes: Data.SubSequence) -> String? {
        guard bytes.count == 40, bytes.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return String(data: bytes, encoding: .ascii)
    }
}
