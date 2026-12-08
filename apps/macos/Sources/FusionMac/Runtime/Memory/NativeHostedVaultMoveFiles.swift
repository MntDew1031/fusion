import CryptoKit
import Darwin
import Foundation

/// Hosted imports are populated in a new directory. No file at the selected
/// source vault is overwritten or removed by a transfer or its Undo.
struct NativeHostedVaultMoveFiles {
    private static let scopeNames = Set(NativeMemoryVault.scopes + [".fusion-native-vault"])
    private static let maximumEntries = 180_000
    private static let maximumBytes = 1_000_000_000

    struct Paths: Sendable {
        let staging: URL
        let published: URL
        let identity: Data
        var backup: URL { staging.appendingPathComponent("Previous Vault", isDirectory: true) }
        var hosted: URL { staging.appendingPathComponent("Hosted Vault", isDirectory: true) }
        var finalBackup: URL { published.appendingPathComponent("Previous Vault", isDirectory: true) }
        var finalHosted: URL { published.appendingPathComponent("Hosted Vault", isDirectory: true) }
    }

    private static func folder(_ name: String, in parent: AgentWorkspaceRoot) throws -> URL {
        try parent.validate()
        guard parent.identity.owner == geteuid(), try ProjectContentPOSIXFileSystem().isLocalAPFS(parent.descriptor.value),
              !name.contains("/"), name != ".", name != "..", name.utf8.count <= 100,
              mkdirat(parent.descriptor.value, name, 0o700) == 0,
              fsync(parent.descriptor.value) == 0 else { throw NativeMemoryVault.Failure.unavailable }
        try parent.validate()
        return parent.url.appendingPathComponent(name, isDirectory: true)
    }

    /// Clone only verified regular files, including the local vault's internal
    /// settings, histories and recovery artifacts. Digest bytes one file at a time.
    static func fingerprint(_ source: AgentWorkspaceRoot, cloningTo destination: AgentWorkspaceRoot? = nil) throws -> String {
        var digest = SHA256()
        var entries = 0
        var bytes = 0
        let io = ProjectContentPOSIXFileSystem()

        func add(_ text: String) {
            digest.update(data: Data(text.utf8))
            digest.update(data: Data([0]))
        }

        func walk(_ path: String) throws {
            let (input, chain) = try source.open(path: path, directory: true)
            let before = try input.metadata()
            let output = try destination?.open(path: path, directory: true).0
            let children = try source.entries(path: path, includeRecovery: true, scanLimit: 40_000)
            for entry in children where path != "." || scopeNames.contains(entry.name) {
                try Task.checkCancellation()
                entries += 1
                guard entries <= maximumEntries else { throw NativeMemoryVault.Failure.capacity }
                add(entry.kind); add(entry.path)
                switch entry.kind {
                case "directory":
                    if let output {
                        guard mkdirat(output.value, entry.name, 0o700) == 0 else { throw NativeMemoryVault.Failure.conflict }
                    }
                    try walk(entry.path)
                case "file":
                    let (file, fileChain) = try source.open(path: entry.path, directory: false)
                    let metadata = try io.metadata(of: file.value)
                    guard metadata.linkCount == 1, metadata.byteCount >= 0,
                          metadata.byteCount <= maximumBytes - bytes else { throw NativeMemoryVault.Failure.capacity }
                    bytes += Int(metadata.byteCount)
                    add(String(metadata.byteCount))
                    add(String(metadata.mode))
                    var offset = 0
                    while offset < metadata.byteCount {
                        let chunk = try io.read(file.value, offset: offset, count: min(65_536, Int(metadata.byteCount) - offset))
                        guard !chunk.isEmpty else { throw NativeMemoryVault.Failure.conflict }
                        digest.update(data: chunk)
                        offset += chunk.count
                    }
                    if let output {
                        let flags = UInt32(CLONE_NOFOLLOW_ANY | CLONE_RESOLVE_BENEATH)
                        guard fclonefileat(file.value, output.value, entry.name, flags) == 0 else {
                            throw NativeMemoryVault.Failure.unavailable
                        }
                        let clone = try AgentWorkspaceDescriptor(openat(output.value, entry.name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC))
                        guard fsync(clone.value) == 0 else { throw NativeMemoryVault.Failure.uncertain }
                    }
                    guard try io.metadata(of: file.value) == metadata else { throw NativeMemoryVault.Failure.conflict }
                    try source.verify(path: entry.path, directory: false, chain: fileChain)
                default:
                    // A partial backup is never sufficient authority for switching vaults.
                    throw NativeMemoryVault.Failure.invalidPath
                }
            }
            if let output {
                try destination?.validate()
                guard fsync(output.value) == 0 else { throw NativeMemoryVault.Failure.uncertain }
            }
            guard try input.metadata() == before else { throw NativeMemoryVault.Failure.conflict }
            try source.verify(path: path, directory: true, chain: chain)
        }

        try walk(".")
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func makeTransfer(in parentURL: URL, excluding sourceURL: URL) throws -> Paths {
        let parent = try AgentWorkspaceRoot(url: parentURL)
        let source = try AgentWorkspaceRoot(url: sourceURL)
        let sourcePath = source.url.path.precomposedStringWithCanonicalMapping.lowercased()
        let outputPath = parent.url.path.precomposedStringWithCanonicalMapping.lowercased()
        guard !parent.identity.sameIdentity(as: source.identity),
              outputPath != sourcePath, !outputPath.hasPrefix(sourcePath + "/"),
              parent.identity.device == source.identity.device else { throw NativeMemoryVault.Failure.invalidPath }
        let token = UUID().uuidString.lowercased()
        let move = try folder(".fusion-vault-transfer-" + token, in: parent)
        let container = try AgentWorkspaceRoot(url: move)
        _ = try folder("Previous Vault", in: container)
        _ = try folder("Hosted Vault", in: container)
        return Paths(staging: move, published: parent.url.appendingPathComponent("Fusion Vault Transfer " + token, isDirectory: true),
            identity: try ProjectContentPOSIXFileSystem().metadata(of: container.descriptor.value).identity.fileIdentity.bytes)
    }

    static func trashBackup(_ backup: URL, original: URL, selected: URL, fingerprint expected: String,
                            lease: NativeMemoryVault.Lease, recycle: @Sendable (URL) throws -> Void) throws {
        let containerURL = backup.deletingLastPathComponent()
        let prefix = "Fusion Vault Transfer "
        let name = containerURL.lastPathComponent
        guard name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
              backup.lastPathComponent == "Previous Vault", selected.lastPathComponent == "Hosted Vault",
              selected.deletingLastPathComponent().path == containerURL.path,
              original.path != containerURL.path, !original.path.hasPrefix(containerURL.path + "/") else {
            throw NativeMemoryVault.Failure.invalidPath
        }

        let container = try AgentWorkspaceRoot(url: containerURL)
        let source = try AgentWorkspaceRoot(url: original)
        let current = try AgentWorkspaceRoot(url: selected)
        let retained = try AgentWorkspaceRoot(url: backup)
        let io = ProjectContentPOSIXFileSystem()
        let leaf = Data("Previous Vault".utf8)
        let identity = try io.metadata(of: retained.descriptor.value).identity.fileIdentity
        guard container.identity.owner == geteuid(), container.identity.mode & 0o777 == 0o700,
              retained.identity.owner == geteuid(), retained.identity.mode & 0o777 == 0o700,
              retained.identity.device == container.identity.device,
              !retained.identity.sameIdentity(as: source.identity),
              !retained.identity.sameIdentity(as: current.identity),
              try retained.entries(path: ".", includeRecovery: true).allSatisfy({ scopeNames.contains($0.name) }),
              try fingerprint(retained) == expected else { throw NativeMemoryVault.Failure.conflict }

        try lease.active { try Task.checkCancellation(); try container.validate() }
        let stage = try AgentWorkspaceRoot(url: folder(".fusion-retire-" + UUID().uuidString.lowercased(), in: container))
        let stagedURL = stage.url.appendingPathComponent("Previous Vault", isDirectory: true)
        let flags = UInt32(RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH | RENAME_EXCL)
        defer {
            if (try? stage.validateIdentity()) != nil {
                _ = unlinkat(container.descriptor.value, stage.url.lastPathComponent, AT_REMOVEDIR)
            }
        }
        func restore() {
            guard (try? stage.validateIdentity()) != nil, (try? container.validateIdentity()) != nil else { return }
            if renameatx_np(stage.descriptor.value, "Previous Vault",
                           container.descriptor.value, "Previous Vault", flags) == 0 {
                _ = fsync(container.descriptor.value)
            }
        }
        try lease.active {
            try Task.checkCancellation()
            try stage.validate()
            try retained.validate()
            try source.validate()
            try current.validate()
            guard try io.metadataIfPresent(at: leaf, in: container.descriptor.value)?.identity.fileIdentity == identity,
                  renameatx_np(container.descriptor.value, "Previous Vault",
                               stage.descriptor.value, "Previous Vault", flags) == 0 else {
                throw NativeMemoryVault.Failure.conflict
            }
        }
        do {
            try stage.validate()
            guard try io.metadataIfPresent(at: leaf, in: stage.descriptor.value)?.identity.fileIdentity == identity,
                  fsync(stage.descriptor.value) == 0, fsync(container.descriptor.value) == 0 else {
                throw NativeMemoryVault.Failure.conflict
            }
            try recycle(stagedURL)
            guard try io.metadataIfPresent(at: leaf, in: stage.descriptor.value) == nil else {
                throw NativeMemoryVault.Failure.uncertain
            }
        } catch {
            restore()
            throw error
        }
    }

    static func publish(_ paths: Paths, in parentURL: URL, publication: NativeMemoryVault.ImportPublication) throws {
        let parent = try AgentWorkspaceRoot(url: parentURL)
        let io = ProjectContentPOSIXFileSystem()
        let from = paths.staging.lastPathComponent
        let to = paths.published.lastPathComponent
        guard paths.staging.deletingLastPathComponent().path == parent.url.path,
              paths.published.deletingLastPathComponent().path == parent.url.path,
              from.hasPrefix(".fusion-vault-transfer-"), to.hasPrefix("Fusion Vault Transfer "),
              let actual = try io.metadataIfPresent(at: Data(from.utf8), in: parent.descriptor.value),
              actual.identity.fileIdentity.bytes == paths.identity, actual.identity.isDirectory else {
            throw NativeMemoryVault.Failure.conflict
        }
        try publication.active {
            try parent.validate()
            guard try io.metadataIfPresent(at: Data(from.utf8), in: parent.descriptor.value) == actual,
                  renameatx_np(parent.descriptor.value, from, parent.descriptor.value, to,
                    UInt32(RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH | RENAME_EXCL)) == 0
            else { throw NativeMemoryVault.Failure.conflict }
            guard fsync(parent.descriptor.value) == 0,
                  try io.metadataIfPresent(at: Data(to.utf8), in: parent.descriptor.value)?.identity.fileIdentity.bytes == paths.identity
            else { throw NativeMemoryVault.Failure.uncertain }
        }
    }
}
