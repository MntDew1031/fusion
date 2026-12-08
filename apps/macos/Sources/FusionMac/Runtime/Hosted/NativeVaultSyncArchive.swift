import CryptoKit
import Darwin
import Foundation
import FusionCore

struct NativeVaultSyncArchivePage: Decodable, Sendable {
    static let maximumBytes = 1_000_000
    fileprivate static let safeTimestamp = 0...9_007_199_254_740_991

    let snapshotId: UUID
    let capturedAt: Int
    let expiresAt: Int
    let hasMore: Bool
    let nextPageToken: String?
    let cursor: String?
    let archive: NativeMemoryVaultPortability.Archive
    private(set) var wireBytes = Data()

    private enum CodingKeys: String, CodingKey {
        case snapshotId, capturedAt, expiresAt, hasMore, nextPageToken, cursor, archive
    }

    static func decode(_ bytes: Data) throws -> Self {
        do {
            guard bytes.count <= maximumBytes else { throw NativeVaultSyncError.invalidResponse }
            try StrictLocalJSONDocument.validate(bytes)
            try validateKeys(JSONSerialization.jsonObject(with: bytes))
            var page = try JSONDecoder().decode(Self.self, from: bytes)
            try page.validate()
            page.wireBytes = bytes
            return page
        } catch { throw NativeVaultSyncError.invalidResponse }
    }

    private func validate() throws {
        let stats = archive.stats
        let rows = archive.directories.count + archive.documents.count + archive.workspaceConfigs.count +
            (archive.history ?? []).reduce(0) { $0 + $1.revisions.count }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard Self.safeTimestamp.contains(capturedAt), Self.safeTimestamp.contains(expiresAt),
              expiresAt > capturedAt, expiresAt - capturedAt <= 900_000,
              archive.kind == "fusion.memory-vault", archive.version == 1,
              (1...64).contains(archive.exportedAt.utf8.count),
              (formatter.date(from: archive.exportedAt) ?? ISO8601DateFormatter().date(from: archive.exportedAt)) != nil,
              rows <= 100, archive.history?.allSatisfy({ (1...20).contains($0.revisions.count) }) == true,
              (0...10_000).contains(stats.directories), (0...10_000).contains(stats.documents),
              (0...40_000).contains(stats.revisions), (0...256_000_000).contains(stats.bytes)
        else { throw NativeVaultSyncError.invalidResponse }
        if hasMore {
            guard rows > 0, cursor == nil, nextPageToken.map({ (1...100).contains($0.utf8.count) }) == true else {
                throw NativeVaultSyncError.invalidResponse
            }
        } else {
            guard nextPageToken == nil, cursor.map({ (1...512).contains($0.utf8.count) }) == true else {
                throw NativeVaultSyncError.invalidResponse
            }
        }
    }

    private static func validateKeys(_ raw: Any) throws {
        let page = try object(raw, ["snapshotId", "capturedAt", "expiresAt", "hasMore", "nextPageToken", "cursor", "archive"])
        let archive = try object(page["archive"], ["kind", "version", "exportedAt", "directories", "documents", "workspaceConfigs", "history", "stats"])
        _ = try object(archive["stats"], ["directories", "documents", "revisions", "bytes"])
        for document in try array(archive["documents"]) {
            _ = try object(document, ["path", "size", "updatedAt", "hash", "content"])
        }
        for group in try array(archive["history"]) {
            let group = try object(group, ["path", "revisions"])
            for revision in try array(group["revisions"]) {
                _ = try object(revision, ["id", "path", "createdAt", "reason", "size", "hash", "content"])
            }
        }
        for workspace in try array(archive["workspaceConfigs"]) {
            let workspace = try object(workspace, ["workspaceKey", "config"])
            let config = try object(workspace["config"], ["version", "includeShared", "selectedPaths"],
                                    optional: ["defaultWriteFolder", "workspacePresentation"])
            if let value = config["workspacePresentation"] {
                let presentation = try object(value, [], optional: ["label", "archived"])
                guard !presentation.values.contains(where: { $0 is NSNull }) else { throw NativeVaultSyncError.invalidResponse }
            }
            guard !config.values.contains(where: { $0 is NSNull }) else { throw NativeVaultSyncError.invalidResponse }
        }
    }

    private static func object(_ raw: Any?, _ required: Set<String>, optional: Set<String> = []) throws -> [String: Any] {
        guard let value = raw as? [String: Any], required.isSubset(of: value.keys),
              Set(value.keys).isSubset(of: required.union(optional)) else { throw NativeVaultSyncError.invalidResponse }
        return value
    }

    private static func array(_ raw: Any?) throws -> [Any] {
        guard let rows = raw as? [Any], rows.count <= 100 else { throw NativeVaultSyncError.invalidResponse }
        return rows
    }
}

struct NativeVaultSyncCapturedArchive: Sendable {
    let identity: NativeCredentialKey
    let snapshotID: UUID
    let cursor: String
    let stats: NativeMemoryVaultPortability.Stats
    let revisions: [String: String]
    let workspaceKeys: [String]
    private let spool: NativeVaultSyncArchiveSpool
    private let pages: [NativeVaultSyncArchiveSpool.Page]

    fileprivate init(identity: NativeCredentialKey, snapshotID: UUID, cursor: String, stats: NativeMemoryVaultPortability.Stats,
                     revisions: [String: String], workspaceKeys: [String], spool: NativeVaultSyncArchiveSpool,
                     pages: [NativeVaultSyncArchiveSpool.Page]) {
        self.identity = identity; self.snapshotID = snapshotID; self.cursor = cursor; self.stats = stats
        self.revisions = revisions; self.workspaceKeys = workspaceKeys; self.spool = spool; self.pages = pages
    }

    func verify() throws { try forEachPage { _ in } }

    func forEachPage(_ body: (NativeMemoryVaultPortability.Archive) throws -> Void) throws {
        for page in pages {
            try Task.checkCancellation()
            let data = try spool.read(page)
            try body(NativeVaultSyncArchivePage.decode(data).archive)
        }
    }
}

actor NativeVaultSyncArchiveCapture {
    private let stagingRoot: URL
    private var identity: NativeCredentialKey?
    private var state: Progress?
    private var pendingPage: NativeVaultSyncArchivePage?
    private var complete: NativeVaultSyncCapturedArchive?
    private var collecting = false
    private var rejected = false

    init(stagingRoot: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("FusionVaultArchiveCapture", isDirectory: true)) {
        self.stagingRoot = stagingRoot
    }

    func collect(using client: NativeVaultSyncClient) async throws -> NativeVaultSyncCapturedArchive {
        guard !collecting, !rejected, identity == nil || identity == client.archiveCaptureIdentity else {
            throw NativeVaultSyncError.invalidRequest
        }
        collecting = true
        defer { collecting = false }
        try await client.verifyArchiveAuthorization()
        identity = client.archiveCaptureIdentity
        if let complete { return complete }
        var restarted = false
        while true {
            try Task.checkCancellation()
            let token = state?.nextToken
            let page: NativeVaultSyncArchivePage
            if let pendingPage { page = pendingPage }
            else {
                do {
                    page = try await client.archivePage(pageToken: token)
                    pendingPage = page
                } catch NativeVaultSyncError.archiveInvalid {
                    state = nil
                    guard token != nil, !restarted else { throw NativeVaultSyncError.archiveInvalid }
                    restarted = true
                    continue
                } catch NativeVaultSyncError.invalidResponse {
                    state = nil
                    rejected = true
                    throw NativeVaultSyncError.invalidResponse
                }
            }
            do {
                if state == nil {
                    state = try Progress(first: page, stagingRoot: stagingRoot)
                }
                guard let state else { throw NativeVaultSyncError.invalidResponse }
                try state.append(page)
                pendingPage = nil
                if let cursor = page.cursor {
                    let archive = try state.finish(cursor: cursor, identity: client.archiveCaptureIdentity)
                    complete = archive
                    self.state = nil
                    return archive
                }
            } catch NativeVaultSyncError.unavailable {
                // Retain the received page on a disk write failure without requesting it again.
                throw NativeVaultSyncError.unavailable
            } catch ProjectGrantStorageError.unavailable {
                throw NativeVaultSyncError.unavailable
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                state = nil
                pendingPage = nil
                rejected = true
                throw error
            }
        }
    }

    private final class Progress {
        private let snapshotID: UUID
        private let capturedAt: Int
        private let expiresAt: Int
        private let exportedAt: String
        private let stats: NativeMemoryVaultPortability.Stats
        private let spool: NativeVaultSyncArchiveSpool
        private var pages: [NativeVaultSyncArchiveSpool.Page] = []
        private var tokens: Set<String> = []
        private(set) var nextToken: String?
        private var notes: [String: String] = [:]
        private var directories: Set<String> = []
        private var paths: Set<String> = []
        private var configKeys: Set<String> = []
        private var workspaceNames: [String: String] = [:]
        private var historyIDs: [String: Set<String>] = [:]
        private var revisionCount = 0
        private var contentBytes = 0

        init(first: NativeVaultSyncArchivePage, stagingRoot: URL) throws {
            snapshotID = first.snapshotId; capturedAt = first.capturedAt; expiresAt = first.expiresAt
            exportedAt = first.archive.exportedAt; stats = first.archive.stats
            spool = try NativeVaultSyncArchiveSpool(root: stagingRoot)
        }

        func append(_ page: NativeVaultSyncArchivePage) throws {
            let archive = page.archive
            guard snapshotID == page.snapshotId, capturedAt == page.capturedAt, expiresAt == page.expiresAt,
                  exportedAt == archive.exportedAt, stats.directories == archive.stats.directories,
                  stats.documents == archive.stats.documents, stats.revisions == archive.stats.revisions,
                  stats.bytes == archive.stats.bytes, pages.count < 62_001 else { throw NativeVaultSyncError.invalidResponse }
            let offset = pages.last.map { $0.offset + $0.count } ?? 0
            let staged = try spool.append(page.wireBytes, at: offset, pageCount: pages.count + 1)
            if let token = page.nextPageToken, !tokens.insert(token).inserted {
                throw NativeVaultSyncError.invalidResponse
            }
            for folder in archive.directories {
                try validatePath(folder, folder: true)
                guard paths.insert(Self.fold(folder)).inserted else { throw NativeVaultSyncError.invalidResponse }
                directories.insert(folder)
            }
            for note in archive.documents {
                try validatePath(note.path, folder: false)
                guard paths.insert(Self.fold(note.path)).inserted,
                      NativeVaultSyncArchivePage.safeTimestamp.contains(note.updatedAt) else {
                    throw NativeVaultSyncError.invalidResponse
                }
                try validateContent(note.content, size: note.size, digest: note.hash)
                notes[note.path] = note.hash
            }
            for workspace in archive.workspaceConfigs {
                guard NativeMemoryVault.validWorkspaceKey(workspace.workspaceKey[...]),
                      configKeys.insert(Self.fold(workspace.workspaceKey)).inserted, configKeys.count <= 2_000 else {
                    throw NativeVaultSyncError.invalidResponse
                }
                try rememberWorkspace(workspace.workspaceKey)
                do { try NativeMemoryVaultPortability.validateConfig(workspace.config) }
                catch { throw NativeVaultSyncError.invalidResponse }
                for path in workspace.config.selectedPaths {
                    try validatePath(path, folder: false, trackWorkspace: false)
                }
                if let path = workspace.config.defaultWriteFolder {
                    try validatePath(path, folder: true, allowScopeRoot: true, trackWorkspace: false)
                }
            }
            for group in archive.history ?? [] {
                try validatePath(group.path, folder: false)
                for revision in group.revisions {
                    guard revision.path.utf8.elementsEqual(group.path.utf8),
                          (1...80).contains(revision.id.utf8.count),
                          revision.id.range(of: "^[0-9]+-[a-f0-9-]+$", options: .regularExpression) != nil,
                          NativeVaultSyncArchivePage.safeTimestamp.contains(revision.createdAt),
                          ["overwrite", "delete", "restore"].contains(revision.reason),
                          historyIDs[group.path, default: []].insert(revision.id).inserted,
                          (historyIDs[group.path]?.count ?? 0) <= 20 else { throw NativeVaultSyncError.invalidResponse }
                    try validateContent(revision.content, size: revision.size, digest: revision.hash)
                    revisionCount += 1
                }
            }
            guard directories.count <= stats.directories, notes.count <= stats.documents,
                  revisionCount <= stats.revisions, contentBytes <= stats.bytes
            else { throw NativeVaultSyncError.invalidResponse }
            pages.append(staged)
            nextToken = page.nextPageToken
        }

        func finish(cursor: String, identity: NativeCredentialKey) throws -> NativeVaultSyncCapturedArchive {
            guard directories.count == stats.directories, notes.count == stats.documents,
                  revisionCount == stats.revisions, contentBytes == stats.bytes else {
                throw NativeVaultSyncError.invalidResponse
            }
            // Scope roots and workspaces/<key> are implicit in the native export contract.
            let folderBytes = Set(directories.map { Data($0.utf8) })
            for path in Array(directories) + Array(notes.keys) {
                let parts = path.split(separator: "/")
                let implicitDepth = parts[0] == "workspaces" ? 2 : 1
                if parts.count > implicitDepth + 1,
                   !folderBytes.contains(Data(parts.dropLast().joined(separator: "/").utf8)) {
                    throw NativeVaultSyncError.invalidResponse
                }
            }
            let notePaths = Set(notes.keys.map { Data($0.utf8) })
            guard historyIDs.keys.allSatisfy({ notePaths.contains(Data($0.utf8)) }) else {
                throw NativeVaultSyncError.invalidResponse
            }
            return NativeVaultSyncCapturedArchive(identity: identity, snapshotID: snapshotID, cursor: cursor, stats: stats,
                                                  revisions: notes, workspaceKeys: workspaceNames.values.sorted(),
                                                  spool: spool, pages: pages)
        }

        private static func fold(_ value: String) -> String {
            value.precomposedStringWithCanonicalMapping.lowercased(with: Locale(identifier: "en_US"))
        }

        private func validatePath(_ path: String, folder: Bool, allowScopeRoot: Bool = false,
                                  trackWorkspace: Bool = true) throws {
            do {
                try NativeMemoryVaultPortability.validatePath(path, folder: folder, allowScopeRoot: allowScopeRoot)
            } catch { throw NativeVaultSyncError.invalidResponse }
            let parts = path.split(separator: "/")
            guard !parts.contains(where: { [".fusion", ".fusion-native-vault"].contains($0.lowercased()) }),
                  !path.unicodeScalars.contains(where: {
                      $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
                  }) else { throw NativeVaultSyncError.invalidResponse }
            if trackWorkspace, parts.first == "workspaces" { try rememberWorkspace(String(parts[1])) }
        }

        private func rememberWorkspace(_ workspace: String) throws {
            let key = Self.fold(workspace)
            if let seen = workspaceNames[key], !seen.utf8.elementsEqual(workspace.utf8) {
                throw NativeVaultSyncError.invalidResponse
            }
            workspaceNames[key] = workspace
        }

        private func validateContent(_ content: String, size: Int, digest: String) throws {
            guard (0...100_000).contains(size), size == content.utf8.count,
                  digest == NativeMemoryVaultPortability.digest(content) else { throw NativeVaultSyncError.invalidResponse }
            contentBytes += size
        }
    }
}

private final class NativeVaultSyncArchiveSpool: @unchecked Sendable {
    struct Page: Sendable {
        let offset: Int
        let count: Int
        let digest: SHA256.Digest
    }

    private let descriptor: Int32

    init(root: URL) throws {
        // Reuse the existing app-private directory and volume checks.
        let root = try ProjectFileWriteRecoveryBootstrap(appRoot: root, budget: ProjectResourceBudget()).prepare()
        let directory = try AgentWorkspaceRoot.openAbsoluteDirectory(root.path)
        let identity = try directory.metadata()
        guard identity.owner == geteuid(), identity.mode & 0o7777 == 0o700 else { throw NativeVaultSyncError.unavailable }
        let name = UUID().uuidString
        let fd = openat(directory.value, name, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw NativeVaultSyncError.unavailable }
        // The staged data is unreachable by path and disappears when the descriptor closes.
        var metadata = stat()
        if fstat(fd, &metadata) != 0 || metadata.st_uid != geteuid() ||
            metadata.st_mode & (S_IFMT | 0o7777) != (S_IFREG | 0o600) ||
            metadata.st_nlink != 1 || unlinkat(directory.value, name, 0) != 0 {
            close(fd)
            throw NativeVaultSyncError.unavailable
        }
        guard fstat(fd, &metadata) == 0, metadata.st_nlink == 0 else {
            close(fd)
            throw NativeVaultSyncError.unavailable
        }
        descriptor = fd
    }

    deinit { close(descriptor) }

    func append(_ data: Data, at offset: Int, pageCount: Int) throws -> Page {
        // The server cap applies to archive rows. Reserve additional bounded space for page envelopes.
        guard offset + data.count <= 256_000_000 + pageCount * 1_024 else {
            throw NativeVaultSyncError.archiveLimit
        }
        try data.withUnsafeBytes { buffer in
            try transfer(buffer.count, offset: offset) { position, count in
                pwrite(descriptor, buffer.baseAddress!.advanced(by: position), count, off_t(offset + position))
            }
        }
        return Page(offset: offset, count: data.count, digest: SHA256.hash(data: data))
    }

    func read(_ page: Page) throws -> Data {
        var data = Data(count: page.count)
        try data.withUnsafeMutableBytes { buffer in
            try transfer(buffer.count, offset: page.offset) { position, count in
                pread(descriptor, buffer.baseAddress!.advanced(by: position), count, off_t(page.offset + position))
            }
        }
        guard SHA256.hash(data: data) == page.digest else { throw NativeVaultSyncError.invalidResponse }
        return data
    }

    private func transfer(_ total: Int, offset: Int, io: (Int, Int) -> Int) throws {
        guard total > 0, offset >= 0 else { throw NativeVaultSyncError.invalidResponse }
        var position = 0
        while position < total {
            let count = io(position, total - position)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw NativeVaultSyncError.unavailable }
            position += count
        }
    }
}
