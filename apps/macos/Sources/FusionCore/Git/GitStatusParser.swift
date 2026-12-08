import Foundation

/// Parses the fixed `status --porcelain=v2 -z --branch` contract. The caller
/// must separately require successful process settlement, empty stderr and a
/// current repository lease before publishing this observation as complete.
public enum GitStatusParser {
    public static let maximumBytes = 4 * 1024 * 1024
    public static let maximumEntries = 20_000
    public static let maximumPathBytes = 4096

    public static func parse(_ data: Data) throws -> GitStatusSnapshot {
        guard data.count <= maximumBytes else { throw GitStatusParseError.tooLarge }
        guard !data.isEmpty, data.last == 0 else { throw GitStatusParseError.malformed }
        let bytes = [UInt8](data)
        var offset = 0
        func next() throws -> ArraySlice<UInt8> {
            guard offset < bytes.count, let end = bytes[offset...].firstIndex(of: 0), end > offset else {
                throw GitStatusParseError.malformed
            }
            defer { offset = end + 1 }
            return bytes[offset..<end]
        }
        var headers: [String: Data] = [:]
        var entries: [GitStatusEntry] = []
        var paths = Set<Data>()
        var sawEntry = false
        while offset < bytes.count {
            let record = try next()
            if record.first == 35 {
                guard !sawEntry else { throw GitStatusParseError.malformed }
                let fields = try split(record, separators: 2)
                guard fields[0] == [35], let key = ascii(fields[1]),
                      ["branch.oid", "branch.head", "branch.upstream", "branch.ab"].contains(key) else {
                    throw GitStatusParseError.unsupported
                }
                guard headers.updateValue(Data(fields[2]), forKey: key) == nil else { throw GitStatusParseError.malformed }
                continue
            }
            sawEntry = true
            guard entries.count < maximumEntries else { throw GitStatusParseError.tooLarge }
            let entry: GitStatusEntry
            switch record.first {
            case 63, 33:
                let fields = try split(record, separators: 1)
                guard fields[0].count == 1 else { throw GitStatusParseError.malformed }
                entry = .init(kind: record.first == 63 ? .untracked : .ignored,
                              path: try path(fields[1], directoryAllowed: true), originalPath: nil,
                              indexStatus: nil, worktreeStatus: nil, submodule: nil, modes: [], objectIDs: [], similarity: nil)
            case 49, 50, 117:
                let renamed = record.first == 50, unmerged = record.first == 117
                let fields = try split(record, separators: unmerged ? 10 : renamed ? 9 : 8)
                guard fields[0].count == 1, fields[1].count == 2,
                      let xy = ascii(fields[1]), let sub = ascii(fields[2]), validSubmodule(sub) else {
                    throw GitStatusParseError.malformed
                }
                if unmerged {
                    guard ["DD", "AU", "UD", "UA", "DU", "AA", "UU"].contains(xy) else { throw GitStatusParseError.malformed }
                } else {
                    let allowed = renamed ? Set(".MADTRC".utf8) : Set(".MADT".utf8)
                    guard fields[1].allSatisfy({ allowed.contains($0) }), xy != ".." else { throw GitStatusParseError.malformed }
                }
                let modeEnd = unmerged ? 7 : 6
                let modes = try fields[3..<modeEnd].map { field -> String in
                    guard let mode = ascii(field), ["000000", "100644", "100755", "120000", "160000", "040000"].contains(mode) else {
                        throw GitStatusParseError.unsupported
                    }
                    return mode
                }
                let oidEnd = unmerged ? 10 : 8
                let oids = try fields[modeEnd..<oidEnd].map { try oid($0) }
                var similarity: Int?
                var kind: GitStatusEntry.Kind = unmerged ? .unmerged : .ordinary
                var original: GitStatusPath?
                if renamed {
                    let score = fields[8]
                    guard let marker = score.first, marker == 82 || marker == 67,
                          fields[1].contains(marker), let number = decimal(score.dropFirst()), number <= 100 else {
                        throw GitStatusParseError.malformed
                    }
                    similarity = Int(number); kind = marker == 82 ? .renamed : .copied
                    original = try path(next(), directoryAllowed: false)
                }
                entry = .init(kind: kind, path: try path(fields.last!, directoryAllowed: false), originalPath: original,
                              indexStatus: fields[1].first, worktreeStatus: fields[1].last, submodule: sub,
                              modes: modes, objectIDs: oids, similarity: similarity)
            default: throw GitStatusParseError.unsupported
            }
            guard paths.insert(entry.path.bytes).inserted else { throw GitStatusParseError.malformed }
            entries.append(entry)
        }
        guard let rawOID = headers["branch.oid"], let rawHead = headers["branch.head"], !rawHead.isEmpty else {
            throw GitStatusParseError.malformed
        }
        let head: GitStatusSnapshot.Head = rawOID == Data("(initial)".utf8) ? .unborn : .commit(try oid(Array(rawOID)[...]))
        let branch = rawHead == Data("(detached)".utf8) ? nil : rawHead
        guard !(head == .unborn && branch == nil) else { throw GitStatusParseError.malformed }
        guard rawHead.count <= maximumPathBytes, (headers["branch.upstream"]?.count ?? 0) <= maximumPathBytes else {
            throw GitStatusParseError.tooLarge
        }
        var ahead: UInt64?, behind: UInt64?
        if let rawAB = headers["branch.ab"] {
            let ab = try split(Array(rawAB)[...], separators: 1)
            guard headers["branch.upstream"] != nil, ab[0].first == 43, ab[1].first == 45,
                  let a = decimal(ab[0].dropFirst()), let b = decimal(ab[1].dropFirst()) else {
                throw GitStatusParseError.malformed
            }
            ahead = a; behind = b
        }
        return .init(head: head, branch: branch, upstream: headers["branch.upstream"], ahead: ahead, behind: behind, entries: entries)
    }

    private static func split(_ bytes: ArraySlice<UInt8>, separators: Int) throws -> [ArraySlice<UInt8>] {
        var remaining = bytes, result: [ArraySlice<UInt8>] = []
        for _ in 0..<separators {
            guard let space = remaining.firstIndex(of: 32), space > remaining.startIndex else { throw GitStatusParseError.malformed }
            result.append(remaining[..<space]); remaining = remaining[(space + 1)...]
        }
        guard !remaining.isEmpty else { throw GitStatusParseError.malformed }
        result.append(remaining); return result
    }
    private static func ascii(_ bytes: ArraySlice<UInt8>) -> String? {
        guard bytes.allSatisfy({ $0 < 128 }) else { return nil }
        return String(bytes: bytes, encoding: .utf8)
    }
    private static func oid(_ bytes: ArraySlice<UInt8>) throws -> String {
        guard bytes.count == 40, bytes.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw GitStatusParseError.unsupported
        }
        return String(bytes: bytes, encoding: .utf8)!
    }
    private static func decimal(_ bytes: ArraySlice<UInt8>) -> UInt64? {
        guard !bytes.isEmpty, bytes.count <= 20 else { return nil }
        var result: UInt64 = 0
        for byte in bytes {
            guard (48...57).contains(byte) else { return nil }
            let product = result.multipliedReportingOverflow(by: 10)
            let sum = product.partialValue.addingReportingOverflow(UInt64(byte - 48))
            guard !product.overflow, !sum.overflow else { return nil }
            result = sum.partialValue
        }
        return result
    }
    private static func validSubmodule(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        return value == "N..." || (bytes.count == 4 && bytes[0] == 83
            && [46, 67].contains(bytes[1]) && [46, 77].contains(bytes[2]) && [46, 85].contains(bytes[3]))
    }
    private static func path(_ bytes: ArraySlice<UInt8>, directoryAllowed: Bool) throws -> GitStatusPath {
        guard bytes.count <= maximumPathBytes else { throw GitStatusParseError.tooLarge }
        guard !bytes.isEmpty, bytes.first != 47, directoryAllowed || bytes.last != 47 else { throw GitStatusParseError.malformed }
        let parts = bytes.split(separator: 47, omittingEmptySubsequences: false)
        for (index, part) in parts.enumerated() {
            guard (directoryAllowed && index == parts.count - 1 && part.isEmpty) ||
                    (!part.isEmpty && part != [46] && part != [46, 46]) else { throw GitStatusParseError.malformed }
        }
        return .init(bytes: Data(bytes))
    }
}
