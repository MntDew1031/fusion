import Darwin
import Foundation
import FusionCore

/// The host, not the model runtime, owns the selected root descriptor.
actor NativeMemoryVault {
    struct Entry: Codable, Sendable { let path: String; let isFolder: Bool }
    struct EditorInventory: Sendable {
        let entries: [Entry]
        let isPlainMarkdown: Bool
        let fusionFoldersReady: Bool
        var treeCapacityExceeded = false
    }
    struct Document: Codable, Sendable {
        let path: String; let text: String; let hash: String; let revision: String
    }
    struct Recovery: Codable, Identifiable, Equatable, Sendable {
        let id: String; let path: String; let isFolder: Bool
    }
    struct SearchResult: Sendable { let path: String; let excerpt: String; let updatedAt: Int }
    struct RevisionSummary: Identifiable, Sendable { let id: String; let path: String; let created: Date }
    struct Revision: Identifiable, Sendable { let id: String; let path: String; let created: Date; let text: String }
    struct InventoryCounts: Sendable {
        let shared: Int; let currentWorkspace: Int; let handoffs: Int; let otherWorkspaces: Int
    }
    struct PinnedContext: Sendable {
        let loaded: [Document]; let omitted: [String]; let outsideWorkspace: [String]; let bytes: Int
        let inventoryCounts: InventoryCounts; let formatted: String
    }
    struct Connected: Sendable { let outgoing: [String]; let incoming: [String]; let unresolved: Int; let partial: Bool }
    struct Configuration: Codable, Sendable {
        var defaultFolder = "shared"
        var pins: [String] = []
        /// Local workspace preference; absent entries preserve imported/default behavior.
        var sharedPreloadOverrides: [String: Bool]?
    }
    enum Failure: LocalizedError {
        case invalidPath, conflict, unavailable, capacity, uncertain, editorPathTooLong, editorNoteTooLarge, editorSetupRequired
        var errorDescription: String? {
            switch self {
            case .invalidPath: "Choose a supported text file or folder inside this vault."
            case .conflict: "The note or destination changed. Reload it or keep your edit as a copy."
            case .unavailable: "The vault or selected item is unavailable."
            case .capacity: "The vault operation exceeded its file or folder limit."
            case .uncertain: "The change could not be verified. Inspect the affected path and vault recovery area before retrying."
            case .editorPathTooLong: "This note’s relative path exceeds the 1,024-byte editor limit."
            case .editorNoteTooLarge: "This note exceeds the 100,000-byte editor limit."
            case .editorSetupRequired: "Set up Fusion folders in Vault before writing to a missing memory folder."
            }
        }
    }

    // Invalidate before replacing or forgetting the shared picker record.
    final class Lease: @unchecked Sendable {
        private let lock = NSLock()
        private var revoked = false
        func revoke() { lock.withLock { revoked = true } }
        func active<T>(_ operation: () throws -> T) throws -> T {
            try lock.withLock {
                guard !revoked else { throw Failure.unavailable }
                try Task.checkCancellation()
                return try operation()
            }
        }
    }

    struct WriteAuthorization: Sendable {
        let fence: NativeWorkspacePublicationFence
        let grantID: String
    }

    struct ImportPublication: Sendable {
        let lease: Lease
        let deadline: Date
        let now: @Sendable () -> Date

        func active<T>(_ operation: () throws -> T) throws -> T {
            do {
                return try lease.active {
                    guard now() < deadline else { throw CancellationError() }
                    return try operation()
                }
            } catch Failure.unavailable {
                throw CancellationError()
            }
        }
    }

    private struct SecurityMetadata: Equatable {
        let mode: mode_t; let owner: uid_t; let group: gid_t; let flags: UInt32
    }

    private func securityMetadata(_ file: AgentWorkspaceDescriptor) throws -> SecurityMetadata {
        let before = try descriptorIO.metadata(of: file.value)
        _ = try root.requirePlainMetadata(file)
        var value = stat()
        guard Darwin.fstat(file.value, &value) == 0,
              try descriptorIO.metadata(of: file.value) == before else { throw Failure.conflict }
        // Nonempty ACLs, flags, special mode bits and other xattrs are refused, never discarded.
        return .init(mode: value.st_mode, owner: value.st_uid, group: value.st_gid,
                     flags: value.st_flags)
    }

    private func legacyProvenance(_ file: AgentWorkspaceDescriptor) throws -> Data? {
        // Only v1 history receipts require the historical provenance fingerprint.
        // Current editing and v2 receipts leave this OS-managed attribute alone.
        if let overridden = provenanceOverride?(file.value) { return overridden }
        let count = fgetxattr(file.value, "com.apple.provenance", nil, 0, 0, 0)
        if count < 0, errno == ENOATTR { return nil }
        guard count >= 0, count <= 256 else { throw Failure.unavailable }
        var bytes = [UInt8](repeating: 0, count: max(count, 1))
        guard fgetxattr(file.value, "com.apple.provenance", &bytes, count, 0, 0) == count else { throw Failure.conflict }
        return Data(bytes.prefix(count))
    }

    static let scopes = ["shared", "workspaces", "handoffs"]
    private static let maximumBytes = 100_000
    private static let maximumEntries = 1_000
    private static let home = ".fusion-native-vault"
    private static let history = home + "/history"
    private static let historyLimit = 20
    private struct HistoryReceipt: Codable {
        let version: Int
        let id: String
        let path: String
        let created: Date
        let directoryIdentity: Data
        let noteIdentity: Data
        let hash: String
        let revision: String
    }
    private struct HistoryWitness {
        let receipt: HistoryReceipt
        let receiptMetadata: ProjectContentMetadata
        let noteMetadata: ProjectContentMetadata
        let noteRevision: String
    }
    private let importID = UUID()
    private let importWitnessDirectory: URL
    private var importRecoveryChecked = false
    private var importRecoveryMessages: [String] = []
    private let root: AgentWorkspaceRoot
    private let rootIdentity: ProjectDescriptorIdentity
    private let lease: Lease
    private let beforeExchange: (@Sendable (String) throws -> Void)?
    // Deterministic v1 compatibility fixtures; current writes never consult provenance.
    private let provenanceOverride: (@Sendable (Int32) -> Data?)?
    private let descriptorIO = ProjectContentPOSIXFileSystem()
    private let editorInventoryBudget = ProjectResourceBudget()
    private typealias Parent = (path: String, leaf: String, fd: AgentWorkspaceDescriptor, chain: [AgentWorkspaceMetadata])

    init(url: URL, lease: Lease = .init(), beforeExchange: (@Sendable (String) throws -> Void)? = nil,
         provenanceOverride: (@Sendable (Int32) -> Data?)? = nil,
         importWitnessDirectory: URL = NativeMemoryVaultImportTransaction.defaultWitnessDirectory) throws {
        let opened = try AgentWorkspaceRoot(url: url)
        guard try ProjectContentPOSIXFileSystem().isLocalAPFS(opened.descriptor.value) else { throw Failure.unavailable }
        rootIdentity = try ProjectDescriptorIdentity.read(opened.descriptor.value)
        root = opened; self.lease = lease; self.beforeExchange = beforeExchange
        self.provenanceOverride = provenanceOverride
        self.importWitnessDirectory = importWitnessDirectory
    }

    private func validate() throws {
        try lease.active { try root.validate() }
    }

    private func check() throws {
        try validate()
        if !importRecoveryChecked { _ = try recoverInterruptedImports() }
    }

    func recoverInterruptedImports(importHook: NativeMemoryVaultImportTransaction.Hook? = nil) throws -> [String] {
        try lease.active {
            try root.validate()
            guard flock(root.descriptor.value, LOCK_EX | LOCK_NB) == 0 else { throw Failure.conflict }
            defer { _ = flock(root.descriptor.value, LOCK_UN) }
            importRecoveryMessages = try NativeMemoryVaultImportTransaction.recover(
                root: root, witnessDirectory: importWitnessDirectory, hook: importHook)
            importRecoveryChecked = true
            return importRecoveryMessages
        }
    }

    func importRecoveryNotices() throws -> [String] {
        try check()
        return importRecoveryMessages
    }

    static let maximumScopedPathBytes = 240

    static func validWorkspaceKey(_ key: Substring) -> Bool {
        !key.isEmpty && key.utf8.count <= 80 && key.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 || $0 == 45
        }
    }

    private func components(_ path: String, folder: Bool) throws -> [String] {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard path.utf8.count <= Self.maximumScopedPathBytes, let scope = parts.first,
              Self.scopes.contains(scope), folder || parts.count >= (scope == "workspaces" ? 3 : 2)
        else { throw Failure.invalidPath }
        do { try NativeMemoryGalaxySnapshotReader.validatePath(parts, directory: folder, vaultTypes: true) }
        catch { throw Failure.invalidPath }
        if scope == "workspaces", parts.count > 1 {
            guard Self.validWorkspaceKey(parts[1][...]) else { throw Failure.invalidPath }
        }
        return parts
    }

    private func parent(_ path: String) throws -> Parent {
        var parts = path.split(separator: "/").map(String.init)
        let leaf = parts.removeLast()
        let base = parts.isEmpty ? "." : parts.joined(separator: "/")
        let (fd, chain) = try root.open(path: base, directory: true)
        return (base, leaf, fd, chain)
    }

    private func metadata(_ fd: AgentWorkspaceDescriptor, _ leaf: String) throws -> ProjectContentMetadata? {
        try descriptorIO.metadataIfPresent(at: Data(leaf.utf8), in: fd.value)
    }

    private func kind(_ fd: AgentWorkspaceDescriptor, _ leaf: String) throws -> Bool? {
        guard let value = try metadata(fd, leaf) else { return nil }
        guard value.identity.device == root.identity.device else { throw Failure.invalidPath }
        if value.identity.isDirectory { return true }
        guard value.identity.fileType == S_IFREG, value.linkCount == 1 else { throw Failure.invalidPath }
        return false
    }

    private func directory(_ path: String, authorize: WriteAuthorization? = nil,
                           exclusive: Bool = false) throws {
        let p = try parent(path)
        if try kind(p.fd, p.leaf) == true {
            if exclusive { throw Failure.conflict }
            return
        }
        let rootFD = root.descriptor.value
        let temp = ".fusion-vault-folder-" + UUID().uuidString.lowercased()
        let result = try lease.active {
            let create = { Darwin.mkdirat(rootFD, temp, 0o700) }
            return try authorize.map { try $0.fence.performAuthorized(grantID: $0.grantID, operation: create) } ?? create()
        }
        guard result == 0, let witness = try metadata(root.descriptor, temp) else { throw Failure.unavailable }
        defer {
            if (try? metadata(root.descriptor, temp)?.identity) == witness.identity {
                _ = Darwin.unlinkat(rootFD, temp, AT_REMOVEDIR)
            }
        }
        try lease.active {
            try root.verify(path: p.path, directory: true, chain: p.chain)
            guard try metadata(root.descriptor, temp)?.identity == witness.identity else { throw Failure.conflict }
            let commit = {
                Darwin.renameatx_np(rootFD, temp, rootFD, path, self.moveFlags | UInt32(RENAME_EXCL))
            }
            let status = try authorize.map { try $0.fence.performAuthorized(grantID: $0.grantID, operation: commit) } ?? commit()
            if status != 0 {
                if !exclusive, errno == EEXIST, try kind(p.fd, p.leaf) == true { return }
                throw Failure.conflict
            }
            guard try metadata(p.fd, p.leaf)?.identity == witness.identity else { throw Failure.uncertain }
        }
    }

    func ensureScopes() throws {
        try check()
        for scope in Self.scopes { try directory(scope) }
    }

    /// A plain folder needs only the metadata scan. Replay any witnessed import before listing its paths.
    func editorInventory(allowManagedOverflowFallback: Bool = true) throws -> EditorInventory {
        try validate()
        if try NativeMemoryVaultImportTransaction.hasPendingRecovery(root: root, witnessDirectory: importWitnessDirectory) {
            _ = try recoverInterruptedImports()
        }
        if (try? storedConfiguration()) != nil || (try? root.open(path: Self.workspaceConfigurations, directory: true)) != nil {
            return try managedEditorInventory(fusionFoldersReady: scopeFolders().ready.count == Self.scopes.count)
        }
        let markdown: [Entry]
        do {
            markdown = try NativeMemoryGalaxySnapshotReader().markdownPaths(
                rootDescriptor: root.descriptor.value, rootIdentity: rootIdentity, budget: editorInventoryBudget
            ).map { Entry(path: $0.path, isFolder: $0.isDirectory) }
        } catch NativeMemoryGalaxyError.tooLarge {
            let scopes = try scopeFolders()
            let ready = scopes.ready.count == Self.scopes.count
            if allowManagedOverflowFallback, !scopes.blocked, !scopes.ready.isEmpty, try hasScopedContent() {
                return try managedEditorInventory(fusionFoldersReady: ready)
            }
            try validate()
            return .init(entries: [], isPlainMarkdown: true, fusionFoldersReady: ready, treeCapacityExceeded: true)
        } catch NativeMemoryGalaxyError.cancelled { throw CancellationError() }

        let result = try classifyEditorInventory(markdown)
        try validate()
        return result
    }

    private func classifyEditorInventory(_ markdown: [Entry]) throws -> EditorInventory {
        let folders = Set(markdown.lazy.filter(\.isFolder).map(\.path))
        let canonical = Self.scopes.filter { folders.contains($0) }
        let ready = canonical.count == Self.scopes.count
        let plain = EditorInventory(entries: markdown, isPlainMarkdown: true, fusionFoldersReady: ready)
        guard !canonical.isEmpty,
              markdown.allSatisfy({ (try? components($0.path, folder: $0.isFolder)) != nil }) else { return plain }
        if !ready, try scopeFolders().blocked { return plain }
        // Partial legacy vaults need actual managed content to disambiguate an ordinary folder.
        if !ready, !markdown.contains(where: { !$0.isFolder }), try !hasScopedContent() { return plain }
        return try managedEditorInventory(fusionFoldersReady: ready)
    }

    private func hasScopedContent() throws -> Bool {
        do { return try scopedEntries().contains { !$0.isFolder } }
        catch Failure.capacity, AgentWorkspaceFailure.enumerationLimit { return true }
    }

    private func managedEditorInventory(fusionFoldersReady: Bool) throws -> EditorInventory {
        try check()
        let result: EditorInventory
        do {
            result = .init(entries: try scopedEntries(), isPlainMarkdown: false, fusionFoldersReady: fusionFoldersReady)
        } catch Failure.capacity, AgentWorkspaceFailure.enumerationLimit {
            result = .init(entries: [], isPlainMarkdown: false, fusionFoldersReady: fusionFoldersReady, treeCapacityExceeded: true)
        }
        try validate()
        return result
    }

    /// Only the explicit setup command creates missing scope folders in an ordinary vault.
    func setUpFusionFolders() throws {
        try validate()
        let rootFD = root.descriptor.value
        guard flock(rootFD, LOCK_EX | LOCK_NB) == 0 else { throw Failure.conflict }
        defer { _ = flock(rootFD, LOCK_UN) }
        let before = try scopeFolders()
        guard !before.blocked else { throw Failure.conflict }
        for scope in Self.scopes where !before.ready.contains(scope) {
            try directory(scope, exclusive: true)
        }
        guard try scopeFolders().ready.count == Self.scopes.count else { throw Failure.uncertain }
        try validate()
    }

    private func scopeFolders() throws -> (ready: Set<String>, blocked: Bool) {
        var occupied: [Data: ProjectDescriptorIdentity] = [:]
        for scope in Self.scopes {
            if let existing = try metadata(root.descriptor, scope) {
                occupied[Data(scope.utf8)] = existing.identity
            }
        }
        let possible = occupied.filter { $0.value.device == rootIdentity.device && $0.value.isDirectory }
        guard !possible.isEmpty else { return ([], !occupied.isEmpty) }

        // A lookup can match a differently spelled entry on case-insensitive APFS.
        let filesystem = ReaderPOSIXFileSystem()
        let fd = try filesystem.openDirectory(at: Data([46]), in: root.descriptor.value)
        let stream: any ReaderDirectoryStream
        do { stream = try filesystem.makeStream(owning: fd) }
        catch { filesystem.close(fd); throw error }
        defer { stream.close() }
        guard try filesystem.metadata(of: fd).identity == rootIdentity else { throw Failure.conflict }
        var ready: Set<String> = []
        var visited = 0
        while ready.count < possible.count, let name = try stream.nextName() {
            try Task.checkCancellation()
            if name == Data([46]) || name == Data([46, 46]) { continue }
            visited += 1
            guard visited <= NativeMemoryGalaxyLimits.maximumEntries else { throw Failure.capacity }
            guard let expected = possible[name] else { continue }
            let scope = String(decoding: name, as: UTF8.self)
            guard try metadata(root.descriptor, scope)?.identity == expected else { throw Failure.conflict }
            ready.insert(scope)
        }
        return (ready, ready.count != occupied.count)
    }

    func entries() throws -> [Entry] {
        try check()
        let result = try scopedEntries()
        try check()
        return result
    }

    private func scopedEntries() throws -> [Entry] {
        var result: [Entry] = []
        func visit(_ path: String) throws {
            guard result.count < Self.maximumEntries else { throw Failure.capacity }
            result.append(.init(path: path, isFolder: true))
            let p = try parent(path)
            guard try kind(p.fd, p.leaf) == true else { return }
            for entry in try root.entries(path: path) {
                guard entry.kind == "directory" || entry.kind == "file",
                      (try? components(entry.path, folder: entry.kind == "directory")) != nil else { continue }
                if entry.kind == "directory" { try visit(entry.path) }
                else {
                    guard result.count < Self.maximumEntries else { throw Failure.capacity }
                    result.append(.init(path: entry.path, isFolder: false))
                }
            }
        }
        for scope in Self.scopes { try visit(scope) }
        return result
    }

    private func hash(_ bytes: Data) -> String { root.mutationHash(bytes) }

    private func content(_ path: String) throws -> (Document, ProjectContentMetadata) {
        let p = try parent(path)
        guard try kind(p.fd, p.leaf) == false, let before = try metadata(p.fd, p.leaf) else { throw Failure.unavailable }
        let result = try root.read(path: path, maximumBytes: Self.maximumBytes)
        let (file, _) = try root.open(path: path, directory: false)
        let revision = try revision(of: file, expected: before)
        guard try metadata(p.fd, p.leaf) == before else { throw Failure.conflict }
        return (.init(path: path, text: result.text, hash: hash(result.bytes), revision: revision), before)
    }

    private func revision(of file: AgentWorkspaceDescriptor, expected: ProjectContentMetadata,
                          legacy: Bool = false) throws -> String {
        let suffix = legacy ? ":\(try legacyProvenance(file)?.base64EncodedString() ?? "absent")" : ""
        var value = stat()
        guard Darwin.fstat(file.value, &value) == 0,
              try descriptorIO.metadata(of: file.value) == expected else { throw Failure.conflict }
        return hash(Data("\(value.st_dev):\(value.st_ino):\(value.st_gen):\(value.st_mode):\(value.st_uid):\(value.st_gid):\(value.st_flags):\(value.st_size):\(value.st_mtimespec.tv_sec):\(value.st_mtimespec.tv_nsec):\(value.st_ctimespec.tv_sec):\(value.st_ctimespec.tv_nsec)\(suffix)".utf8))
    }

    private func plainMarkdownContent(_ path: String, at location: Parent) throws -> (Document, ProjectContentMetadata) {
        guard let before = try metadata(location.fd, location.leaf) else { throw Failure.unavailable }
        guard before.identity.fileType == S_IFREG, before.identity.device == rootIdentity.device,
              before.linkCount == 1 else { throw Failure.invalidPath }
        guard before.byteCount >= 0, before.flags & UInt32(SF_DATALESS) == 0 else { throw Failure.unavailable }
        guard before.byteCount <= Self.maximumBytes else { throw Failure.editorNoteTooLarge }

        let file = try AgentWorkspaceDescriptor(descriptorIO.openFile(at: Data(location.leaf.utf8), in: location.fd.value))
        try root.verify(path: location.path, directory: true, chain: location.chain)
        guard try descriptorIO.metadata(of: file.value) == before,
              try metadata(location.fd, location.leaf) == before else { throw Failure.conflict }
        var bytes = Data()
        let expectedSize = Int(before.byteCount)
        while bytes.count < expectedSize {
            try Task.checkCancellation()
            let count = min(ProjectFileContentWorker.chunkBytes, expectedSize - bytes.count)
            let chunk = try descriptorIO.read(file.value, offset: bytes.count, count: count)
            guard !chunk.isEmpty else { throw Failure.conflict }
            bytes.append(chunk)
        }
        let revision = try revision(of: file, expected: before)
        try root.verify(path: location.path, directory: true, chain: location.chain)
        guard try metadata(location.fd, location.leaf) == before,
              try descriptorIO.metadata(of: file.value) == before else { throw Failure.conflict }
        guard !bytes.contains(0), let text = String(data: bytes, encoding: .utf8) else { throw AgentWorkspaceFailure.notText }
        return (.init(path: path, text: text, hash: hash(bytes), revision: revision), before)
    }

    func read(_ path: String) throws -> Document {
        _ = try components(path, folder: false)
        try check()
        let result = try content(path).0
        try check()
        return result
    }

    private func validateEditorPath(_ path: String, plainMarkdown: Bool) throws {
        if plainMarkdown {
            guard path.utf8.count <= 1_024 else { throw Failure.editorPathTooLong }
            let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard NativeWorkspaceToolLimits.validPath(path),
                  (try? NativeMemoryGalaxySnapshotReader.validatePath(parts, directory: false)) != nil
            else { throw Failure.invalidPath }
        } else {
            _ = try components(path, folder: false)
        }
    }

    func readEditorNote(_ path: String, plainMarkdown: Bool) throws -> Document {
        try validateEditorPath(path, plainMarkdown: plainMarkdown)
        return try editorDocument(path, plainMarkdown: plainMarkdown)
    }

    private func editorDocument(_ path: String, plainMarkdown: Bool) throws -> Document {
        try validate()
        let result = try plainMarkdown ? plainMarkdownContent(path, at: parent(path)).0 : content(path).0
        try validate()
        return result
    }

    func saveEditorNote(_ path: String, text: String, expectedHash: String, expectedRevision: String,
                        plainMarkdown: Bool) throws -> Document {
        try validateEditorPath(path, plainMarkdown: plainMarkdown)
        return try persistNote(path, text: text, expectedHash: expectedHash, expectedRevision: expectedRevision,
                               plainMarkdown: plainMarkdown)
    }

    func containsCitationDocument(_ path: String) throws -> Bool {
        guard (try? components(path, folder: false)) != nil else { return false }
        try check()
        guard let location = try? parent(path),
              (try? kind(location.fd, location.leaf)) == false,
              let before = try? metadata(location.fd, location.leaf),
              let file = try? root.open(path: path, directory: false).0,
              (try? descriptorIO.metadata(of: file.value)) == before,
              (try? metadata(location.fd, location.leaf)) == before else { return false }
        try check()
        return true
    }

    /// Sync uses the hosted vault's inventory limits. The interactive tree and
    /// agent listing keep their existing, smaller limits.
    func syncEntries() throws -> [Entry] {
        try check()
        var result: [Entry] = []
        var remaining = 40_000
        var notes = 0
        func visit(_ path: String) throws {
            result.append(.init(path: path, isFolder: true))
            let location = try parent(path)
            guard try kind(location.fd, location.leaf) == true else { return }
            let listed = try root.entries(path: path, includeRecovery: true, scanLimit: remaining)
            remaining -= listed.count
            for entry in listed {
                guard !AgentWorkspaceRoot.isRecoveryName(entry.name),
                      entry.kind == "directory" || entry.kind == "file",
                      (try? components(entry.path, folder: entry.kind == "directory")) != nil else { continue }
                if entry.kind == "directory" {
                    try visit(entry.path)
                } else {
                    notes += 1
                    guard notes <= NativeVaultSyncJournal.maximumNotes else { throw Failure.capacity }
                    result.append(.init(path: entry.path, isFolder: false))
                }
            }
        }
        for scope in Self.scopes { try visit(scope) }
        try check()
        return result
    }

    func syncInventory(expected: Set<String>) throws -> [String: String] {
        let paths = try syncEntries().filter { !$0.isFolder && NativeVaultSyncCoordinator.shouldSync($0.path) }.map(\.path)
        var result: [String: String] = [:]
        for path in paths {
            try Task.checkCancellation()
            result[path] = try read(path).hash
        }
        for path in expected where result[path] == nil {
            try Task.checkCancellation()
            guard try syncDocument(path) == nil else { throw Failure.conflict }
        }
        return result
    }

    func syncDocument(_ path: String) throws -> Document? {
        let parts = try components(path, folder: false)
        try check()
        for length in 1...parts.count {
            let prefix = parts.prefix(length).joined(separator: "/")
            let location = try parent(prefix)
            guard let isDirectory = try kind(location.fd, location.leaf) else { return nil }
            guard isDirectory == (length < parts.count) else { throw Failure.conflict }
        }
        return try read(path)
    }

    func publishHostedNote(_ path: String, text: String?, replacing expectedHash: String?,
                           publication: ImportPublication) throws {
        try publication.active {
            let current = try syncDocument(path)
            guard current?.hash == expectedHash else { throw Failure.conflict }
            if let text {
                let parts = try components(path, folder: false)
                for length in 1..<parts.count { try directory(parts.prefix(length).joined(separator: "/")) }
                _ = try saveNote(path, text: text, expectedHash: expectedHash, expectedRevision: current?.revision)
            } else if let current {
                try remove(path, expecting: current)
            }
        }
    }

    func search(_ query: String, limit: Int = 20) throws -> [SearchResult] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty, limit > 0 else { return [] }
        var matches: [SearchResult] = []
        for entry in try entries().filter({ !$0.isFolder }).sorted(by: {
            $0.path.compare($1.path, locale: Locale(identifier: "en_US")) == .orderedAscending
        }) {
            let document = try read(entry.path)
            let lower = document.text.lowercased() as NSString
            let index = lower.range(of: needle).location
            guard index != NSNotFound || entry.path.lowercased().contains(needle) else { continue }
            let original = document.text as NSString
            let start = min(original.length, max(0, index == NSNotFound ? 0 : index - 120))
            let excerpt = original.substring(with: NSRange(location: start, length: min(360, original.length - start)))
            let p = try parent(entry.path)
            guard let metadata = try metadata(p.fd, p.leaf) else { throw Failure.unavailable }
            matches.append(.init(path: entry.path, excerpt: excerpt,
                                 updatedAt: Int(metadata.modificationSeconds * 1000 + metadata.modificationNanoseconds / 1_000_000)))
            if matches.count >= min(limit, 20) { break }
        }
        try check()
        return matches
    }

    func makeFolder(_ path: String) throws {
        guard try components(path, folder: true).count > 1 else { throw Failure.invalidPath }
        try check(); try ensureScopes()
        try directory(path, exclusive: true)
    }

    func save(_ path: String, text: String, expectedHash: String?, expectedRevision: String? = nil) throws -> Document {
        _ = try components(path, folder: false)
        try ensureScopes()
        return try saveNote(path, text: text, expectedHash: expectedHash, expectedRevision: expectedRevision)
    }

    private func saveNote(_ path: String, text: String, expectedHash: String?, expectedRevision: String? = nil,
                          authorize: WriteAuthorization? = nil) throws -> Document {
        _ = try components(path, folder: false)
        return try persistNote(path, text: text, expectedHash: expectedHash, expectedRevision: expectedRevision, authorize: authorize)
    }

    private func persistNote(_ path: String, text: String, expectedHash: String?, expectedRevision: String?,
                             authorize: WriteAuthorization? = nil, plainMarkdown: Bool = false) throws -> Document {
        let bytes = Data(text.utf8)
        guard bytes.count <= Self.maximumBytes else { throw plainMarkdown ? Failure.editorNoteTooLarge : Failure.capacity }
        guard !bytes.contains(0) else { throw Failure.capacity }
        try check()
        try write(path, bytes: bytes, expectedHash: expectedHash, expectedRevision: expectedRevision, authorize: authorize,
                  plainMarkdown: plainMarkdown)
        do { return try editorDocument(path, plainMarkdown: plainMarkdown) }
        catch { throw Failure.uncertain }
    }

    private var moveFlags: UInt32 { UInt32(RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH) }

    private func write(_ path: String, bytes: Data, expectedHash: String?, expectedRevision: String? = nil,
                       authorize: WriteAuthorization? = nil, plainMarkdown: Bool = false) throws {
        let destination = try parent(path)
        let old: (Document, ProjectContentMetadata)?
        if try kind(destination.fd, destination.leaf) == nil { old = nil }
        else if plainMarkdown { old = try plainMarkdownContent(path, at: destination) }
        else { old = try content(path) }
        guard old?.0.hash == expectedHash,
              expectedRevision == nil || old?.0.revision == expectedRevision else { throw Failure.conflict }
        if old?.0.hash == hash(bytes) { return }

        // Stage privately. Swap retains the actual displaced inode even if an
        // outside writer wins the interval between the final check and syscall.
        if let authorize, !authorize.fence.authorize(grantID: authorize.grantID) { throw CancellationError() }
        try directory(Self.home, authorize: authorize)
        let historyFolder = Self.history + "/" + hash(Data(path.utf8))
        if old != nil {
            try directory(Self.history, authorize: authorize)
            try directory(historyFolder, authorize: authorize)
            try pruneHistory(path, folder: historyFolder, authorize: authorize)
        }
        let token = "save-" + UUID().uuidString.lowercased()
        let stagingPath = (old == nil ? Self.home : historyFolder) + "/" + token
        try directory(stagingPath, authorize: authorize, exclusive: true)
        let stage = try parent(stagingPath + "/note")
        let stagingIdentity = try descriptorIO.metadata(of: stage.fd.value).identity
        var stagedIdentity: ProjectDescriptorIdentity?
        var published = false
        var historyDocument: Document?
        defer {
            if !published, let stagedIdentity, let actual = try? metadata(stage.fd, stage.leaf),
               actual.identity == stagedIdentity {
                _ = Darwin.unlinkat(stage.fd.value, stage.leaf, 0)
            }
            if !published || old == nil {
                _ = Darwin.unlinkat(stage.fd.value, "destination", 0)
                if let p = try? parent(stagingPath), (try? metadata(p.fd, p.leaf)?.identity) == stagingIdentity {
                    _ = Darwin.unlinkat(p.fd.value, p.leaf, AT_REMOVEDIR)
                }
            }
        }
        let staged = try lease.active {
            let create = {
                Darwin.openat(self.root.descriptor.value, stagingPath + "/note",
                    O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH | O_CLOEXEC, 0o600)
            }
            let fd = try authorize.map { try $0.fence.performAuthorized(grantID: $0.grantID, operation: create) } ?? create()
            return try AgentWorkspaceDescriptor(fd)
        }
        let proposedIdentity = try descriptorIO.metadata(of: staged.value).identity
        stagedIdentity = proposedIdentity
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = try lease.active {
                    let write = { Darwin.write(staged.value, raw.baseAddress!.advanced(by: offset), raw.count - offset) }
                    return try authorize.map { try $0.fence.performAuthorized(grantID: $0.grantID, operation: write) } ?? write()
                }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw Failure.unavailable }
                offset += count
            }
        }
        var originalFile: AgentWorkspaceDescriptor?
        var originalSecurity: SecurityMetadata?
        if let old {
            let (original, _) = try root.open(path: path, directory: false)
            originalFile = original
            guard try descriptorIO.metadata(of: original.value) == old.1 else { throw Failure.conflict }
            let snapshot = try securityMetadata(original)
            originalSecurity = snapshot
            guard fcopyfile(original.value, staged.value, nil, copyfile_flags_t(COPYFILE_STAT | COPYFILE_ACL)) == 0,
                  try securityMetadata(staged) == snapshot else { throw Failure.unavailable }
            // Plain files have no reproducible xattrs. Copy stat/ACL metadata only;
            // macOS owns provenance, and the staged text/hash stay independent.
            guard try descriptorIO.metadata(of: original.value) == old.1 else { throw Failure.conflict }
        }
        guard Darwin.fsync(staged.value) == 0, Darwin.fsync(stage.fd.value) == 0
        else { throw Failure.unavailable }
        let stagedWitness = plainMarkdown ? try descriptorIO.metadata(of: staged.value) : nil
        try lease.active {
            try root.verify(path: stage.path, directory: true, chain: stage.chain)
            try root.verify(path: destination.path, directory: true, chain: destination.chain)
            guard try metadata(destination.fd, destination.leaf) == old?.1,
                  try metadata(stage.fd, stage.leaf)?.identity == proposedIdentity else { throw Failure.conflict }
            let (linkedStage, _) = try root.open(path: stagingPath + "/note", directory: false)
            guard try descriptorIO.metadata(of: linkedStage.value).identity == proposedIdentity
            else { throw Failure.conflict }
            let flags = moveFlags | UInt32(old == nil ? RENAME_EXCL : RENAME_SWAP)
            let rootFD = root.descriptor.value
            let originalStage = stagingPath + "/note"
            if old != nil { try beforeExchange?(path) }
            if let stagedWitness {
                try root.verify(path: stage.path, directory: true, chain: stage.chain)
                try root.verify(path: destination.path, directory: true, chain: destination.chain)
                guard try metadata(stage.fd, stage.leaf) == stagedWitness,
                      try metadata(destination.fd, destination.leaf) == old?.1,
                      let originalFile, let originalSecurity,
                      try securityMetadata(originalFile) == originalSecurity else { throw Failure.conflict }
            }
            let commit = { Darwin.renameatx_np(rootFD, originalStage, rootFD, path, flags) }
            let result = try authorize.map { try $0.fence.performAuthorized(grantID: $0.grantID, operation: commit) } ?? commit()
            guard result == 0 else { throw Failure.conflict }
            published = true
            guard Darwin.fsync(destination.fd.value) == 0, Darwin.fsync(stage.fd.value) == 0
            else { throw Failure.uncertain }

            guard try metadata(destination.fd, destination.leaf)?.identity == proposedIdentity else { throw Failure.uncertain }
            if let old {
                let displacedIdentity = try metadata(stage.fd, stage.leaf)?.identity
                let moved = try? content(stagingPath + "/note")
                let displacedSecurity = originalFile.flatMap { try? securityMetadata($0) }
                if moved?.0.hash != old.0.hash || moved?.1.identity != old.1.identity ||
                    displacedSecurity == nil || displacedSecurity != originalSecurity {
                    guard let installed = try? metadata(destination.fd, destination.leaf),
                          installed.identity == proposedIdentity,
                          let displacedIdentity,
                          try metadata(stage.fd, stage.leaf)?.identity == displacedIdentity else { throw Failure.uncertain }
                    if Darwin.renameatx_np(rootFD, originalStage, rootFD, path, moveFlags | UInt32(RENAME_SWAP)) != 0 {
                        // Our still-published inode must not retain stale, looser access on failure.
                        _ = Darwin.fchmod(staged.value, 0)
                        throw Failure.uncertain
                    }
                    guard try metadata(destination.fd, destination.leaf)?.identity == displacedIdentity,
                          Darwin.fsync(destination.fd.value) == 0, Darwin.fsync(stage.fd.value) == 0
                    else { throw Failure.uncertain }
                    throw Failure.conflict
                }
                historyDocument = moved?.0
            }
        }
        if let old, let historyDocument {
            do {
                try lease.active {
                    try root.verify(path: stage.path, directory: true, chain: stage.chain)
                    guard try content(stagingPath + "/note").0.revision == historyDocument.revision else { throw Failure.conflict }
                    let receipt = HistoryReceipt(version: 2, id: token, path: path, created: Date(),
                        directoryIdentity: stagingIdentity.fileIdentity.bytes,
                        noteIdentity: old.1.identity.fileIdentity.bytes, hash: old.0.hash, revision: historyDocument.revision)
                    let data = try JSONEncoder().encode(receipt)
                    let create = {
                        Darwin.openat(self.root.descriptor.value, stagingPath + "/destination", O_WRONLY | O_CREAT | O_EXCL |
                            O_NOFOLLOW_ANY | O_RESOLVE_BENEATH | O_CLOEXEC, 0o600)
                    }
                    let fd = try AgentWorkspaceDescriptor(try authorize.map {
                        try $0.fence.performAuthorized(grantID: $0.grantID, operation: create)
                    } ?? create())
                    let writeReceipt = { data.withUnsafeBytes { Darwin.write(fd.value, $0.baseAddress, $0.count) } }
                    let count = try authorize.map {
                        try $0.fence.performAuthorized(grantID: $0.grantID, operation: writeReceipt)
                    } ?? writeReceipt()
                    guard count == data.count, Darwin.fsync(fd.value) == 0, Darwin.fsync(stage.fd.value) == 0
                    else { throw Failure.unavailable }
                }
            } catch { throw Failure.uncertain }
        }
    }

    private func historyWitness(_ entry: AgentWorkspaceEntry, path: String) throws -> HistoryWitness? {
        guard entry.kind == "directory", entry.name.hasPrefix("save-"),
              UUID(uuidString: String(entry.name.dropFirst(5))) != nil else { return nil }
        let (directory, _) = try root.open(path: entry.path, directory: true)
        let directorySecurity = try securityMetadata(directory)
        guard directorySecurity.mode & 0o777 == 0o700,
              Set(try root.entries(path: entry.path).map(\.name)) == ["note", "destination"] else { return nil }
        let (receiptFile, _) = try root.open(path: entry.path + "/destination", directory: false)
        guard try securityMetadata(receiptFile).mode & 0o777 == 0o600 else { return nil }
        let receiptMetadata = try descriptorIO.metadata(of: receiptFile.value)
        let data = try root.read(path: entry.path + "/destination", maximumBytes: 4096).bytes
        try StrictLocalJSONDocument.validate(data)
        let receipt = try JSONDecoder().decode(HistoryReceipt.self, from: data)
        guard (receipt.version == 1 || receipt.version == 2), receipt.id == entry.name, receipt.path == path,
              receipt.directoryIdentity == (try descriptorIO.metadata(of: directory.value)).identity.fileIdentity.bytes,
              try descriptorIO.metadata(of: receiptFile.value) == receiptMetadata else { return nil }
        let note = try content(entry.path + "/note")
        let (noteFile, _) = try root.open(path: entry.path + "/note", directory: false)
        _ = try securityMetadata(noteFile)
        let recordedRevision = receipt.version == 1
            ? try revision(of: noteFile, expected: note.1, legacy: true) : note.0.revision
        guard note.1.identity.fileIdentity.bytes == receipt.noteIdentity, note.0.hash == receipt.hash,
              recordedRevision == receipt.revision,
              note.1 == (try descriptorIO.metadata(of: noteFile.value)) else { return nil }
        return .init(receipt: receipt, receiptMetadata: receiptMetadata,
                     noteMetadata: note.1, noteRevision: note.0.revision)
    }

    private func revisions(_ path: String) throws -> [HistoryWitness] {
        _ = try components(path, folder: false)
        try check()
        let home = try parent(Self.home)
        guard try kind(home.fd, home.leaf) == true else { return [] }
        let archive = try parent(Self.history)
        guard try kind(archive.fd, archive.leaf) == true else { return [] }
        let folder = Self.history + "/" + hash(Data(path.utf8))
        let p = try parent(folder)
        guard try kind(p.fd, p.leaf) == true else { return [] }
        var result: [HistoryWitness] = []
        for entry in try root.entries(path: folder) {
            if let witness = try? historyWitness(entry, path: path) { result.append(witness) }
        }
        try check()
        return result.sorted {
            $0.receipt.created == $1.receipt.created
                ? $0.receipt.id > $1.receipt.id : $0.receipt.created > $1.receipt.created
        }
    }

    func history(_ path: String) throws -> [RevisionSummary] {
        var result = try revisions(path).map { RevisionSummary(id: $0.receipt.id, path: path, created: $0.receipt.created) }
        for item in try recovery() where !item.isFolder && item.path == path {
            let recovered = try content(Self.home + "/" + item.id + "/item")
            let created = Date(timeIntervalSince1970: TimeInterval(recovered.1.modificationSeconds)
                               + TimeInterval(recovered.1.modificationNanoseconds) / 1_000_000_000)
            result.append(.init(id: "deleted-" + item.id, path: path, created: created))
        }
        let ordered = result.sorted { $0.created == $1.created ? $0.id > $1.id : $0.created > $1.created }
        return Array((ordered.filter { $0.id.hasPrefix("deleted-") } +
                      ordered.filter { !$0.id.hasPrefix("deleted-") }).prefix(Self.historyLimit))
    }

    func readRevision(_ path: String, id: String) throws -> Revision {
        if id.hasPrefix("deleted-") {
            _ = try components(path, folder: false)
            guard let item = try recovery().first(where: { "deleted-" + $0.id == id && !$0.isFolder && $0.path == path })
            else { throw Failure.unavailable }
            let recovered = try content(Self.home + "/" + item.id + "/item")
            try check()
            return .init(id: id, path: path, created: Date(timeIntervalSince1970:
                TimeInterval(recovered.1.modificationSeconds) + TimeInterval(recovered.1.modificationNanoseconds) / 1_000_000_000),
                text: recovered.0.text)
        }
        guard let witness = try revisions(path).first(where: { $0.receipt.id == id }) else { throw Failure.unavailable }
        let folder = Self.history + "/" + hash(Data(path.utf8))
        let entry = AgentWorkspaceEntry(name: id, path: folder + "/" + id, kind: "directory")
        guard let current = try historyWitness(entry, path: path),
              current.receiptMetadata == witness.receiptMetadata,
              current.noteMetadata == witness.noteMetadata else { throw Failure.conflict }
        let archived = try content(entry.path + "/note")
        guard archived.1 == witness.noteMetadata, archived.0.hash == witness.receipt.hash,
              archived.0.revision == witness.noteRevision else { throw Failure.conflict }
        try check()
        return .init(id: id, path: path, created: witness.receipt.created, text: archived.0.text)
    }

    func restoreRevision(_ path: String, id: String, expectedHash: String?, expectedRevision: String? = nil) throws -> Document {
        let revision = try readRevision(path, id: id)
        try check()
        return try saveNote(path, text: revision.text, expectedHash: expectedHash, expectedRevision: expectedRevision)
    }

    private func pruneHistory(_ path: String, folder: String, authorize: WriteAuthorization?) throws {
        // Modified and unknown artifacts belong to the user, so they are never pruning candidates.
        var owned: [HistoryWitness] = []
        for entry in try root.entries(path: folder) {
            if let witness = try? historyWitness(entry, path: path) { owned.append(witness) }
        }
        owned.sort { $0.receipt.created < $1.receipt.created }
        for witness in owned.prefix(max(0, owned.count - Self.historyLimit + 1)) {
            let base = folder + "/" + witness.receipt.id
            let quarantine = folder + "/prune-" + UUID().uuidString.lowercased()
            try lease.active {
                let source = try parent(base)
                try root.verify(path: source.path, directory: true, chain: source.chain)
                let quarantineMove = {
                    Darwin.renameatx_np(self.root.descriptor.value, base, self.root.descriptor.value,
                                        quarantine, self.moveFlags | UInt32(RENAME_EXCL))
                }
                let moved = try authorize.map { try $0.fence.performAuthorized(grantID: $0.grantID, operation: quarantineMove) } ?? quarantineMove()
                guard moved == 0 else { throw Failure.conflict }
                let captured = AgentWorkspaceEntry(name: witness.receipt.id, path: quarantine, kind: "directory")
                guard let verified = try? historyWitness(captured, path: path),
                      verified.receiptMetadata == witness.receiptMetadata,
                      verified.noteMetadata == witness.noteMetadata else {
                    guard Darwin.renameatx_np(root.descriptor.value, quarantine, root.descriptor.value,
                        base, moveFlags | UInt32(RENAME_EXCL)) == 0 else { throw Failure.uncertain }
                    throw Failure.conflict
                }
                let note = try parent(quarantine + "/note")
                try root.verify(path: note.path, directory: true, chain: note.chain)
                guard try descriptorIO.metadata(of: note.fd.value).identity.fileIdentity.bytes == witness.receipt.directoryIdentity,
                      try metadata(note.fd, "note") == witness.noteMetadata,
                      try metadata(note.fd, "destination") == witness.receiptMetadata else { throw Failure.conflict }
                let prune = { Darwin.unlinkat(note.fd.value, "note", 0) }
                let result = try authorize.map { try $0.fence.performAuthorized(grantID: $0.grantID, operation: prune) } ?? prune()
                guard result == 0 else { throw Failure.unavailable }
                // Remove only our verified receipt and now-empty capsule; never recurse.
                guard try metadata(note.fd, "destination") == witness.receiptMetadata else { throw Failure.uncertain }
                let removeReceipt = { Darwin.unlinkat(note.fd.value, "destination", 0) }
                let receiptResult = try authorize.map { try $0.fence.performAuthorized(grantID: $0.grantID, operation: removeReceipt) } ?? removeReceipt()
                guard receiptResult == 0 else { throw Failure.uncertain }
                let capsule = try parent(quarantine)
                guard try metadata(capsule.fd, capsule.leaf)?.identity.fileIdentity.bytes == witness.receipt.directoryIdentity else { throw Failure.uncertain }
                let removeDirectory = { Darwin.unlinkat(capsule.fd.value, capsule.leaf, AT_REMOVEDIR) }
                let directoryResult = try authorize.map { try $0.fence.performAuthorized(grantID: $0.grantID, operation: removeDirectory) } ?? removeDirectory()
                guard directoryResult == 0, Darwin.fsync(capsule.fd.value) == 0 else { throw Failure.uncertain }
            }
        }
    }

    func keepCopy(_ path: String, text: String) throws -> Document {
        _ = try components(path, folder: false)
        let stem = (path as NSString).deletingPathExtension
        let ext = (path as NSString).pathExtension
        for suffix in 1...20 {
            let copy = stem + (suffix == 1 ? " copy.\(ext)" : " copy \(suffix).\(ext)")
            do { return try save(copy, text: text, expectedHash: nil) }
            catch Failure.conflict { continue }
        }
        throw Failure.capacity
    }

    private func rename(_ source: String, _ destination: String, folder: Bool,
                        expecting: ProjectContentMetadata? = nil) throws {
        let from = try parent(source), to = try parent(destination)
        guard source != destination, !destination.hasPrefix(source + "/"),
              try kind(from.fd, from.leaf) == folder,
              try kind(to.fd, to.leaf) == nil,
              let witness = try metadata(from.fd, from.leaf),
              expecting == nil || expecting == witness else { throw Failure.conflict }
        try lease.active {
            try root.verify(path: from.path, directory: true, chain: from.chain)
            try root.verify(path: to.path, directory: true, chain: to.chain)
            guard try metadata(from.fd, from.leaf) == witness,
                  Darwin.renameatx_np(root.descriptor.value, source, root.descriptor.value, destination, moveFlags | UInt32(RENAME_EXCL)) == 0
            else { throw Failure.conflict }
            guard try metadata(to.fd, to.leaf)?.identity == witness.identity else { throw Failure.uncertain }
        }
    }

    func move(_ path: String, to destination: String) throws {
        try check(); try ensureScopes()
        _ = try components(path, folder: true)
        let p = try parent(path)
        guard let folder = try kind(p.fd, p.leaf),
              try components(path, folder: folder).count > 1,
              try components(destination, folder: folder).count > 1 else { throw Failure.invalidPath }
        try rename(path, destination, folder: folder)
        var config = try configuration()
        let original = config
        func rebase(_ value: String) -> String {
            guard value == path || value.hasPrefix(path + "/") else { return value }
            return destination + String(value.dropFirst(path.count))
        }
        config.defaultFolder = rebase(config.defaultFolder)
        config.pins = config.pins.map(rebase)
        if config.defaultFolder != original.defaultFolder || config.pins != original.pins {
            do { try update(config) }
            catch { throw Failure.uncertain }
        }
    }

    func remove(_ path: String) throws { try remove(path, expecting: nil) }

    private func remove(_ path: String, expecting current: Document?) throws {
        try check()
        guard try components(path, folder: true).count > 1 else { throw Failure.invalidPath }
        let p = try parent(path)
        guard let folder = try kind(p.fd, p.leaf) else { throw Failure.unavailable }
        _ = try components(path, folder: folder)
        var expected: ProjectContentMetadata?
        if let current {
            let (verified, metadata) = try content(path)
            guard !folder, current.hash == verified.hash, current.revision == verified.revision
            else { throw Failure.conflict }
            expected = metadata
        }
        try directory(Self.home)
        let item = Recovery(id: UUID().uuidString.lowercased(), path: path, isFolder: folder)
        let base = Self.home + "/" + item.id
        try directory(base, exclusive: true)
        let record = try parent(base + "/record.json")
        let recordPath = base + "/record.json"
        let json = try JSONEncoder().encode(item)
        try lease.active {
            let fd = try AgentWorkspaceDescriptor(Darwin.openat(root.descriptor.value, recordPath,
                O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH | O_CLOEXEC, 0o600))
            let count = json.withUnsafeBytes { Darwin.write(fd.value, $0.baseAddress, $0.count) }
            guard count == json.count, Darwin.fsync(fd.value) == 0, Darwin.fsync(record.fd.value) == 0
            else { throw Failure.unavailable }
        }
        try rename(path, base + "/item", folder: folder, expecting: expected)
        if let current, try content(base + "/item").0.hash != current.hash {
            do { try recover(item) }
            catch { throw Failure.uncertain }
            throw Failure.conflict
        }
        var config = try configuration()
        if config.defaultFolder == path || config.defaultFolder.hasPrefix(path + "/") {
            config.defaultFolder = "shared"
            do { try update(config) }
            catch { throw Failure.uncertain }
        }
    }

    func recovery() throws -> [Recovery] {
        try check()
        let p = try parent(Self.home)
        guard try kind(p.fd, p.leaf) == true else { return [] }
        var result: [Recovery] = []
        for entry in try root.entries(path: Self.home) where entry.kind == "directory" && NativeWorkspaceToolLimits.validID(entry.name) {
            let record = try parent(entry.path + "/item")
            guard let folder = try kind(record.fd, record.leaf) else { continue }
            let data = Data(try content(entry.path + "/record.json").0.text.utf8)
            try StrictLocalJSONDocument.validate(data)
            let item = try JSONDecoder().decode(Recovery.self, from: data)
            guard item.id == entry.name, item.isFolder == folder else { throw Failure.invalidPath }
            _ = try components(item.path, folder: folder)
            result.append(item)
        }
        return result
    }

    func recover(_ item: Recovery) throws {
        guard try recovery().contains(item) else { throw Failure.unavailable }
        try rename(Self.home + "/" + item.id + "/item", item.path, folder: item.isFolder)
    }

    private static let workspaceConfigurations = home + "/workspaces"

    private func workspaceConfigurationPath(_ key: String) -> String {
        Self.workspaceConfigurations + "/" + key + ".json"
    }

    func workspaceConfiguration(_ key: String) throws -> NativeMemoryVaultPortability.Config? {
        try check()
        guard Self.validWorkspaceKey(key[...]) else { throw Failure.invalidPath }
        let path = workspaceConfigurationPath(key)
        for folder in [Self.home, Self.workspaceConfigurations] {
            let directory = try parent(folder)
            guard let exists = try kind(directory.fd, directory.leaf) else { return nil }
            guard exists else { throw Failure.invalidPath }
        }
        let file = try parent(path)
        guard let folder = try kind(file.fd, file.leaf) else { return nil }
        guard !folder else { throw Failure.invalidPath }
        let bytes = Data(try content(path).0.text.utf8)
        try StrictLocalJSONDocument.validate(bytes)
        let config = try JSONDecoder().decode(NativeMemoryVaultPortability.Config.self, from: bytes)
        try NativeMemoryVaultPortability.validateConfig(config)
        try check()
        return config
    }

    func workspaceKeys() throws -> [String] {
        try entries().compactMap { entry in
            let parts = entry.path.split(separator: "/")
            return entry.isFolder && parts.count == 2 && parts[0] == "workspaces" ? String(parts[1]) : nil
        }.sorted()
    }

    private var configurationPath: String { Self.home + "/configuration.json" }

    func configuration() throws -> Configuration {
        try check()
        return try storedConfiguration() ?? .init()
    }

    private func storedConfiguration() throws -> Configuration? {
        let p = try parent(Self.home)
        guard try kind(p.fd, p.leaf) == true else { return nil }
        let config = try parent(configurationPath)
        guard try kind(config.fd, config.leaf) == false else { return nil }
        let data = Data(try content(configurationPath).0.text.utf8)
        try StrictLocalJSONDocument.validate(data)
        let result = try JSONDecoder().decode(Configuration.self, from: data)
        _ = try components(result.defaultFolder, folder: true)
        guard result.pins.count <= 16 else { throw Failure.capacity }
        for path in result.pins { _ = try components(path, folder: false) }
        if let overrides = result.sharedPreloadOverrides {
            guard overrides.count <= Self.maximumEntries else { throw Failure.capacity }
            guard overrides.keys.allSatisfy({ Self.validWorkspaceKey($0[...]) }) else { throw Failure.invalidPath }
        }
        return result
    }

    private func update(_ config: Configuration) throws {
        try directory(Self.home)
        let p = try parent(configurationPath)
        let previous = try kind(p.fd, p.leaf) == nil ? nil : content(configurationPath).0.hash
        try write(configurationPath, bytes: JSONEncoder().encode(config), expectedHash: previous)
    }

    func setDefault(_ path: String) throws {
        _ = try components(path, folder: true)
        guard path != "workspaces" else { throw Failure.invalidPath }
        try ensureScopes()
        _ = try root.open(path: path, directory: true)
        var config = try configuration()
        config.defaultFolder = path
        try update(config)
    }

    func togglePin(_ path: String) throws {
        _ = try read(path)
        var config = try configuration()
        if let index = config.pins.firstIndex(of: path) { config.pins.remove(at: index) }
        else { guard config.pins.count < 16 else { throw Failure.capacity }; config.pins.append(path) }
        try update(config)
    }

    func sharedPreloadEnabled(workspaceKey: String) throws -> Bool {
        guard workspaceKey.isEmpty || Self.validWorkspaceKey(workspaceKey[...]) else { throw Failure.invalidPath }
        let local = try configuration()
        let imported = workspaceKey.isEmpty ? nil : try workspaceConfiguration(workspaceKey)
        return local.sharedPreloadOverrides?[workspaceKey] ?? imported?.includeShared ?? true
    }

    func setSharedPreload(_ enabled: Bool, workspaceKey: String) throws {
        guard Self.validWorkspaceKey(workspaceKey[...]) else { throw Failure.invalidPath }
        var config = try configuration()
        // Only an explicitly selected, existing workspace can acquire an override.
        _ = try root.open(path: "workspaces/" + workspaceKey, directory: true)
        var overrides = config.sharedPreloadOverrides ?? [:]
        overrides[workspaceKey] = enabled
        guard overrides.count <= Self.maximumEntries else { throw Failure.capacity }
        config.sharedPreloadOverrides = overrides
        try update(config)
    }

    func defaultWriteFolder(workspaceKey: String) throws -> String {
        let local = try configuration()
        let imported = workspaceKey.isEmpty ? nil : try workspaceConfiguration(workspaceKey)
        let folder = imported.map { $0.defaultWriteFolder ?? "workspaces/" + workspaceKey } ?? local.defaultFolder
        if folder == "shared" || folder == "handoffs" || folder.hasPrefix("shared/") || folder.hasPrefix("handoffs/") {
            return folder
        }
        let scope = "workspaces/" + workspaceKey
        return !workspaceKey.isEmpty && (folder == scope || folder.hasPrefix(scope + "/")) ? folder : "shared"
    }

    func context(workspaceKey: String, canInspect: Bool = true) throws -> PinnedContext {
        guard workspaceKey.isEmpty || Self.validWorkspaceKey(workspaceKey[...]) else { throw Failure.invalidPath }
        let all = try entries().filter { !$0.isFolder }
        let available = Set(all.map(\.path))
        let config = try configuration()
        let imported = workspaceKey.isEmpty ? nil : try workspaceConfiguration(workspaceKey)
        let workspace = "workspaces/\(workspaceKey)"
        let pins = imported?.selectedPaths ?? config.pins
        let includeShared = config.sharedPreloadOverrides?[workspaceKey] ?? imported?.includeShared ?? true
        func inScope(_ path: String) -> Bool {
            path.hasPrefix("shared/") || path.hasPrefix("handoffs/")
                || (!workspaceKey.isEmpty && path.hasPrefix(workspace + "/"))
        }
        func allowed(_ path: String) -> Bool {
            inScope(path) && (includeShared || !path.hasPrefix("shared/"))
        }
        var loaded: [Document] = [], omitted: [String] = [], bytes = 0
        var seen = Set<String>()
        for path in pins where available.contains(path) && allowed(path) && seen.insert(path).inserted {
            let document = try read(path)
            let size = document.text.utf8.count
            if size > 32_000 - bytes { omitted.append(path); continue }
            loaded.append(document); bytes += size
        }
        let defaultFolder = try defaultWriteFolder(workspaceKey: workspaceKey)
        let shared = all.filter { $0.path.hasPrefix("shared/") }.count
        let current = workspaceKey.isEmpty ? 0 : all.filter { $0.path.hasPrefix(workspace + "/") }.count
        let handoffs = all.filter { $0.path.hasPrefix("handoffs/") }.count
        let other = all.filter { $0.path.hasPrefix("workspaces/") && !$0.path.hasPrefix(workspace + "/") }.count
        let loadedText = loaded.isEmpty ? "\nNo memory files are pinned for this workspace."
            : loaded.map { "\n--- \($0.path) ---\n\($0.text)" }.joined(separator: "\n")
        let inspection = canInspect
            ? "File names from unrelated workspaces are not injected automatically; use inspectMemoryVault only when the user or task calls for cross-workspace context."
            : "File names and contents from unrelated workspaces are not injected into this isolated runtime."
        let truncation = omitted.isEmpty ? "" : canInspect
            ? "\nSome pinned files exceeded the preload budget. Use inspectMemoryVault to read them deliberately."
            : "\nSome pinned files exceeded the preload budget and are not available in this request."
        let formatted = "MEMORY VAULT (portable per-user files)\nCurrent workspace key: \(workspaceKey.isEmpty ? "none" : workspaceKey)\nDefault write folder: \(defaultFolder). Use this folder unless the user explicitly names a different Memory Vault destination.\nInventory counts: \(shared) shared, \(current) current workspace, \(handoffs) handoffs, \(other) other workspace. \(inspection)\nWhen a Memory Vault note materially informs your answer, cite its exact path as [Memory: shared/path.md], [Memory: handoffs/path.md], or [Memory: workspaces/<workspace-key>/path.md]. Never cite a memory you did not read.\nPinned context:\(loadedText)\(truncation)"
        try check()
        return .init(loaded: loaded, omitted: omitted,
                     outsideWorkspace: canInspect ? pins.filter { available.contains($0) && !allowed($0) } : [],
                     bytes: bytes,
                     inventoryCounts: .init(shared: shared, currentWorkspace: current,
                                            handoffs: handoffs, otherWorkspaces: other), formatted: formatted)
    }

    func connected(_ path: String, budget: Int = 1_000,
                   runtime: any NativeMemoryGalaxyBuilding = NativeMemoryGalaxyRuntime()) async throws -> Connected {
        let opened = try read(path)
        let selection = try NativeMemoryGalaxySelection.open(root.url, profileID: LocalProfileID(), windowID: UUID(), vaultTypes: true)
        var selected = stat()
        guard Darwin.fstat(selection.root.descriptor, &selected) == 0,
              selected.st_dev == root.identity.device, selected.st_ino == root.identity.inode else { throw Failure.conflict }
        let operation = NativeMemoryGalaxyOperation()
        let reader = NativeMemoryGalaxySnapshotReader()
        let capture = try reader.capture(selection, operation: operation)
        let bytes = try await runtime.build(capture.input, operation: operation)
        let graph = try MemoryGalaxyResultV2.decode(bytes)
        guard graph.snapshotId == capture.input.snapshotId else { throw Failure.conflict }
        try reader.validate(capture, selection: selection, operation: operation)
        try check()
        guard try read(path).revision == opened.revision else { throw Failure.conflict }
        let id = "note:\(path)"
        let notePaths = Dictionary(uniqueKeysWithValues: graph.nodes.filter { $0.kind == .note }.map { ($0.id, $0.path) })
        var outgoing: [String] = [], incoming: [String] = []
        var partial = graph.status == .partial
        for edge in graph.edges where edge.kind == .reference {
            if edge.source == id, let target = notePaths[edge.target] {
                if outgoing.count + incoming.count < max(0, budget) { outgoing.append(target) }
                else { partial = true }
            } else if edge.target == id, let source = notePaths[edge.source] {
                if outgoing.count + incoming.count < max(0, budget) { incoming.append(source) }
                else { partial = true }
            }
        }
        return .init(outgoing: outgoing.sorted(), incoming: incoming.sorted(),
                     unresolved: graph.unresolvedLinks, partial: partial)
    }

    struct ImportPreview: Sendable {
        let directories: [String]
        let documents: [NativeMemoryVaultPortability.Document]
        let conflicts: [String]
        let identical: [String]
        let revisions: [NativeMemoryVaultPortability.HistoryGroup]
        let skipped: [NativeMemoryVaultPortability.SkippedInput]
        let workspaceConfigs: [NativeMemoryVaultPortability.WorkspaceConfig]
        let workspaceConfigsToCreate: [NativeMemoryVaultPortability.WorkspaceConfig]
        let noteChoices: [String]
        fileprivate let vaultID: UUID
    }

    func exportArchive(includeHistory: Bool) throws -> Data {
        typealias Format = NativeMemoryVaultPortability
        let snapshot = try entries()
        let directories = snapshot.filter { entry in
            let count = entry.path.split(separator: "/").count
            return entry.isFolder && count >= (entry.path.hasPrefix("workspaces/") ? 3 : 2)
        }.map(\.path).sorted()
        var documents: [Format.Document] = []
        var history: [Format.HistoryGroup] = []
        var revisionCount = 0
        var totalBytes = 0
        func consume(_ count: Int) throws {
            totalBytes += count
            guard totalBytes <= Format.maximumExportBytes else {
                throw Format.Failure.invalid("This Memory Vault export exceeds the 12 MB portable export limit. Export again without version history.")
            }
        }
        for entry in snapshot.filter({ !$0.isFolder }).sorted(by: { $0.path < $1.path }) {
            let (note, metadata) = try content(entry.path)
            guard metadata.linkCount == 1 else { throw Failure.invalidPath }
            try consume(note.text.utf8.count)
            documents.append(.init(path: note.path, size: note.text.utf8.count,
                updatedAt: max(0, Int(metadata.modificationSeconds * 1000 + metadata.modificationNanoseconds / 1_000_000)),
                hash: note.hash, content: note.text))
            guard includeHistory else { continue }
            var saved: [Format.Revision] = []
            for witness in try revisions(note.path).prefix(Self.historyLimit) {
                let revision = try readRevision(note.path, id: witness.receipt.id)
                let createdAt = max(0, Int(revision.created.timeIntervalSince1970 * 1000))
                revisionCount += 1
                guard revisionCount <= Format.maximumRevisions else {
                    throw Format.Failure.invalid("This Memory Vault has more than 1,000 saved revisions. Export without version history.")
                }
                try consume(revision.text.utf8.count)
                let portableID = "\(createdAt)-" + revision.id.dropFirst(5)
                saved.append(.init(id: portableID, path: note.path, createdAt: createdAt, reason: "overwrite",
                    size: revision.text.utf8.count, hash: witness.receipt.hash, content: revision.text))
            }
            if !saved.isEmpty { history.append(.init(path: note.path, revisions: saved)) }
        }
        let config = try configuration()
        let workspaceConfigs = try snapshot.filter { $0.isFolder && $0.path.hasPrefix("workspaces/") &&
            $0.path.split(separator: "/").count == 2 }.map { entry in
            let workspace = String(entry.path.dropFirst("workspaces/".count))
            if let stored = try workspaceConfiguration(workspace) {
                return Format.WorkspaceConfig(workspaceKey: workspace, config: stored)
            }
            return Format.WorkspaceConfig(workspaceKey: workspace, config: .init(
                version: 1, includeShared: true,
                selectedPaths: config.pins.filter {
                    $0.hasPrefix(entry.path + "/") || $0.hasPrefix("shared/") || $0.hasPrefix("handoffs/")
                }, defaultWriteFolder: config.defaultFolder.hasPrefix(entry.path + "/") ||
                    config.defaultFolder == entry.path ? config.defaultFolder : nil, workspacePresentation: nil))
        }.sorted { $0.workspaceKey < $1.workspaceKey }
        let result = try Format.encode(.init(kind: "fusion.memory-vault", version: 1,
            exportedAt: ISO8601DateFormatter().string(from: Date()), directories: directories,
            documents: documents, workspaceConfigs: workspaceConfigs, history: includeHistory ? history : nil,
            stats: .init(directories: directories.count, documents: documents.count, revisions: revisionCount, bytes: totalBytes)))
        try check()
        return result
    }

    func previewArchive(_ archive: NativeMemoryVaultPortability.Archive,
                        mappings: [NativeMemoryVaultPortability.WorkspaceMapping], includeHistory: Bool,
                        excludingNotes: Set<String> = [], includeWorkspaceSettings: Bool = true) throws -> ImportPreview {
        let mapped = try NativeMemoryVaultPortability.map(archive, mappings: mappings)
        let configs = includeWorkspaceSettings ? mapped.workspaceConfigs : []
        return try previewImport(directories: mapped.directories + configs.map { "workspaces/" + $0.workspaceKey },
                                 documents: mapped.documents, history: includeHistory ? mapped.history ?? [] : [],
                                 skipped: [], workspaceConfigs: configs, excludingNotes: excludingNotes)
    }

    func previewFolder(_ plan: NativeMemoryVaultPortability.FolderPlan,
                       excludingNotes: Set<String> = []) throws -> ImportPreview {
        try previewImport(directories: plan.directories, documents: plan.entries.map {
            .init(path: $0.targetPath, size: $0.content.utf8.count, updatedAt: 0,
                  hash: NativeMemoryVaultPortability.digest($0.content), content: $0.content)
        }, history: [], skipped: plan.skipped, excludingNotes: excludingNotes)
    }

    private func previewImport(directories: [String], documents candidates: [NativeMemoryVaultPortability.Document],
                               history: [NativeMemoryVaultPortability.HistoryGroup],
                               skipped: [NativeMemoryVaultPortability.SkippedInput],
                               workspaceConfigs: [NativeMemoryVaultPortability.WorkspaceConfig] = [],
                               excludingNotes: Set<String> = []) throws -> ImportPreview {
        let documents = candidates.filter { !excludingNotes.contains($0.path) }
        let fold = { (value: String) in value.precomposedStringWithCanonicalMapping.lowercased(with: Locale(identifier: "en_US")) }
        let snapshot = try entries()
        var current: [String: [Entry]] = [:]
        for entry in snapshot { current[fold(entry.path), default: []].append(entry) }
        var incoming: [String: String] = [:]
        var allFolders: Set<String> = []
        func ancestors(_ path: String, includeLeaf: Bool) throws {
            let parts = try components(path, folder: includeLeaf)
            for count in 1..<(parts.count + (includeLeaf ? 1 : 0)) {
                allFolders.insert(parts.prefix(count).joined(separator: "/"))
            }
        }
        for path in directories { try ancestors(path, includeLeaf: true) }
        for note in documents { try ancestors(note.path, includeLeaf: false) }
        var conflicts: Set<String> = []
        var configsToCreate: [NativeMemoryVaultPortability.WorkspaceConfig] = []
        for item in workspaceConfigs {
            if let existing = try workspaceConfiguration(item.workspaceKey) {
                if existing != item.config { conflicts.insert("Workspace settings: " + item.workspaceKey) }
            } else { configsToCreate.append(item) }
        }
        var newFolders: [String] = []
        for path in allFolders.sorted() {
            let folded = fold(path)
            if let prior = incoming.updateValue(path, forKey: folded), prior != path { conflicts.insert(path) }
            let matches = current[folded] ?? []
            if matches.isEmpty {
                if let p = try? parent(path), try metadata(p.fd, p.leaf) != nil { conflicts.insert(path) }
                else { newFolders.append(path) }
            } else if matches.count != 1 || !matches[0].isFolder || !matches[0].path.utf8.elementsEqual(path.utf8) {
                conflicts.insert(path)
            } else if let p = try? parent(path), try metadata(p.fd, p.leaf) == nil {
                newFolders.append(path) // Absent virtual scope root.
            }
        }
        var identical: [String] = []
        var newNotes: [NativeMemoryVaultPortability.Document] = []
        for note in documents {
            let folded = fold(note.path)
            if incoming.updateValue(note.path, forKey: folded) != nil { conflicts.insert(note.path); continue }
            let matches = current[folded] ?? []
            if matches.isEmpty {
                if let p = try? parent(note.path), try metadata(p.fd, p.leaf) != nil { conflicts.insert(note.path) }
                else { newNotes.append(note) }
            } else if matches.count == 1, !matches[0].isFolder, matches[0].path.utf8.elementsEqual(note.path.utf8),
                      (try? read(note.path).hash) == note.hash {
                identical.append(note.path)
            } else { conflicts.insert(note.path) }
        }
        let activeNotes = snapshot.filter { !$0.isFolder }.count
        let nonRootFolders = snapshot.filter { $0.isFolder && !Self.scopes.contains($0.path) }.count
        guard activeNotes + newNotes.count <= 500,
              nonRootFolders + newFolders.filter({ !Self.scopes.contains($0) }).count <= 500 else {
            throw NativeMemoryVaultPortability.Failure.invalid("The restored Memory Vault would exceed the 500-file or 500-folder limit.")
        }
        let newPaths = Set(newNotes.map(\.path))
        let kept = history.filter { newPaths.contains($0.path) }.map {
            NativeMemoryVaultPortability.HistoryGroup(path: $0.path, revisions: Array($0.revisions.sorted {
                if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
                return $0.id > $1.id
            }.prefix(Self.historyLimit)))
        }
        try check()
        return .init(directories: newFolders, documents: newNotes, conflicts: conflicts.sorted(),
                     identical: identical, revisions: kept, skipped: skipped, workspaceConfigs: workspaceConfigs,
                     workspaceConfigsToCreate: configsToCreate, noteChoices: candidates.map(\.path).sorted(), vaultID: importID)
    }

    func applyImport(_ review: ImportPreview, beforePublish: (@Sendable (Int) throws -> Void)? = nil,
                     importHook: NativeMemoryVaultImportTransaction.Hook? = nil,
                     publication: ImportPublication? = nil) throws {
        guard review.vaultID == importID, review.conflicts.isEmpty else { throw Failure.conflict }
        let refreshed = try previewImport(directories: review.directories, documents: review.documents,
                                          history: review.revisions, skipped: review.skipped,
                                          workspaceConfigs: review.workspaceConfigs)
        guard refreshed.conflicts.isEmpty, refreshed.directories == review.directories,
              refreshed.documents.map(\.path) == review.documents.map(\.path) else { throw Failure.conflict }
        guard !review.directories.isEmpty || !review.documents.isEmpty || !refreshed.workspaceConfigsToCreate.isEmpty else { return }
        try lease.active {
            try root.validate()
            guard flock(root.descriptor.value, LOCK_EX | LOCK_NB) == 0 else { throw Failure.conflict }
            defer { _ = flock(root.descriptor.value, LOCK_UN) }
            importRecoveryChecked = false
            let transaction = try NativeMemoryVaultImportTransaction(
                root: root, witnessDirectory: importWitnessDirectory, hook: importHook)
            do {
                var directories = Set(review.directories)
                for group in review.revisions where !group.revisions.isEmpty {
                    let base = Self.history + "/" + hash(Data(group.path.utf8))
                    if let p = try? parent(base), try metadata(p.fd, p.leaf) != nil { throw Failure.conflict }
                    directories.insert(base)
                    if let p = try? parent(Self.history), try metadata(p.fd, p.leaf) == nil { directories.insert(Self.history) }
                }
                if !refreshed.workspaceConfigsToCreate.isEmpty {
                    if let p = try? parent(Self.workspaceConfigurations), try metadata(p.fd, p.leaf) == nil {
                        directories.insert(Self.workspaceConfigurations)
                    }
                }
                for path in directories.sorted() { _ = try transaction.addDirectory(path) }
                for note in review.documents { _ = try transaction.addFile(note.path, bytes: Data(note.content.utf8)) }
                for config in refreshed.workspaceConfigsToCreate {
                    _ = try transaction.addFile(workspaceConfigurationPath(config.workspaceKey), bytes: JSONEncoder().encode(config.config))
                }
                for group in review.revisions where !group.revisions.isEmpty {
                    let base = Self.history + "/" + hash(Data(group.path.utf8))
                    for revision in group.revisions {
                        let id = "save-" + UUID().uuidString.lowercased(), folder = base + "/" + id
                        let directoryIdentity = try transaction.addDirectory(folder)
                        let backingPath = try transaction.addFile(folder + "/note", bytes: Data(revision.content.utf8), container: folder)
                        let (document, item) = try content(backingPath)
                        let receipt = HistoryReceipt(version: 2, id: id, path: group.path,
                            created: Date(timeIntervalSince1970: Double(revision.createdAt) / 1000),
                            directoryIdentity: directoryIdentity, noteIdentity: item.identity.fileIdentity.bytes,
                            hash: document.hash, revision: document.revision)
                        _ = try transaction.addFile(folder + "/destination", bytes: JSONEncoder().encode(receipt), container: folder)
                    }
                }
                try transaction.prepareJournal()
                try transaction.publish(beforePublish: beforePublish, authorization: publication)
                importRecoveryMessages = try transaction.finish()
                guard !transaction.hasPendingRecovery else { throw Failure.uncertain }
                importRecoveryChecked = true
            } catch NativeMemoryVaultImportTransaction.SimulatedCrash.stopped {
                // The fixture stops the operation without signals or any rollback.
                importRecoveryChecked = false
                throw NativeMemoryVaultImportTransaction.SimulatedCrash.stopped
            } catch {
                importRecoveryMessages = (try? transaction.finish()) ?? ["Import rollback could not finish. Reopen the vault to retry recovery."]
                if transaction.hasPendingRecovery { throw Failure.uncertain }
                throw error
            }
        }
    }

    func publishExport(_ bytes: Data, to url: URL) throws {
        // Exclusive publication avoids replacing an unreviewed file in the picker destination.
        guard url.isFileURL, !url.lastPathComponent.isEmpty, url.lastPathComponent.lowercased().hasSuffix(".json")
        else { throw Failure.invalidPath }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let directory = try AgentWorkspaceRoot.openAbsoluteDirectory(url.deletingLastPathComponent().path)
        let temp = ".fusion-export-" + UUID().uuidString.lowercased()
        let staged = try AgentWorkspaceDescriptor(Darwin.openat(directory.value, temp,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600))
        let identity = try descriptorIO.metadata(of: staged.value).identity
        defer {
            if (try? metadata(directory, temp)?.identity) == identity { _ = Darwin.unlinkat(directory.value, temp, 0) }
        }
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(staged.value, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw Failure.unavailable }
                offset += count
            }
        }
        guard Darwin.fsync(staged.value) == 0 else { throw Failure.unavailable }
        try lease.active {
            try root.validate()
            let current = try AgentWorkspaceRoot.openAbsoluteDirectory(url.deletingLastPathComponent().path)
            guard try current.metadata().sameIdentity(as: directory.metadata()),
                  try metadata(directory, temp)?.identity == identity,
                  Darwin.renameatx_np(directory.value, temp, directory.value, url.lastPathComponent,
                                      moveFlags | UInt32(RENAME_EXCL)) == 0 else { throw Failure.conflict }
        }
    }

    func writeFromAgent(_ relative: String, text: String, expectedHash: String?, destination: String?,
                        authorize: WriteAuthorization? = nil) throws -> Document {
        if let authorize, !authorize.fence.authorize(grantID: authorize.grantID) { throw CancellationError() }
        try validate()
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, !Self.scopes.contains(parts[0]), relative.utf8.count <= 180 else { throw Failure.invalidPath }
        do { try NativeMemoryGalaxySnapshotReader.validatePath(parts, directory: false) }
        catch { throw Failure.invalidPath }
        let base = try destination ?? storedConfiguration()?.defaultFolder ?? "shared"
        guard base != "workspaces" else { throw Failure.invalidPath }
        _ = try components(base, folder: true)
        if base == "shared" || base == "handoffs", try kind(root.descriptor, base) == nil {
            if let authorize, !authorize.fence.authorize(grantID: authorize.grantID) { throw CancellationError() }
            guard try !editorInventory(allowManagedOverflowFallback: false).isPlainMarkdown else {
                throw Failure.editorSetupRequired
            }
            try directory(base, authorize: authorize)
        } else {
            try check()
        }
        _ = try root.open(path: base, directory: true)
        return try saveNote(base + "/" + relative, text: text, expectedHash: expectedHash, authorize: authorize)
    }
}

extension NativeMemoryVault {
    /// The original stays selected throughout preparation. The destination is an
    /// exclusive, newly created vault that no app state references yet.
    func buildHostedTransfer(_ capture: NativeVaultSyncCapturedArchive, in parentURL: URL,
                             publication: ImportPublication) throws -> (paths: NativeHostedVaultMoveFiles.Paths, fingerprint: String) {
        try check()
        try capture.verify()
        let scope = parentURL.startAccessingSecurityScopedResource()
        defer { if scope { parentURL.stopAccessingSecurityScopedResource() } }
        let paths = try NativeHostedVaultMoveFiles.makeTransfer(in: parentURL, excluding: root.url)
        let backup = try AgentWorkspaceRoot(url: paths.backup)
        try publication.active {}
        let fingerprint = try NativeHostedVaultMoveFiles.fingerprint(root, cloningTo: backup)
        guard try NativeHostedVaultMoveFiles.fingerprint(backup) == fingerprint else { throw Failure.conflict }
        try lease.active {}
        try publication.active {}
        return (paths, fingerprint)
    }

    func matchesHostedMoveBackup(_ fingerprint: String, at backupURL: URL) throws {
        try lease.active { try root.validate() }
        let backup = try AgentWorkspaceRoot(url: backupURL)
        guard try NativeHostedVaultMoveFiles.fingerprint(root) == fingerprint,
              try NativeHostedVaultMoveFiles.fingerprint(backup) == fingerprint else { throw Failure.conflict }
        try lease.active {}
    }

    func populateHostedMove(_ capture: NativeVaultSyncCapturedArchive, publication: ImportPublication) throws {
        try lease.active { try root.validate() }
        guard root.identity.owner == geteuid(), root.identity.mode & 0o077 == 0,
              try root.entries(path: ".", includeRecovery: true).isEmpty else { throw Failure.conflict }
        func folders(_ path: String) throws {
            var pieces: [Substring] = []
            for part in path.split(separator: "/") {
                pieces.append(part)
                try directory(pieces.joined(separator: "/"))
            }
        }
        func makeFile(_ path: String, bytes: Data, milliseconds: Int? = nil) throws {
            let location = try parent(path)
            try root.verify(path: location.path, directory: true, chain: location.chain)
            let fd = try AgentWorkspaceDescriptor(openat(root.descriptor.value, path,
                O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH | O_CLOEXEC, 0o600))
            try bytes.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let count = Darwin.write(fd.value, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { throw Failure.unavailable }
                    offset += count
                }
            }
            if let milliseconds {
                let time = timespec(tv_sec: milliseconds / 1000, tv_nsec: (milliseconds % 1000) * 1_000_000)
                guard [time, time].withUnsafeBufferPointer({ futimens(fd.value, $0.baseAddress) }) == 0 else {
                    throw Failure.unavailable
                }
            }
            guard fsync(fd.value) == 0, fsync(location.fd.value) == 0 else { throw Failure.uncertain }
        }
        try capture.forEachPage { page in
            try publication.active {}
            for path in page.directories {
                _ = try components(path, folder: true)
                try folders(path)
            }
            for item in page.documents {
                try Task.checkCancellation()
                _ = try components(item.path, folder: false)
                try folders(item.path.split(separator: "/").dropLast().joined(separator: "/"))
                try makeFile(item.path, bytes: Data(item.content.utf8), milliseconds: item.updatedAt)
                guard try content(item.path).0.hash == item.hash else { throw Failure.conflict }
            }
            for item in page.workspaceConfigs {
                try NativeMemoryVaultPortability.validateConfig(item.config)
                guard Self.validWorkspaceKey(item.workspaceKey[...]) else { throw Failure.invalidPath }
                try folders("workspaces/" + item.workspaceKey)
                try folders(Self.workspaceConfigurations)
                try makeFile(workspaceConfigurationPath(item.workspaceKey), bytes: JSONEncoder().encode(item.config))
            }
            for group in page.history ?? [] {
                _ = try components(group.path, folder: false)
                let base = Self.history + "/" + hash(Data(group.path.utf8))
                for version in group.revisions {
                    guard version.path == group.path else { throw Failure.invalidPath }
                    let id = "save-" + UUID().uuidString.lowercased()
                    let folder = base + "/" + id
                    try folders(folder)
                    let itemPath = folder + "/note"
                    try makeFile(itemPath, bytes: Data(version.content.utf8))
                    let (document, item) = try content(itemPath)
                    guard document.hash == version.hash else { throw Failure.conflict }
                    let dir = try root.open(path: folder, directory: true).0
                    let receipt = HistoryReceipt(version: 2, id: id, path: group.path,
                        created: Date(timeIntervalSince1970: Double(version.createdAt) / 1000),
                        directoryIdentity: try descriptorIO.metadata(of: dir.value).identity.fileIdentity.bytes,
                        noteIdentity: item.identity.fileIdentity.bytes, hash: document.hash, revision: document.revision)
                    try makeFile(folder + "/destination", bytes: JSONEncoder().encode(receipt))
                }
            }
        }
        try root.validate()
        guard Darwin.fsync(root.descriptor.value) == 0 else { throw Failure.uncertain }
        try publication.active {}
    }
}
