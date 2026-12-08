import Foundation

/// A bounded observation of `git config --file <exact config> --no-includes
/// --null --list`. This is not a parser for config-file syntax, an execution
/// allowlist, or repository access authority. The native caller must still
/// enforce its sandbox, complete process/stream settlement, descriptor-relative
/// layout checks and unchanged control-file identity before publishing results.
public enum GitRepositoryConfiguration {
    public static let maximumBytes = 1024 * 1024
    public static let maximumEntries = 10_000

    public enum Rejection: Error, Equatable, Sendable {
        case tooLarge
        case malformed
        case duplicateControl
        case unsupportedFormat
        case includes
        case filters
        case redirectedWorktree
        case bareRepository
        case sparseIndexOrCheckout
        case splitIndex
        case partialClone
        case submodules
        case contentConversion
        case incompatibleFileMode
        case attributesSource
        case incompatibleIndexFlags
    }

    /// The first native Git slice supports conventional format-zero SHA-1
    /// repositories. Successful configuration validation alone says nothing
    /// about gitfiles, alternates, on-disk index extensions or concurrent edits.
    /// Return only the entry count; raw configuration may contain private URLs
    /// and is deliberately not retained in a UI-facing diagnostic.
    @discardableResult
    public static func validate(_ data: Data) throws -> Int {
        try parse(data, forIndexMutation: false)
    }

    /// Configuration-only admission for the initial raw-byte stage/unstage
    /// contract. Uses the same wire parser and bounds as read admission.
    /// This does NOT establish absence of attributes: the caller must separately
    /// inspect working/index-fallback .gitattributes and info/attributes, disable
    /// ambient config/attribute sources, and enforce fixed command settings,
    /// currentness, mutation authority and publication ownership.
    @discardableResult
    public static func validateForIndexMutation(_ data: Data) throws -> Int {
        try parse(data, forIndexMutation: true)
    }

    private static func parse(_ data: Data, forIndexMutation: Bool) throws -> Int {
        guard data.count <= maximumBytes else { throw Rejection.tooLarge }
        guard data.isEmpty || data.last == 0 else { throw Rejection.malformed }
        let bytes = [UInt8](data)
        var offset = 0, count = 0
        var controls = Set<String>()
        var hasFormat = false

        while offset < bytes.count {
            guard count < maximumEntries else { throw Rejection.tooLarge }
            guard let end = bytes[offset...].firstIndex(of: 0), end > offset else {
                throw Rejection.malformed
            }
            let record = bytes[offset..<end]
            offset = end + 1; count += 1
            // Only the first LF separates key from value. A missing LF is an
            // implicit boolean true, distinct from an explicitly empty value.
            let separator = record.firstIndex(of: 10)
            let key = separator.map { record[..<$0] } ?? record
            let value = separator.map { record[($0 + 1)...] }
            guard let firstDot = key.firstIndex(of: 46),
                  let lastDot = key.lastIndex(of: 46),
                  let section = identifier(key[..<firstDot], startsWithLetter: false),
                  let variable = identifier(key[(lastDot + 1)...], startsWithLetter: true) else {
                throw Rejection.malformed
            }
            // Subsection bytes are case-sensitive and may contain dots or
            // non-UTF-8 data. Never lowercase or round-trip the complete key.
            switch section {
            case "include", "includeif": throw Rejection.includes
            case "extensions": throw Rejection.unsupportedFormat
            case "filter" where ["clean", "smudge", "process"].contains(variable):
                throw Rejection.filters
            case "remote" where ["promisor", "partialclonefilter"].contains(variable):
                throw Rejection.partialClone
            case "submodule": throw Rejection.submodules
            default: break
            }
            guard firstDot == lastDot else { continue }
            let control = section + "." + variable
            switch control {
            case "core.repositoryformatversion", "core.bare", "core.worktree",
                 "core.sparsecheckout", "core.sparsecheckoutcone", "index.sparse", "core.splitindex":
                guard controls.insert(control).inserted else { throw Rejection.duplicateControl }
            case "core.autocrlf", "core.filemode", "core.eol", "core.safecrlf",
                 "core.checkroundtripencoding", "core.attributesfile", "core.ignorestat":
                guard forIndexMutation else { continue }
                guard controls.insert(control).inserted else { throw Rejection.duplicateControl }
            default: continue
            }
            switch control {
            case "core.repositoryformatversion":
                guard value.map({ $0.elementsEqual([48]) }) == true else { throw Rejection.unsupportedFormat }
                hasFormat = true
            case "core.worktree": throw Rejection.redirectedWorktree
            case "core.bare":
                if try boolean(value) { throw Rejection.bareRepository }
            case "core.sparsecheckout", "core.sparsecheckoutcone", "index.sparse":
                if try boolean(value) { throw Rejection.sparseIndexOrCheckout }
            case "core.splitindex":
                if try boolean(value) { throw Rejection.splitIndex }
            case "core.autocrlf":
                // git-config(1): input still converts on check-in; true is
                // equivalent to text=auto plus CRLF checkout conversion.
                if value.map({ $0.elementsEqual("input".utf8) }) == true {
                    throw Rejection.contentConversion
                }
                if try boolean(value) { throw Rejection.contentConversion }
            case "core.filemode":
                // Git's unspecified default is true. False would make our
                // POSIX-mode snapshot differ from ordinary Git staging.
                if try !boolean(value) { throw Rejection.incompatibleFileMode }
            case "core.eol":
                // git-config(1): these affect only files marked text/text=auto.
                // They are inert ONLY with separately proven attribute absence
                // and autocrlf disabled; accepting them is not that proof.
                guard value.map({ bytes in
                    ["lf", "crlf", "native"].contains { bytes.elementsEqual($0.utf8) }
                }) == true else { throw Rejection.malformed }
            case "core.safecrlf":
                // This is a reversibility check, not a conversion switch.
                // Without separately excluded text/encoding attributes it
                // would still matter, even with autocrlf disabled.
                if value.map({ $0.elementsEqual("warn".utf8) }) != true {
                    _ = try boolean(value)
                }
            case "core.checkroundtripencoding":
                // git-config(1): an assigned comparison list (including empty)
                // only checks working-tree-encoding attributes. Do not invent
                // an encoding-name allowlist or mistake absence for disabling
                // Git's default SHIFT-JIS check. Attribute admission is separate.
                guard value != nil else { throw Rejection.malformed }
            case "core.attributesfile": throw Rejection.attributesSource
            case "core.ignorestat":
                // Also pin false in preparation argv: cacheinfo otherwise can
                // set assume-valid on the selected replacement (I0 proof).
                if try boolean(value) { throw Rejection.incompatibleIndexFlags }
            default: break
            }
        }
        guard hasFormat else { throw Rejection.unsupportedFormat }
        return count
    }

    private static func identifier(_ bytes: ArraySlice<UInt8>, startsWithLetter: Bool) -> String? {
        func letter(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) }
        guard let first = bytes.first, !startsWithLetter || letter(first),
              bytes.allSatisfy({ letter($0) || (48...57).contains($0) || $0 == 45 }) else { return nil }
        return String(bytes: bytes.map { (65...90).contains($0) ? $0 + 32 : $0 }, encoding: .utf8)
    }

    private static func boolean(_ bytes: ArraySlice<UInt8>?) throws -> Bool {
        guard let bytes else { return true }
        let lower = bytes.map { (65...90).contains($0) ? $0 + 32 : $0 }
        switch String(bytes: lower, encoding: .utf8) {
        case "", "false", "no", "off", "0": return false
        case "true", "yes", "on", "1": return true
        default: throw Rejection.malformed
        }
    }
}
