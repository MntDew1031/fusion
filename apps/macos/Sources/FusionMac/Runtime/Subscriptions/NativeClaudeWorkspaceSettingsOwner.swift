import Darwin
import Foundation

/// Serial, account-operation-owned settings resource. Construction is inert;
/// callers retain this owner before createAndWrite can acquire any descriptor.
final class NativeClaudeWorkspaceSettingsOwner {
    struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let generation: UInt32
        let type: mode_t

        init(_ value: stat) {
            device = value.st_dev; inode = value.st_ino
            generation = value.st_gen; type = value.st_mode & S_IFMT
        }
    }

    /// Injection is confined to original settings syscalls. A creator must return
    /// its descriptor directly; it cannot throw after acquiring an unreturned FD.
    struct Operations: Sendable {
        var openDirectory: @Sendable (URL) -> Int32 = {
            Darwin.open($0.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        var create: @Sendable (Int32, String) -> Int32 = {
            Darwin.openat($0, $1, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        var descriptorIdentity: @Sendable (Int32) -> Identity? = { descriptor in
            var value = stat()
            guard Darwin.fstat(descriptor, &value) == 0 else { return nil }
            return Identity(value)
        }
        var namedIdentity: @Sendable (Int32, String) -> Identity? = { parent, name in
            var value = stat()
            guard Darwin.fstatat(parent, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
            return Identity(value)
        }
        var write: @Sendable (Int32, Data) -> Int = { descriptor, data in
            data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        }
        var close: @Sendable (Int32) -> Int32 = { Darwin.close($0) }
        var unlink: @Sendable (Int32, String) -> Int32 = { Darwin.unlinkat($0, $1, 0) }
    }

    static let content = Data(#"{"disableAllHooks":true,"autoMemoryEnabled":false}"#.utf8)
    private static let candidateContent = Data(#"{"disableAllHooks":true,"autoMemoryEnabled":false,"enabledPlugins":{"cc-plugin-agents-md@builtin":false,"cc-plugin-plugin-authoring@builtin":false,"cc-plugin-privacy@builtin":false}}"#.utf8)
    let url: URL
    private let payload: Data
    private let operations: Operations
    private var lifetime: NativeClaudeStateLease?
    private var retained: NativeClaudeWorkspaceSettingsOwner?
    private var creationAttempted = false
    private var cleanupAttempted = false
    private var cleanupCompleted = false
    private var unknown = false
    private var directory: Int32?
    private var directoryIdentity: Identity?
    private var file: Int32?
    private var fileIdentity: Identity?
    private var directoryCloseAttempted = false
    private var fileCloseAttempted = false
    private var removed = false

    init(url: URL, lifetime: NativeClaudeStateLease? = nil,
         protocolProfile: NativeClaudeProtocolProfile = .pinned2_1_133, operations: Operations = .init()) {
        self.url = url; self.lifetime = lifetime; self.operations = operations
        switch protocolProfile {
        case .pinned2_1_133: payload = Self.content
        case .current: payload = Self.candidateContent
        }
    }

    var cleanupState: NativeRuntimeCleanupState {
        if unknown { return .ownershipUnknown }
        return cleanupCompleted ? .settled : .pending
    }

    func createAndWrite() throws {
        guard !creationAttempted, !cleanupAttempted, url.isFileURL,
              !url.lastPathComponent.isEmpty, ![".", ".."].contains(url.lastPathComponent) else {
            throw NativeRuntimeError.launchFailed
        }
        creationAttempted = true
        let parent = operations.openDirectory(url.deletingLastPathComponent())
        guard parent >= 0 else { throw NativeRuntimeError.launchFailed }
        directory = parent // Adopt before metadata, creation, or any other fallible work.
        retained = self // Pending/unknown retains the original descriptors and state lease.
        guard let identity = operations.descriptorIdentity(parent), identity.type == S_IFDIR else {
            unknown = true; throw NativeClaudeAccountError.cleanupIncomplete
        }
        directoryIdentity = identity
        let descriptor = operations.create(parent, url.lastPathComponent)
        guard descriptor >= 0 else { throw NativeRuntimeError.launchFailed }
        file = descriptor // Adopt before fstat/write, including their failure paths.
        guard let identity = operations.descriptorIdentity(descriptor), identity.type == S_IFREG else {
            unknown = true; throw NativeClaudeAccountError.cleanupIncomplete
        }
        fileIdentity = identity
        guard operations.write(descriptor, payload) == payload.count else {
            throw NativeRuntimeError.writeFailed
        }
        closeFileOnce()
        guard !unknown else { throw NativeClaudeAccountError.cleanupIncomplete }
    }

    /// Only after the original vendor stops using settings. This one attempt
    /// consumes each close/unlink capability; errors remain unknown on retry.
    @discardableResult
    func cleanup() -> NativeRuntimeCleanupState {
        guard !cleanupAttempted else { return cleanupState }
        cleanupAttempted = true
        closeFileOnce()
        if file != nil {
            if let directory, let directoryIdentity, let fileIdentity,
               operations.descriptorIdentity(directory) == directoryIdentity,
               operations.namedIdentity(directory, url.lastPathComponent) == fileIdentity {
                // Darwin has no compare-inode unlink primitive. This uses the
                // established owned private-directory boundary: verify the held
                // directory and no-follow entry immediately before unlinkat.
                // It refuses observed replacements; it does not certify safety
                // against concurrent same-user namespace tampering in this gap.
                if operations.unlink(directory, url.lastPathComponent) == 0 { removed = true }
                else { unknown = true }
            } else { unknown = true }
        }
        closeDirectoryOnce()
        if file != nil, !removed { unknown = true }
        cleanupCompleted = true
        if !unknown { retained = nil; lifetime = nil }
        return cleanupState
    }

    private func closeFileOnce() {
        guard let file, !fileCloseAttempted else { return }
        fileCloseAttempted = true
        if operations.close(file) != 0 { unknown = true }
    }
    private func closeDirectoryOnce() {
        guard let directory, !directoryCloseAttempted else { return }
        directoryCloseAttempted = true
        if operations.close(directory) != 0 { unknown = true }
    }
    // Defensive FD closure only. Deinitialization never guesses path ownership
    // or retries a descriptor whose close may already have released its number.
    deinit { closeFileOnce(); closeDirectoryOnce() }
}
