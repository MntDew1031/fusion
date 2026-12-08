import Darwin
import CryptoKit
import Foundation
import FusionCore

struct EditedCopyCreationResult: Sendable {
    let outcome: EditedCopyWriteOutcome
    let receipt: VerifiedCreatedFile?
}

/// A one-use native observation produced only after exclusive creation and
/// descriptor/byte verification. URLs never enter an EditorSourceBinding.
final class VerifiedCreatedFile: @unchecked Sendable, CustomStringConvertible {
    struct Ancestor: Sendable { let identity: ProjectFileIdentity; let relativePath: ProjectRelativePath }
    let bytes: Data
    let fileIdentity: ProjectFileIdentity
    let displayName: String
    private let ancestors: [Ancestor]
    private let lock = NSLock()
    private var consumed = false
    private var origin: CreatedFileDraftOrigin?
    var description: String { "VerifiedCreatedFile([redacted])" }

    fileprivate init(bytes: Data, identity: ProjectFileIdentity, displayName: String, ancestors: [Ancestor]) {
        self.bytes = bytes; fileIdentity = identity; self.displayName = displayName; self.ancestors = ancestors
    }
    @MainActor func bindOrigin(_ candidate: CreatedFileDraftOrigin) -> Bool {
        guard !lock.withLock({ consumed }), origin == nil,
              bytes.count == candidate.byteCount,
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == candidate.sha256 else { return false }
        origin = candidate
        return true
    }
    @MainActor func belongs(to candidate: EditorBufferStore) -> Bool { origin?.matches(candidate) == true }
    func relativePath(in root: ProjectFileIdentity) -> ProjectRelativePath? {
        ancestors.first { $0.identity == root }?.relativePath
    }
    func consume(_ apply: () -> Bool) -> Bool {
        guard lock.withLock({ if consumed { return false }; consumed = true; return true }) else { return false }
        return apply()
    }
}

/// Create-only destination authority comes from the explicit save panel. The
/// existing project metadata is used later only to match an observed ancestor;
/// it never authorizes this write or a future Save.
enum VerifiedCreatedFileWriter {
    static func write(_ bytes: Data, to destination: URL) async -> EditedCopyCreationResult {
        let task = Task.detached(priority: .userInitiated) { writeSynchronously(bytes, to: destination) }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private static func writeSynchronously(_ bytes: Data, to destination: URL) -> EditedCopyCreationResult {
        func outcome(_ value: EditedCopyWriteOutcome) -> EditedCopyCreationResult { .init(outcome: value, receipt: nil) }
        let scope = destination.startAccessingSecurityScopedResource()
        defer { if scope { destination.stopAccessingSecurityScopedResource() } }
        guard !Task.isCancelled else { return outcome(.cancelled) }
        guard destination.isFileURL, destination.host == nil || destination.host == "",
              destination.query == nil, destination.fragment == nil,
              bytes.count <= EditorTextLimits.maximumFileBytes,
              (try? EditorTextCodec.decode(bytes)) != nil else { return outcome(.uncertain) }
        do {
            let parentURL = destination.deletingLastPathComponent()
            let leaf = destination.lastPathComponent
            guard !leaf.isEmpty, leaf != ".", leaf != "..", !leaf.contains("\0") else { return outcome(.uncertain) }
            let parent = try AgentWorkspaceRoot.openAbsoluteDirectory(parentURL.path)
            let parentIdentity = try ProjectDescriptorIdentity.read(parent.value)
            var existing = stat()
            if fstatat(parent.value, leaf, &existing, AT_SYMLINK_NOFOLLOW) == 0 { return outcome(.destinationExists) }
            guard errno == ENOENT else { return outcome(.uncertain) }
            let temporary = ".fusion-create-" + UUID().uuidString + ".tmp"
            let stage = try AgentWorkspaceDescriptor(openat(parent.value, temporary, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600))
            var moved = false
            defer { if !moved { _ = unlinkat(parent.value, temporary, 0) } }
            try bytes.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    try Task.checkCancellation()
                    let count = Darwin.write(stage.value, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { throw AgentWorkspaceFailure.unavailable }
                    offset += count
                }
            }
            guard fsync(stage.value) == 0 else { return outcome(.uncertain) }
            let stageIdentity = try ProjectDescriptorIdentity.read(stage.value)
            let currentParent = try AgentWorkspaceRoot.openAbsoluteDirectory(parentURL.path)
            guard try ProjectDescriptorIdentity.read(currentParent.value) == parentIdentity else { return outcome(.uncertain) }
            try Task.checkCancellation()
            guard renameatx_np(parent.value, temporary, parent.value, leaf,
                               UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)) == 0 else {
                return outcome(errno == EEXIST ? .destinationExists : .uncertain)
            }
            moved = true
            guard fsync(parent.value) == 0 else { return outcome(.uncertain) }
            let created = try AgentWorkspaceDescriptor(openat(parent.value, leaf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
            let before = try created.metadata()
            guard before.kind == "file", before.links == 1, before.size == bytes.count,
                  try ProjectDescriptorIdentity.read(created.value) == stageIdentity else { return outcome(.uncertain) }
            var observed = Data(), chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = read(created.value, &chunk, chunk.count)
                if count < 0, errno == EINTR { continue }
                guard count >= 0, observed.count + count <= bytes.count else { return outcome(.uncertain) }
                if count == 0 { break }
                observed.append(contentsOf: chunk.prefix(count))
            }
            guard observed == bytes, try created.metadata() == before, !Task.isCancelled else { return outcome(.uncertain) }
            let finalParent = try AgentWorkspaceRoot.openAbsoluteDirectory(parentURL.path)
            guard try ProjectDescriptorIdentity.read(finalParent.value) == parentIdentity else { return outcome(.uncertain) }
            var ancestors = [VerifiedCreatedFile.Ancestor]()
            var observedAncestors: [(URL, ProjectDescriptorIdentity)] = []
            var path = parentURL, relativeNames = [leaf]
            for _ in 0..<128 {
                let descriptor = try AgentWorkspaceRoot.openAbsoluteDirectory(path.path)
                let identity = try ProjectDescriptorIdentity.read(descriptor.value)
                let relative = try ProjectRelativePath(components: relativeNames.map { try ProjectRawName(bytes: Data($0.utf8)) })
                ancestors.append(.init(identity: identity.fileIdentity, relativePath: relative))
                observedAncestors.append((path, identity))
                if path.path == "/" { break }
                relativeNames.insert(path.lastPathComponent, at: 0)
                path = path.deletingLastPathComponent()
            }
            for (url, identity) in observedAncestors {
                let current = try AgentWorkspaceRoot.openAbsoluteDirectory(url.path)
                guard try ProjectDescriptorIdentity.read(current.value) == identity else { return outcome(.uncertain) }
            }
            // The name still names the created inode after ancestor matching.
            var named = stat()
            guard fstatat(parent.value, leaf, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  try ProjectDescriptorIdentity(metadata: named) == stageIdentity,
                  try created.metadata() == before else { return outcome(.uncertain) }
            return .init(outcome: .exported, receipt: VerifiedCreatedFile(bytes: bytes,
                identity: stageIdentity.fileIdentity, displayName: try ProjectRawName(bytes: Data(leaf.utf8)).displayName, ancestors: ancestors))
        } catch is CancellationError { return outcome(.cancelled) }
        catch { return outcome(.uncertain) }
    }
}
