import Darwin
import Foundation
import FusionCore

/// Evaluates the existing Explorer discovery pages off the UI actor. Only
/// validated paths and optional declaration names leave this worker.
actor ProjectRepositorySearch {
    enum Mode: String, CaseIterable, Sendable { case names = "Names", contents = "Contents", symbols = "Symbols" }
    enum Limit: Sendable, Equatable { case results, bytes, fileBytes, traversal, ignoreRules, query, path }
    enum Status: Sendable, Equatable {
        case searching, complete, limited(Limit), incomplete, cancelled, unavailable
    }
    struct Hit: Hashable, Identifiable, Sendable {
        let entry: ProjectEntry
        var symbol: String? = nil
        var line: Int? = nil
        var id: Self { self }
    }
    struct Progress: Sendable {
        let status: Status
        let filesScanned: Int
        let bytesScanned: Int
        let elapsedMilliseconds: Int64
        var cancelMilliseconds: Int64? = nil

        var message: String {
            let result: String
            switch status {
            case .searching: result = "Searching project…"
            case .complete: result = "Search complete"
            case .cancelled: result = "Search cancelled"
            case .unavailable: result = "Search unavailable"
            case .incomplete: result = "Some files could not be searched · results may be incomplete"
            case .limited(.results): result = "Result limit reached · more matches may exist"
            case .limited(.bytes): result = "Scanned byte limit reached · results may be incomplete"
            case .limited(.fileBytes): result = "Some files exceed the per-file search limit"
            case .limited(.traversal): result = "Project scan limit reached · results may be incomplete"
            case .limited(.ignoreRules): result = "Ignore rules could not be loaded within the search limits"
            case .limited(.query): result = "Search text is longer than 512 bytes"
            case .limited(.path): result = "Some paths exceed the macOS search path limit"
            }
            let cancel = cancelMilliseconds.map { " · settled in \($0) ms" } ?? ""
            return "\(result) · \(filesScanned) files · \(bytesScanned) bytes · \(elapsedMilliseconds) ms\(cancel)"
        }
    }
    struct Limits: Sendable {
        let results: Int
        let bytes: Int
        let fileBytes: Int
        static let standard = Limits(results: 200, bytes: 128 * 1_048_576, fileBytes: 1_048_576)
    }
    struct Page: Sendable {
        var directories: [ProjectEntry] = []
        var matches: [Hit] = []
        var stop: Status?
    }
    struct Request: Sendable {
        let query: String
        let mode: Mode
    }

    private let request: Request
    private let lease: any ProjectRepositoryReadLease
    private let budget: ProjectResourceBudget
    private let limits: Limits
    private let clock = ContinuousClock()
    private let began: ContinuousClock.Instant
    private let fileSystem = ProjectContentPOSIXFileSystem()
    private struct RuleSnapshot {
        let rules: [ProjectSearchIgnoreRule]
        let markers: [ProjectContentMetadata?]
    }
    private static let ignoreNames = [".gitignore", ".ignore"]
    private var rules: [ProjectRelativePath: RuleSnapshot] = [:]
    private var filesScanned = 0
    private var bytesScanned = 0
    private var resultCount = 0
    private var quality: Status = .complete

    init(request: Request, lease: any ProjectRepositoryReadLease,
         budget: ProjectResourceBudget, limits: Limits = .standard, began: ContinuousClock.Instant = .now) {
        self.request = request
        self.lease = lease
        self.budget = budget
        self.limits = limits
        self.began = began
    }

    func scan(_ entries: [ProjectEntry], directory: ProjectRelativePath,
              directoryIdentity: ProjectFileIdentity) async throws -> Page {
        try Task.checkCancellation()
        try await lease.validate()
        try Task.checkCancellation()
        var page = Page()
        let activeRules: [ProjectSearchIgnoreRule]
        do {
            activeRules = try rulesFor(directory, identity: directoryIdentity)
        } catch is CancellationError {
            throw CancellationError()
        } catch let limit as Stop where limit.limit == .path {
            if quality == .complete { quality = .limited(.path) }
            return page
        } catch let limit as Stop {
            page.stop = .limited(limit.limit)
            return page
        } catch {
            page.stop = .limited(.ignoreRules)
            return page
        }
        for entry in entries.sorted(by: { $0.name.bytes.lexicographicallyPrecedes($1.name.bytes) }) {
            try Task.checkCancellation()
            guard entry.id.grantID == lease.selection.grantID,
                  entry.id.relativePath.parent == directory,
                  !entry.isExcludedDirectory,
                  entry.displayName.lowercased() != ".git",
                  !AgentWorkspaceRoot.isRecoveryName(entry.displayName),
                  entry.fileIdentity != nil,
                  entry.kind == .directory || entry.kind == .regularFile,
                  !isIgnored(entry, by: activeRules) else { continue }
            if entry.kind == .directory { page.directories.append(entry) }
            if entry.kind == .regularFile { filesScanned += 1 }

            var hits: [Hit] = []
            if request.mode == .names {
                if Self.matchesName(entry, query: request.query) { hits = [Hit(entry: entry)] }
            } else if entry.kind == .regularFile, let identity = entry.fileIdentity {
                do {
                    if let bytes = try read(entry.id.relativePath, expected: identity, limit: limits.fileBytes),
                       let text = try? EditorTextCodec.decode(bytes).text {
                        switch request.mode {
                        case .names: break
                        case .contents:
                            if let range = text.range(of: request.query, options: .caseInsensitive) {
                                let line = NativeEditorLineIndex(text as NSString).line(at: NSRange(range, in: text).location) + 1
                                hits = [Hit(entry: entry, line: line)]
                            }
                        case .symbols:
                            hits = Self.symbols(in: text, entry: entry, query: request.query,
                                                limit: limits.results - resultCount + 1)
                        }
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch let stop as Stop {
                    if stop.limit == .fileBytes || stop.limit == .path {
                        if quality == .complete { quality = .limited(stop.limit) }
                    } else {
                        page.stop = .limited(stop.limit)
                        break
                    }
                } catch {
                    if quality == .complete { quality = .incomplete }
                }
            }
            for hit in hits {
                if resultCount >= limits.results { page.stop = .limited(.results); break }
                page.matches.append(hit)
                resultCount += 1
            }
            if page.stop != nil { break }
        }
        do {
            try checkRuleSnapshots(from: directory)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return Page(stop: .limited(.ignoreRules))
        }
        try await lease.validate()
        try Task.checkCancellation()
        return page
    }

    func progress(_ status: Status) -> Progress {
        let elapsed = began.duration(to: clock.now).components
        return Progress(status: status == .complete ? quality : status,
                        filesScanned: filesScanned, bytesScanned: bytesScanned,
                        elapsedMilliseconds: elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000)
    }

    private func rulesFor(_ directory: ProjectRelativePath, identity: ProjectFileIdentity) throws -> [ProjectSearchIgnoreRule] {
        try validateDirectory(directory, identity: identity)
        try checkRuleSnapshots(from: directory)
        if let loaded = rules[directory] { return loaded.rules }
        var loaded = directory.parent.flatMap { rules[$0]?.rules } ?? []
        let before = try ruleMarkers(directory)
        for (filename, marker) in zip(Self.ignoreNames, before) {
            guard let marker else { continue }
            let path = try directory.appending(ProjectRawName(bytes: Data(filename.utf8)))
            do {
                guard let bytes = try read(path, expected: marker.identity.fileIdentity, limit: 65_536) else {
                    throw Stop(limit: .ignoreRules)
                }
                guard let text = String(data: bytes, encoding: .utf8), !text.contains("\0") else {
                    throw Stop(limit: .ignoreRules)
                }
                loaded += try ProjectSearchIgnoreRule.parse(text, directory: directory)
                guard loaded.count <= ProjectSearchIgnoreRule.maximumRules else {
                    throw Stop(limit: .ignoreRules)
                }
            } catch let stop as Stop where stop.limit == .fileBytes {
                throw Stop(limit: .ignoreRules)
            }
        }
        try validateDirectory(directory, identity: identity)
        guard try ruleMarkers(directory) == before else { throw Stop(limit: .ignoreRules) }
        rules[directory] = RuleSnapshot(rules: loaded, markers: before)
        return loaded
    }

    private func checkRuleSnapshots(from directory: ProjectRelativePath) throws {
        var ancestor: ProjectRelativePath? = directory
        while let path = ancestor {
            if let known = rules[path], try ruleMarkers(path) != known.markers {
                throw Stop(limit: .ignoreRules)
            }
            ancestor = path.parent
        }
    }

    private func ruleMarkers(_ directory: ProjectRelativePath) throws -> [ProjectContentMetadata?] {
        try Self.ignoreNames.map { name in
            let path = try directory.appending(ProjectRawName(bytes: Data(name.utf8)))
            return try withDescriptor(path, flags: O_NONBLOCK, allowMissing: true) { try fileSystem.metadata(of: $0) }
        }
    }

    private func isIgnored(_ entry: ProjectEntry, by rules: [ProjectSearchIgnoreRule]) -> Bool {
        rules.last(where: { $0.matches(entry) }).map { !$0.negated } ?? false
    }

    private func validateDirectory(_ path: ProjectRelativePath, identity: ProjectFileIdentity) throws {
        if path == .root {
            guard try fileSystem.metadata(of: lease.descriptor).identity.fileIdentity == identity else {
                throw ProjectFileContentError.changed
            }
            return
        }
        try withDescriptor(path, flags: O_DIRECTORY) { fd in
            guard try fileSystem.metadata(of: fd).identity.fileIdentity == identity else {
                throw ProjectFileContentError.changed
            }
        }
    }

    private struct Stop: Error { let limit: Limit }

    private func read(_ path: ProjectRelativePath, expected: ProjectFileIdentity?, limit: Int) throws -> Data? {
        let root = try fileSystem.metadata(of: lease.descriptor)
        guard root.identity.fileIdentity == lease.selection.rootIdentity,
              try fileSystem.isLocalAPFS(lease.descriptor) else { throw ProjectFileContentError.changed }
        return try withDescriptor(path, flags: O_NONBLOCK, allowMissing: expected == nil) { fd in
            let before = try fileSystem.metadata(of: fd)
            guard before.identity.fileType == mode_t(S_IFREG), before.identity.device == root.identity.device,
                  before.linkCount == 1, before.flags & UInt32(SF_DATALESS) == 0,
                  expected == nil || before.identity.fileIdentity == expected, before.byteCount >= 0 else {
                throw ProjectFileContentError.changed
            }
            guard before.byteCount <= limit else { throw Stop(limit: expected == nil ? .ignoreRules : .fileBytes) }
            guard before.byteCount <= self.limits.bytes - bytesScanned else { throw Stop(limit: .bytes) }
            var data = Data()
            while data.count < Int(before.byteCount) {
                try Task.checkCancellation()
                let part = try fileSystem.read(fd, offset: data.count,
                    count: min(ProjectFileContentWorker.chunkBytes, Int(before.byteCount) - data.count))
                guard !part.isEmpty else { throw ProjectFileContentError.changed }
                bytesScanned += part.count
                data.append(part)
            }
            guard try fileSystem.metadata(of: fd) == before else { throw ProjectFileContentError.changed }
            // Reopen the exact path; a renamed, detached file may not contribute a match.
            try withDescriptor(path, flags: O_NONBLOCK) { current in
                guard try fileSystem.metadata(of: current) == before else { throw ProjectFileContentError.changed }
            }
            return data
        }
    }

    private func withDescriptor<T>(_ path: ProjectRelativePath, flags: Int32, allowMissing: Bool = false,
                                   _ operation: (Int32) throws -> T) throws -> T? {
        try Task.checkCancellation()
        guard path.rawByteCount + path.components.count <= Int(MAXPATHLEN) else { throw Stop(limit: .path) }
        let reservation = try budget.reserve([.init(.fileDescriptor)])
        defer { reservation.release() }
        let raw = Data(path.components.map(\.bytes).joined(separator: Data([47]))) + Data([0])
        let fd = raw.withUnsafeBytes {
            openat(lease.descriptor, $0.baseAddress!.assumingMemoryBound(to: CChar.self),
                   flags | O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH)
        }
        if fd < 0, allowMissing, errno == ENOENT { return nil }
        guard fd >= 0 else { throw ProjectFileContentError.changed }
        defer { fileSystem.close(fd) }
        return try operation(fd)
    }

    private static func matchesName(_ entry: ProjectEntry, query: String) -> Bool {
        let path = entry.id.relativePath.components.map(ProjectDisplayPath.component).joined(separator: "/")
        let terms = query.split(whereSeparator: \.isWhitespace)
        return !terms.isEmpty && terms.allSatisfy { path.range(of: String($0), options: .caseInsensitive) != nil }
    }

    private static let declaration = try! NSRegularExpression(
        pattern: #"^\s*(?:(?:public|private|protected|internal|fileprivate|open|nonisolated|final|static|class|async|export|default|abstract|declare)\s+)*(?:func|function|def|struct|enum|class|protocol|interface|extension|typealias|type)\s+([\p{L}_$][\p{L}\p{N}_$]{0,127})\b"#)

    private static func symbols(in text: String, entry: ProjectEntry, query: String, limit: Int) -> [Hit] {
        var results: [Hit] = []
        let source = text as NSString
        let lines = NativeEditorLineIndex(source)
        for (offset, start) in lines.starts.enumerated() {
            if results.count >= limit || Task.isCancelled { break }
            let end = offset + 1 < lines.starts.count ? lines.starts[offset + 1] : source.length
            let prefix = source.substring(with: NSRange(location: start, length: min(512, end - start)))
            if let match = declaration.firstMatch(in: prefix, range: NSRange(prefix.startIndex..., in: prefix)),
               let range = Range(match.range(at: 1), in: prefix),
               prefix[range].range(of: query, options: .caseInsensitive) != nil {
                results.append(Hit(entry: entry, symbol: String(prefix[range]), line: offset + 1))
            }
        }
        return results
    }
}
