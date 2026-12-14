import Darwin
import Foundation

/// A vault journal is untrusted until matched to the private, local preparation witness.
final class NativeMemoryVaultImportTransaction {
    enum Phase: Sendable, Equatable {
        case prepared, homePublished, stagePublished, staged(Int), journalWrite, journalPublished
        case published(Int), rollback(Int), committed, cleanupComplete
        case beforeRollbackMove(String), rollbackMoved(String), beforeCleanupMove(String), stageRemoved
        case beforeRetentionDetach, retentionDetached, retentionRecorded
    }
    enum SimulatedCrash: Error { case stopped }
    typealias Hook = @Sendable (Phase) throws -> Void
    private struct Item: Codable {
        let path: String
        let slot: String
        let directory: Bool
        let identity: Data
        let hash: String?
    }
    private struct Manifest: Codable {
        let version: Int
        let root: Data
        let token: String
        let stageIdentity: Data
        let homeIdentity: Data?
        var items: [Item]
    }
    private struct Witness: Codable {
        let manifest: Data
        let digest: String
        let journalIdentity: Data?
        let committed: Bool
        let cleanupComplete: Bool
        let retentionReady: Bool
    }
    static var defaultWitnessDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Fusion/NativeVaultImportWitnesses", isDirectory: true)
    }
    private let root: AgentWorkspaceRoot
    private let io = ProjectContentPOSIXFileSystem()
    private let witnessRoot: AgentWorkspaceDescriptor
    private let witnessURL: URL
    private let key: String
    private var manifest: Manifest
    private var journalIdentity: Data?
    private var committed = false
    private var commitUncertain = false
    private var cleanupComplete = false
    private var retentionReady = false
    private let preparation: AgentWorkspaceDescriptor?
    private let preparationURL: URL?
    private var journalBytes = Data()
    private let hook: Hook?
    private let flags = UInt32(RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH | RENAME_EXCL)
    private static let home = ".fusion-native-vault"
    private var stage: String { Self.home + "/import-stage-" + manifest.token }
    private var retained: String { "retained-" + manifest.token }
    private var journal: String { Self.home + "/import-journal-" + manifest.token + ".json" }

    private static func witnessDirectory(_ url: URL, create: Bool = true) throws -> AgentWorkspaceDescriptor {
        if create {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let fd = try AgentWorkspaceRoot.openAbsoluteDirectory(url.path)
        var s = stat()
        guard fstat(fd.value, &s) == 0, s.st_uid == getuid(), s.st_mode & 0o077 == 0 else {
            throw NativeMemoryVault.Failure.unavailable
        }
        return fd
    }
    private static func identity(_ fd: AgentWorkspaceDescriptor) throws -> Data {
        try withExtendedLifetime(fd) {
            try ProjectContentPOSIXFileSystem().metadata(of: fd.value).identity.fileIdentity.bytes
        }
    }
    private static func parent(_ root: AgentWorkspaceRoot, _ path: String) throws -> (AgentWorkspaceDescriptor, String) {
        let parts = path.split(separator: "/")
        let base = parts.dropLast().joined(separator: "/")
        return (try root.open(path: base.isEmpty ? "." : base, directory: true).0, String(parts.last!))
    }
    private func metadata(_ path: String) throws -> ProjectContentMetadata? {
        let parts = path.split(separator: "/")
        let base = parts.dropLast().joined(separator: "/")
        let raw = openat(root.descriptor.value, base.isEmpty ? "." : base,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH)
        if raw < 0, errno == ENOENT { return nil }
        let fd = try AgentWorkspaceDescriptor(raw)
        return try io.metadataIfPresent(at: Data(parts.last!.utf8), in: fd.value)
    }
    private func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
    private func remove(_ path: String, identity: Data, directory: Bool) throws -> Bool {
        let (fd, leaf) = try Self.parent(root, path)
        guard try io.metadataIfPresent(at: Data(leaf.utf8), in: fd.value)?.identity.fileIdentity.bytes == identity else { return false }
        guard unlinkat(fd.value, leaf, directory ? AT_REMOVEDIR : 0) == 0 else { return false }
        guard fsync(fd.value) == 0 else { throw NativeMemoryVault.Failure.uncertain }
        return true
    }
    private func syncParent(_ path: String) throws {
        let (fd, _) = try Self.parent(root, path)
        guard fsync(fd.value) == 0 else { throw NativeMemoryVault.Failure.uncertain }
    }
    private static func write(_ bytes: Data, to fd: Int32) throws {
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw NativeMemoryVault.Failure.unavailable }
                offset += count
            }
        }
        guard fsync(fd) == 0 else { throw NativeMemoryVault.Failure.uncertain }
    }
    private func persistWitness(committing: Bool = false, authorization: NativeMemoryVault.ImportPublication? = nil) throws {
        let bytes = try encode(manifest)
        let witness = Witness(manifest: bytes, digest: root.mutationHash(bytes),
                              journalIdentity: journalIdentity, committed: committing || committed, cleanupComplete: cleanupComplete, retentionReady: retentionReady)
        let temp = key + "." + UUID().uuidString
        let fd = try AgentWorkspaceDescriptor(openat(witnessRoot.value, temp, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600))
        defer { _ = unlinkat(witnessRoot.value, temp, 0) }
        try Self.write(encode(witness), to: fd.value)
        let publish = {
            if committing { self.commitUncertain = true }
            guard renameat(self.witnessRoot.value, temp, self.witnessRoot.value, self.key) == 0,
                  fsync(self.witnessRoot.value) == 0 else { throw NativeMemoryVault.Failure.uncertain }
            if committing {
                self.committed = true
                self.commitUncertain = false
            }
        }
        if let authorization { try authorization.active(publish) }
        else { try publish() }
    }

    init(root: AgentWorkspaceRoot, witnessDirectory: URL, hook: Hook?) throws {
        self.root = root; self.hook = hook
        witnessRoot = try Self.witnessDirectory(witnessDirectory)
        witnessURL = witnessDirectory
        try Self.requireSameRetentionVolume(root: root.identity.device, retention: witnessRoot.metadata().device)
        let rootIdentity = try Self.identity(root.descriptor)
        key = root.mutationHash(rootIdentity) + ".json"
        guard try io.metadataIfPresent(at: Data(key.utf8), in: witnessRoot.value) == nil else {
            throw NativeMemoryVault.Failure.uncertain
        }
        // Foundation supplies private construction space on the destination volume.
        // Inodes are witnessed there before any rename can change the selected vault.
        let replacement = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
            appropriateFor: root.url, create: true)
        // Foundation preserves /var's alias even after resolvingSymlinksInPath on macOS.
        guard let physical = Darwin.realpath(replacement.path, nil) else { throw NativeMemoryVault.Failure.unavailable }
        let temporary = URL(fileURLWithPath: String(cString: physical)); free(physical)
        guard temporary.path != root.url.path, !temporary.path.hasPrefix(root.url.path + "/") else {
            throw NativeMemoryVault.Failure.unavailable
        }
        let construction = try AgentWorkspaceDescriptor(Darwin.open(temporary.path,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY))
        let security = try construction.metadata()
        guard security.device == root.identity.device, security.owner == getuid(), security.mode & 0o077 == 0 else {
            throw NativeMemoryVault.Failure.unavailable
        }
        preparation = construction
        preparationURL = temporary
        var homeIdentity: Data?
        if try io.metadataIfPresent(at: Data(Self.home.utf8), in: root.descriptor.value) == nil {
            guard mkdirat(construction.value, "home", 0o700) == 0 else { throw NativeMemoryVault.Failure.conflict }
            homeIdentity = try Self.identity(AgentWorkspaceDescriptor(openat(construction.value, "home", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)))
        } else {
            // Never traverse a hidden-home symlink, even during preparation.
            _ = try root.open(path: Self.home, directory: true)
        }
        let token = UUID().uuidString.lowercased()
        guard mkdirat(construction.value, "stage", 0o700) == 0 else { throw NativeMemoryVault.Failure.conflict }
        manifest = .init(version: 1, root: rootIdentity, token: token,
            stageIdentity: try Self.identity(AgentWorkspaceDescriptor(openat(construction.value, "stage", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))),
            homeIdentity: homeIdentity, items: [])
        guard fsync(construction.value) == 0 else { throw NativeMemoryVault.Failure.uncertain }
        try persistWitness()
        try hook?(.prepared)
        if homeIdentity != nil {
            guard renameatx_np(construction.value, "home", root.descriptor.value, Self.home, flags) == 0 else {
                throw NativeMemoryVault.Failure.conflict
            }
            try syncParent(Self.home)
            try hook?(.homePublished)
        }
        guard renameatx_np(construction.value, "stage", root.descriptor.value, stage, flags) == 0 else {
            throw NativeMemoryVault.Failure.conflict
        }
        try syncParent(stage)
        try hook?(.stagePublished)
    }

    deinit {
        // Crash leftovers live only in the OS replacement directory, never in the vault.
        // Remove only known empty construction directories here; never recurse into unknown files.
        if let preparation {
            _ = unlinkat(preparation.value, "home", AT_REMOVEDIR)
            _ = unlinkat(preparation.value, "stage", AT_REMOVEDIR)
            if let preparationURL { _ = Darwin.rmdir(preparationURL.path) }
        }
    }

    /// Flat staging lets every directory identity be recorded before the directory becomes visible.
    func addDirectory(_ path: String) throws -> Data {
        guard let preparation else { throw NativeMemoryVault.Failure.unavailable }
        let slot = String(manifest.items.count), temporary = "object-" + String(manifest.items.count)
        guard mkdirat(preparation.value, temporary, 0o700) == 0 else { throw NativeMemoryVault.Failure.conflict }
        let identity = try Self.identity(AgentWorkspaceDescriptor(openat(preparation.value, temporary, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)))
        manifest.items.append(.init(path: path, slot: slot, directory: true, identity: identity, hash: nil))
        guard fsync(preparation.value) == 0 else { throw NativeMemoryVault.Failure.uncertain }
        try persistWitness()
        guard renameatx_np(preparation.value, temporary, root.descriptor.value, stage + "/" + slot, flags) == 0 else {
            throw NativeMemoryVault.Failure.conflict
        }
        try syncParent(stage + "/" + slot)
        try hook?(.staged(manifest.items.count))
        return identity
    }
    func addFile(_ path: String, bytes: Data, container: String? = nil) throws -> String {
        guard let preparation else { throw NativeMemoryVault.Failure.unavailable }
        let slot: String
        if let container, let directory = manifest.items.first(where: { $0.path == container && $0.directory }) {
            slot = directory.slot + "/" + String(path.split(separator: "/").last!)
        } else { slot = String(manifest.items.count) }
        let location = stage + "/" + slot, temporary = "object-" + String(manifest.items.count)
        let fd = try AgentWorkspaceDescriptor(openat(preparation.value, temporary,
            O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600))
        try Self.write(bytes, to: fd.value)
        manifest.items.append(.init(path: path, slot: slot, directory: false,
            identity: try Self.identity(fd), hash: root.mutationHash(bytes)))
        guard fsync(preparation.value) == 0 else { throw NativeMemoryVault.Failure.uncertain }
        try persistWitness()
        guard renameatx_np(preparation.value, temporary, root.descriptor.value, location, flags) == 0 else {
            throw NativeMemoryVault.Failure.conflict
        }
        try syncParent(location)
        try hook?(.staged(manifest.items.count))
        return location
    }
    func prepareJournal() throws {
        guard let preparation else { throw NativeMemoryVault.Failure.unavailable }
        journalBytes = try encode(manifest)
        let fd = try AgentWorkspaceDescriptor(openat(preparation.value, "journal",
            O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600))
        journalIdentity = try Self.identity(fd)
        try persistWitness()
        let middle = journalBytes.count / 2
        try Self.write(journalBytes.prefix(middle), to: fd.value)
        try hook?(.journalWrite)
        try Self.write(journalBytes.dropFirst(middle), to: fd.value)
        guard fsync(preparation.value) == 0,
              renameatx_np(preparation.value, "journal", root.descriptor.value, journal, flags) == 0 else {
            throw NativeMemoryVault.Failure.uncertain
        }
        try syncParent(journal)
        try hook?(.journalPublished)
    }
    private func matches(_ item: Item, at path: String) throws -> Bool {
        guard let metadata = try metadata(path), metadata.identity.fileIdentity.bytes == item.identity,
              metadata.identity.isDirectory == item.directory else { return false }
        if item.directory { return true }
        guard metadata.linkCount == 1, metadata.flags == 0 else { return false }
        let (fd, _) = try root.open(path: path, directory: false)
        _ = try root.requirePlainMetadata(fd)
        let bytes = try root.read(path: path, maximumBytes: 2_000_000).bytes
        let after = try self.metadata(path)
        return root.mutationHash(bytes) == item.hash && after == metadata
    }
    func publish(beforePublish: (@Sendable (Int) throws -> Void)?,
                 authorization: NativeMemoryVault.ImportPublication?) throws {
        for (index, item) in manifest.items.enumerated() {
            try beforePublish?(index)
            try root.validate()
            let location = stage + "/" + item.slot
            if item.slot.contains("/") {
                guard try matches(item, at: item.path) else { throw NativeMemoryVault.Failure.conflict }
                continue
            }
            guard try matches(item, at: location) else { throw NativeMemoryVault.Failure.conflict }
            if item.directory {
                let children = manifest.items.filter { $0.slot.hasPrefix(item.slot + "/") }
                guard Set(try root.entries(path: location).map(\.name)) == Set(children.map { String($0.slot.split(separator: "/").last!) }) else {
                    throw NativeMemoryVault.Failure.conflict
                }
                for child in children {
                    guard try matches(child, at: stage + "/" + child.slot) else { throw NativeMemoryVault.Failure.conflict }
                }
            }
            let (destination, _) = try Self.parent(root, item.path)
            let rename = { renameatx_np(self.root.descriptor.value, location, self.root.descriptor.value, item.path, self.flags) }
            let result = try authorization?.active(rename) ?? rename()
            guard result == 0 else {
                throw NativeMemoryVault.Failure.conflict
            }
            guard try matches(item, at: item.path), fsync(destination.value) == 0 else {
                throw NativeMemoryVault.Failure.uncertain
            }
            try syncParent(location)
            try hook?(.published(index + 1))
        }
        try persistWitness(committing: true, authorization: authorization)
        try hook?(.committed)
    }

    private init(root: AgentWorkspaceRoot, witnessRoot: AgentWorkspaceDescriptor, witnessURL: URL, key: String,
                 witness: Witness, manifest: Manifest, hook: Hook?) {
        self.root = root; self.witnessRoot = witnessRoot; self.witnessURL = witnessURL; self.key = key
        self.manifest = manifest; self.journalIdentity = witness.journalIdentity
        self.preparation = nil; self.preparationURL = nil; self.cleanupComplete = witness.cleanupComplete
        self.retentionReady = witness.retentionReady
        self.committed = witness.committed; self.journalBytes = witness.manifest; self.hook = hook
    }

    /// Preparation can leave a private witness before its first vault entry appears.
    static func hasPendingRecovery(root: AgentWorkspaceRoot, witnessDirectory: URL) throws -> Bool {
        let local: AgentWorkspaceDescriptor
        do { local = try Self.witnessDirectory(witnessDirectory, create: false) }
        catch AgentWorkspaceFailure.unavailable, NativeMemoryVault.Failure.unavailable { return false }
        let key = root.mutationHash(try identity(root.descriptor)) + ".json"
        return try ProjectContentPOSIXFileSystem().metadataIfPresent(at: Data(key.utf8), in: local.value) != nil
    }

    static func recover(root: AgentWorkspaceRoot, witnessDirectory: URL, hook: Hook? = nil) throws -> [String] {
        let local = try Self.witnessDirectory(witnessDirectory)
        let key = root.mutationHash(try identity(root.descriptor)) + ".json"
        let io = ProjectContentPOSIXFileSystem()
        guard let localMetadata = try io.metadataIfPresent(at: Data(key.utf8), in: local.value) else {
            let journals = (try? root.entries(path: home))?.filter { $0.name.hasPrefix("import-journal-") || $0.name.hasPrefix("import-stage-") } ?? []
            return journals.map { "\($0.path): kept because this installation has no trusted import witness." }
        }
        guard localMetadata.identity.fileType == S_IFREG, localMetadata.linkCount == 1,
              localMetadata.byteCount <= 8_000_000 else { throw NativeMemoryVault.Failure.uncertain }
        let fd = try AgentWorkspaceDescriptor(openat(local.value, key, O_RDONLY | O_NOFOLLOW | O_CLOEXEC))
        guard try io.metadata(of: fd.value) == localMetadata else { throw NativeMemoryVault.Failure.conflict }
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = Darwin.read(fd.value, &buffer, buffer.count)
            if n < 0, errno == EINTR { continue }
            guard n >= 0, bytes.count + n <= 8_000_000 else { throw NativeMemoryVault.Failure.uncertain }
            if n == 0 { break }; bytes.append(contentsOf: buffer.prefix(n))
        }
        let witness = try JSONDecoder().decode(Witness.self, from: bytes)
        guard witness.digest == root.mutationHash(witness.manifest) else { throw NativeMemoryVault.Failure.uncertain }
        let manifest = try JSONDecoder().decode(Manifest.self, from: witness.manifest)
        guard manifest.version == 1, manifest.root == (try identity(root.descriptor)),
              UUID(uuidString: manifest.token) != nil, manifest.items.count <= 12_000,
              Set(manifest.items.map(\.path)).count == manifest.items.count,
              Set(manifest.items.map(\.slot)).count == manifest.items.count,
              manifest.items.allSatisfy({ item in
                  NativeWorkspaceToolLimits.validPath(item.slot, allowRoot: false) &&
                  NativeWorkspaceToolLimits.validPath(item.path, allowRoot: false) &&
                  (item.path.hasPrefix("shared/") || item.path == "shared" ||
                   item.path.hasPrefix("handoffs/") || item.path == "handoffs" ||
                   item.path.hasPrefix("workspaces/") || item.path == "workspaces" ||
                   item.path.hasPrefix(home + "/history/") || item.path == home + "/history" ||
                   item.path.hasPrefix(home + "/workspaces/") || item.path == home + "/workspaces")
              }) else { throw NativeMemoryVault.Failure.uncertain }
        let transaction = Self(root: root, witnessRoot: local, witnessURL: witnessDirectory, key: key, witness: witness, manifest: manifest, hook: hook)
        let notices = try transaction.finish()
        return notices.isEmpty && !witness.committed ? ["Recovered an interrupted import. All unchanged imported files were rolled back."] : notices
    }
    static func requireSameRetentionVolume(root: dev_t, retention: dev_t) throws {
        guard root == retention else {
            throw NativeMemoryVaultPortability.Failure.invalid("Crash-safe import requires the vault and private recovery storage on the same local APFS volume. No vault files were changed.")
        }
    }

    var hasPendingRecovery: Bool {
        do { return try io.metadataIfPresent(at: Data(key.utf8), in: witnessRoot.value) != nil }
        catch { return true }
    }

    private func localMetadata(_ name: String) throws -> ProjectContentMetadata? {
        try io.metadataIfPresent(at: Data(name.utf8), in: witnessRoot.value)
    }

    private func recordRetention() throws {
        let name = retained + ".manifest.json", bytes = try encode(manifest)
        if let existing = try localMetadata(name) {
            let fd = try AgentWorkspaceDescriptor(openat(witnessRoot.value, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC))
            guard existing.identity.fileType == S_IFREG, existing.linkCount == 1,
                  existing == (try io.metadata(of: fd.value)), existing.byteCount == bytes.count else {
                throw NativeMemoryVault.Failure.uncertain
            }
            var offset = 0
            while offset < bytes.count {
                let count = min(ProjectFileContentWorker.chunkBytes, bytes.count - offset)
                let chunk = try io.read(fd.value, offset: offset, count: count)
                guard chunk == bytes.subdata(in: offset..<(offset + count)) else { throw NativeMemoryVault.Failure.uncertain }
                offset += count
            }
            guard try io.metadata(of: fd.value) == existing,
                  try localMetadata(name) == existing else { throw NativeMemoryVault.Failure.uncertain }
            return
        }
        let temporary = name + "." + UUID().uuidString
        let fd = try AgentWorkspaceDescriptor(openat(witnessRoot.value, temporary, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600))
        try Self.write(bytes, to: fd.value)
        guard renameatx_np(witnessRoot.value, temporary, witnessRoot.value, name, flags) == 0,
              fsync(witnessRoot.value) == 0 else { throw NativeMemoryVault.Failure.uncertain }
    }

    /// Replay preserves mismatches and retains rollback inodes instead of deleting payload bytes.
    func finish() throws -> [String] {
        try root.validate()
        guard !commitUncertain else { throw NativeMemoryVault.Failure.uncertain }
        var notices: [String] = []
        var pending = false
        let stageMetadata = try metadata(stage)
        var retainedMetadata = try localMetadata(retained)
        if let retainedMetadata {
            guard retentionReady, retainedMetadata.identity.fileIdentity.bytes == manifest.stageIdentity,
                  stageMetadata == nil else {
                return ["Import recovery is pending because its private retention destination changed or is occupied."]
            }
        }
        if stageMetadata == nil, retainedMetadata == nil, !cleanupComplete, !manifest.items.isEmpty {
            return ["\(stage): kept because staging disappeared before recovery finished."]
        }
        if let stageMetadata, stageMetadata.identity.fileIdentity.bytes != manifest.stageIdentity {
            return ["\(stage): kept because the staging directory changed; import recovery needs review."]
        }
        var journalChanged = false
        let journalMetadata = try metadata(journal)
        if let expected = journalIdentity, journalMetadata != nil {
            if let actual = try metadata(journal), actual.identity.fileIdentity.bytes == expected,
               actual.linkCount == 1, let actualBytes = try? root.read(path: journal, maximumBytes: 8_000_000).bytes,
               actualBytes == journalBytes || (!journalBytes.isEmpty && journalBytes.starts(with: actualBytes)) {
                // The private witness authorizes precisely this complete or interrupted write.
            } else {
                journalChanged = true
                notices.append("\(journal): kept because the import journal was changed. Recovery used the trusted local witness.")
            }
        }
        if !committed, stageMetadata != nil {
            for (index, item) in manifest.items.enumerated().reversed() {
                try hook?(.rollback(index))
                let original = stage + "/" + item.slot
                let location = stage + "/recovered-" + item.slot.replacingOccurrences(of: "/", with: "-")
                if let staged = try metadata(original) {
                    if staged.identity.fileIdentity.bytes == item.identity {
                        if (try? matches(item, at: original)) != true {
                            notices.append("\(original): changed staged bytes are preserved in private import recovery.")
                        }
                        continue
                    }
                    notices.append("\(original): an unrecognized staging entry is preserved in private import recovery.")
                }
                if (try? metadata(location)) != nil {
                    if (try? matches(item, at: location)) != true ||
                       (item.directory && (try? root.entries(path: location, includeRecovery: true).isEmpty) != true) {
                        if (try? metadata(location)?.identity.fileIdentity.bytes) == item.identity,
                           renameatx_np(root.descriptor.value, location, root.descriptor.value, item.path, flags) == 0 {
                            try syncParent(item.path); try syncParent(location)
                            notices.append("\(item.path): kept because a previous rollback captured changed content.")
                        } else {
                            pending = true
                            notices.append("\(item.path): changed captured content is preserved at \(location); recovery could not safely restore its identity or destination.")
                        }
                    }
                    continue
                }
                do {
                    guard let _ = try metadata(item.path) else { continue }
                    guard try matches(item, at: item.path) else {
                        notices.append("\(item.path): kept because its identity, content or permissions changed."); continue
                    }
                    if item.directory, try !root.entries(path: item.path, includeRecovery: true).isEmpty {
                        notices.append("\(item.path): kept because it contains files outside this import.")
                        continue
                    }
                    try hook?(.beforeRollbackMove(item.path))
                    guard renameatx_np(root.descriptor.value, item.path, root.descriptor.value, location, flags) == 0 else {
                        throw NativeMemoryVault.Failure.uncertain
                    }
                    try syncParent(item.path); try syncParent(location)
                    try hook?(.rollbackMoved(item.path))
                    if (try? matches(item, at: location)) != true ||
                       (item.directory && (try? root.entries(path: location, includeRecovery: true).isEmpty) != true) {
                        if (try? metadata(location)?.identity.fileIdentity.bytes) == item.identity,
                           renameatx_np(root.descriptor.value, location, root.descriptor.value, item.path, flags) == 0 {
                            try syncParent(item.path); try syncParent(location)
                            notices.append("\(item.path): kept because it changed while rollback moved it.")
                        } else {
                            pending = true
                            notices.append("\(item.path): its identity changed during rollback; captured bytes are preserved at \(location), and the original path was not overwritten.")
                        }
                    }
                } catch SimulatedCrash.stopped {
                    throw SimulatedCrash.stopped
                } catch {
                    pending = true
                    notices.append("\(item.path): kept because rollback could not verify or move it; recovery will retry.")
                }
            }
        }
        if pending { return notices }
        if stageMetadata != nil {
            if try root.entries(path: stage, includeRecovery: true).isEmpty {
                cleanupComplete = true
                try persistWitness()
                try hook?(.cleanupComplete)
                guard try remove(stage, identity: manifest.stageIdentity, directory: true) else {
                    return notices + ["\(stage): kept because staging changed during cleanup."]
                }
                try syncParent(stage)
                try hook?(.stageRemoved)
            } else {
                // No imported payload is unlinked: existing open descriptors can still receive a late save.
                retentionReady = true
                try persistWitness()
                try hook?(.beforeRetentionDetach)
                guard renameatx_np(root.descriptor.value, stage, witnessRoot.value, retained, flags) == 0 else {
                    return notices + ["\(stage): kept because private recovery storage is occupied or unavailable."]
                }
                try syncParent(stage)
                guard fsync(witnessRoot.value) == 0 else { throw NativeMemoryVault.Failure.uncertain }
                try hook?(.retentionDetached)
                retainedMetadata = try localMetadata(retained)
                guard retainedMetadata?.identity.fileIdentity.bytes == manifest.stageIdentity else {
                    return notices + ["Private import recovery captured a changed staging directory; all bytes were retained for review."]
                }
            }
        }
        if retainedMetadata != nil {
            try recordRetention()
            try hook?(.retentionRecorded)
            cleanupComplete = true
            try persistWitness()
            notices.append("Import recovery bytes are retained at \(witnessURL.appendingPathComponent(retained).path). They are not deleted automatically.")
        }
        if !journalChanged, let journalIdentity, try metadata(journal) != nil {
            guard try metadata(journal)?.identity.fileIdentity.bytes == journalIdentity,
                  renameatx_np(root.descriptor.value, journal, witnessRoot.value, retained + ".journal.json", flags) == 0 else {
                return notices + ["\(journal): kept because its identity or private recovery destination changed."]
            }
            try syncParent(journal)
            guard fsync(witnessRoot.value) == 0 else { throw NativeMemoryVault.Failure.uncertain }
        }
        if let homeIdentity = manifest.homeIdentity,
           try metadata(Self.home)?.identity.fileIdentity.bytes == homeIdentity {
            if try remove(Self.home, identity: homeIdentity, directory: true) { try syncParent(Self.home) }
        }
        guard unlinkat(witnessRoot.value, key, 0) == 0, fsync(witnessRoot.value) == 0 else {
            throw NativeMemoryVault.Failure.uncertain
        }
        return notices
    }
}
