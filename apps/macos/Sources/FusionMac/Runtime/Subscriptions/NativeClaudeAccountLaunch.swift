import Darwin
import Foundation

/// Private vendor state and the shared OS boundary. Account operations use
/// auth subcommands; text turns additionally require the no-tools launch and
/// strict protocol checks in NativeClaudeTextClient.
struct NativeClaudeAccountLaunch: Sendable {
    private static let versions = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/claude/versions")
    // Synthetic state fixtures use this path; production always supplies the resolver's verified program.
    private static let fixtureExecutable = versions.appendingPathComponent("2.1.301")
    let directory: URL
    let environment: [String: String]
    let prefixArguments: [String]
    let lease: NativeClaudeStateLease
    let protocolProfile: NativeClaudeProtocolProfile
    let selectedProgram: NativeVendorProgram?
    private let stateRoot: URL?

    init(directory: URL, environment: [String: String], prefixArguments: [String],
         lease: NativeClaudeStateLease, protocolProfile: NativeClaudeProtocolProfile = .pinned2_1_133,
         selectedProgram: NativeVendorProgram? = nil, stateRoot: URL? = nil) {
        self.directory = directory; self.environment = environment; self.prefixArguments = prefixArguments
        self.lease = lease; self.protocolProfile = protocolProfile
        self.selectedProgram = selectedProgram; self.stateRoot = stateRoot
    }

    static func prepare(stateRoot: URL) throws -> Self {
        let program = try chooseVerifiedProgram()
        return try prepareVerifiedState(stateRoot: stateRoot, executable: program.executable,
            protocolProfile: .verified(version: program.version), selectedProgram: program)
    }
    private static func chooseVerifiedProgram() throws -> NativeVendorProgram {
        do { return try NativeVendorPrograms.chooseClaude() }
        catch NativeVendorPrograms.Failure.missing { throw NativeClaudeAccountError.missingCLI }
        catch let rejection as NativeVendorCompatibility.Rejection { throw rejection }
        catch let rejection as NativeVendorPrograms.CandidateRejection { throw rejection }
        catch { throw NativeClaudeAccountError.unsupportedVersion }
    }
    func refreshed() throws -> Self {
        guard selectedProgram != nil else { return self } // Synthetic fixture.
        return try replacingVerifiedProgram(Self.chooseVerifiedProgram())
    }
    func replacingVerifiedProgram(_ program: NativeVendorProgram) throws -> Self {
        guard let stateRoot, program.isCurrent() else { throw NativeClaudeAccountError.unsupportedVersion }
        return Self(directory: directory, environment: environment,
            prefixArguments: ["-D", "RUNTIME=" + stateRoot.path, "-D", "EXECUTABLE=" + program.executable.path,
                              "-p", Self.profile, program.executable.path],
            lease: lease, protocolProfile: try .verified(version: program.version),
            selectedProgram: program, stateRoot: stateRoot)
    }
    func requireCurrent() throws {
        guard selectedProgram?.isCurrent() ?? true else { throw NativeClaudeAccountError.unsupportedVersion }
    }
    /// Separate from the public executable check so synthetic state tests need no vendor process.
    static func prepareVerifiedState(stateRoot: URL, executable: URL = fixtureExecutable,
                                     protocolProfile: NativeClaudeProtocolProfile = .candidate2_1_301,
                                     selectedProgram: NativeVendorProgram? = nil) throws -> Self {
        let root = stateRoot
        guard root.isFileURL, root.host == nil || root.host == "", root.query == nil, root.fragment == nil,
              !root.pathComponents.contains("."), !root.pathComponents.contains(".."), root.path != "/", !root.path.contains("\0"), root.path.utf8.count <= 2048 else {
            throw NativeClaudeAccountError.privateState
        }
        try createDirectoryWithoutLinks(root)
        var metadata = stat()
        guard lstat(root.path, &metadata) == 0, metadata.st_uid == getuid(), metadata.st_mode & 0o777 == 0o700 else {
            throw NativeClaudeAccountError.privateState
        }
        let fd = open(root.appendingPathComponent(".fusion-lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw NativeClaudeAccountError.privateState }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(fd); throw NativeClaudeAccountError.busy }
        let lease = NativeClaudeStateLease(fd)
        let sideChats = root.appendingPathComponent("sidechat-runs", isDirectory: true)
        if selectedProgram != nil {
            _ = try NativeSubscriptionRunDirectory.sweep(runsRoot: sideChats, vendor: .claude)
        } else {
            _ = try NativeSubscriptionRunDirectory.sweep(runsRoot: sideChats, executable: executable)
        }
        try inspectPrivateTree(root)
        let home = root.appendingPathComponent("home"), config = root.appendingPathComponent("config")
        let temporary = root.appendingPathComponent("tmp"), cwd = root.appendingPathComponent("neutral")
        for url in [home, config, temporary, cwd] { try createDirectoryWithoutLinks(url) }
        return Self(directory: cwd,
            environment: ["HOME": home.path, "CLAUDE_CONFIG_DIR": config.path, "TMPDIR": temporary.path,
                          "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"],
            prefixArguments: ["-D", "RUNTIME=" + root.path, "-D", "EXECUTABLE=" + executable.path, "-p", profile, executable.path],
            lease: lease, protocolProfile: protocolProfile, selectedProgram: selectedProgram, stateRoot: root)
    }
    func makeSideChatDirectory() throws -> NativeSubscriptionRunDirectory {
        guard protocolProfile.supportsSideChat, lease.isHeld, let stateRoot,
              let executable = prefixArguments.last else { throw NativeClaudeAccountError.unsupportedVersion }
        let runs = stateRoot.appendingPathComponent("sidechat-runs", isDirectory: true)
        try Self.createDirectoryWithoutLinks(runs)
        if selectedProgram != nil {
            _ = try NativeSubscriptionRunDirectory.sweep(runsRoot: runs, vendor: .claude)
        } else {
            _ = try NativeSubscriptionRunDirectory.sweep(runsRoot: runs, executable: URL(fileURLWithPath: executable))
        }
        let run = runs.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard mkdir(run.path, 0o700) == 0 else { throw NativeClaudeAccountError.privateState }
        return try NativeSubscriptionRunDirectory(root: run, executable: URL(fileURLWithPath: executable), processGroup: true)
    }
    func sideChatLaunch(run: URL, settings: URL) throws -> Self {
        guard protocolProfile.supportsSideChat, lease.isHeld, let stateRoot,
              let executable = prefixArguments.last,
              run.deletingLastPathComponent().path == stateRoot.appendingPathComponent("sidechat-runs", isDirectory: true).path,
              UUID(uuidString: run.lastPathComponent) != nil,
              settings.deletingLastPathComponent().path == run.path,
              settings.lastPathComponent.hasPrefix("fusion-text-"), settings.pathExtension == "json" else {
            throw NativeClaudeAccountError.privateState
        }
        var environment = environment
        environment["HOME"] = run.path
        environment["TMPDIR"] = run.path
        return Self(directory: run, environment: environment,
            prefixArguments: ["-D", "RUNTIME=" + stateRoot.path, "-D", "EXECUTABLE=" + executable,
                              "-D", "RUN=" + run.path,
                              "-D", "RUN_RECORD=" + run.appendingPathComponent(".fusion-process.json").path,
                              "-D", "RUN_PENDING=" + run.appendingPathComponent(".fusion-process.pending").path,
                              "-D", "SETTINGS=" + settings.path,
                              "-p", Self.sideChatProfile, executable],
            lease: lease, protocolProfile: protocolProfile, selectedProgram: selectedProgram, stateRoot: stateRoot)
    }

    // Only Fusion writes the launch settings. The side child can read account
    // state and settings, and may write solely inside its disposable run.
    static let sideChatProfile = profile.replacingOccurrences(
        of: "(allow file-write* (subpath (param \"RUNTIME\")))",
        with: "(allow file-write* (subpath (param \"RUN\")))") +
        "\n(deny file-write* (literal (param \"RUN_RECORD\")) (literal (param \"RUN_PENDING\")) (literal (param \"SETTINGS\")))\n(deny file-write-unlink (literal (param \"RUN\")))"

    private static func createDirectoryWithoutLinks(_ url: URL) throws {
        var path = ""
        for component in url.pathComponents.dropFirst() {
            path += "/" + component
            var value = stat()
            if lstat(path, &value) != 0 {
                guard errno == ENOENT, mkdir(path, 0o700) == 0, lstat(path, &value) == 0 else { throw NativeClaudeAccountError.privateState }
            }
            guard value.st_mode & S_IFMT == S_IFDIR else { throw NativeClaudeAccountError.privateState }
        }
    }
    private static func inspectPrivateTree(_ root: URL) throws {
        var failed = false
        guard let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
            errorHandler: { _, _ in failed = true; return false }) else { throw NativeClaudeAccountError.privateState }
        var count = 0
        for case let url as URL in entries {
            count += 1
            var value = stat()
            guard count <= 4096, lstat(url.path, &value) == 0, value.st_uid == getuid(), value.st_mode & 0o022 == 0 else {
                throw NativeClaudeAccountError.privateState
            }
            let kind = value.st_mode & S_IFMT
            guard kind == S_IFDIR || (kind == S_IFREG && value.st_nlink == 1) else { throw NativeClaudeAccountError.privateState }
            guard !["settings.json", "settings.local.json", ".mcp.json", "claude.md", "hooks", "plugins"].contains(url.lastPathComponent.lowercased()) else {
                throw NativeClaudeAccountError.privateState
            }
        }
        guard !failed else { throw NativeClaudeAccountError.privateState }
    }

    // security is required by this unmodified CLI even for auth status. The pinned
    // vendor scopes its Keychain service names to SHA256(CLAUDE_CONFIG_DIR)[0..<8].
    // Fusion never reads these entries. No shell, open, hooks, or project reads.
    static let profile = #"""
(version 1)
(deny default)
(allow process-fork)
(allow process-exec (literal (param "EXECUTABLE")) (literal "/usr/bin/security"))
(deny process-exec (file-mode #o4000) (file-mode #o2000))
(allow file-read-metadata)
(allow file-read* file-map-executable
 (literal "/") (subpath "/bin") (subpath "/usr/bin") (subpath "/usr/lib") (subpath "/usr/share")
 (subpath "/System/Library") (subpath "/System/Cryptexes") (subpath "/System/Volumes/Preboot/Cryptexes")
 (literal (param "EXECUTABLE")) (subpath (param "RUNTIME")))
(allow file-write* (subpath (param "RUNTIME")))
(deny file-link file-write-setugid)
(allow file-read* file-write-data (literal "/dev/null") (literal "/dev/zero"))
(allow file-read* (literal "/dev/random") (literal "/dev/urandom"))
(allow file-read* (subpath "/private/var/db/timezone") (literal "/private/etc/localtime"))
(allow sysctl-read)
(allow mach-lookup (global-name "com.apple.SecurityServer") (global-name "com.apple.trustd.agent"))
(allow network-outbound (remote ip "*:*"))
(allow network-outbound (literal "/private/var/run/mDNSResponder"))
(allow file-read* (literal "/private/etc/ssl/openssl.cnf") (literal "/private/etc/ssl/cert.pem"))
(allow network-inbound (local ip "localhost:*"))
(deny appleevent-send)
"""#
}

final class NativeClaudeStateLease: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32?
    private var state: NativeRuntimeCleanupState = .pending
    private let unlock: @Sendable (Int32) -> Int32
    private let close: @Sendable (Int32) -> Int32
    init(_ descriptor: Int32,
         unlock: @escaping @Sendable (Int32) -> Int32 = { flock($0, LOCK_UN) },
         close: @escaping @Sendable (Int32) -> Int32 = { Darwin.close($0) }) {
        self.descriptor = descriptor >= 0 ? descriptor : nil
        self.unlock = unlock; self.close = close
        if descriptor < 0 { state = .settled }
    }
    var isHeld: Bool { lock.withLock { descriptor != nil } }
    var cleanupState: NativeRuntimeCleanupState { lock.withLock { state } }
    /// Called only after the account's exact native resources and roots join.
    /// Consume the descriptor before either syscall: failed close may have reused
    /// its number, so no subsequent attempt may operate on that number again.
    func releaseAfterOwnedDrain() -> NativeRuntimeCleanupState {
        lock.withLock {
            guard let original = descriptor else { return state }
            descriptor = nil
            let unlocked = unlock(original), closed = close(original)
            state = unlocked == 0 && closed == 0 ? .settled : .ownershipUnknown
            return state
        }
    }
    deinit { _ = releaseAfterOwnedDrain() }
}
