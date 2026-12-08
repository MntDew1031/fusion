import Darwin
import Foundation

final class NativeCodexStateLease: @unchecked Sendable {
    private let lease: NativeClaudeStateLease
    let runDirectory: NativeSubscriptionRunDirectory?
    private let cleanupLock = NSLock()
    private var cleanupResult: NativeRuntimeCleanupState?
    init(_ descriptor: Int32, runDirectory: NativeSubscriptionRunDirectory? = nil,
         unlock: @escaping @Sendable (Int32) -> Int32 = { flock($0, LOCK_UN) },
         close: @escaping @Sendable (Int32) -> Int32 = { Darwin.close($0) }) {
        lease = NativeClaudeStateLease(descriptor, unlock: unlock, close: close)
        self.runDirectory = runDirectory
    }
    var isHeld: Bool { lease.isHeld }
    /// The closed account owner calls this only after every owned operation,
    /// process, and reader has settled. Retained launch values cannot extend the lock.
    @discardableResult
    func releaseAfterOwnedDrain() -> NativeRuntimeCleanupState {
        cleanupLock.withLock {
            if let cleanupResult { return cleanupResult }
            let released = lease.releaseAfterOwnedDrain()
            let result = released == .settled ? runDirectory?.removeAfterOwnedDrain() ?? .settled : released
            cleanupResult = result
            return result
        }
    }
}

enum NativeCodexAccountLaunchError: Error, Equatable {
    case missingCLI, privateStateUnavailable, privateStatePermissions, privateStateUnsupported, privateStateLimit
}

struct NativeCodexAccountLaunch: Sendable {
    let arguments: [String]
    let directory: URL
    let environment: [String: String]
    let lease: NativeCodexStateLease
    let chatGPTCredential: NativeChatGPTLaunchCredential?
    static let executable = NativeVendorPrograms.privateExecutable(for: .codex)
    let program: NativeVendorProgram?
    var version: String { program?.version ?? NativeCodexProtocol.supportedVersion }

    func recheckExecutable() throws {
        guard let program else { return }
        guard program.isCurrent(), NativeVendorPrograms.checkSignature(program.executable, team: NativeVendorExec.Vendor.codex.team),
              program.isCurrent() else {
            throw NativeCodexTransportError.unsupportedVersion
        }
    }

    init(arguments: [String], directory: URL, environment: [String: String], lease: NativeCodexStateLease,
         chatGPTCredential: NativeChatGPTLaunchCredential? = nil, program: NativeVendorProgram? = nil) {
        self.arguments = arguments; self.directory = directory; self.environment = environment
        self.lease = lease; self.chatGPTCredential = chatGPTCredential; self.program = program
    }

    /// A fresh per-run home cannot inherit managed Codex login or configuration.
    static func prepareChatGPT(stateRoot: URL, credential: NativeChatGPTLaunchCredential,
                               forbiddenRoots: [URL] = []) throws -> Self {
        try prepareChatGPT(stateRoot: stateRoot, credential: credential,
                           forbiddenRoots: forbiddenRoots, program: selectProgram())
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    static func prepareChatGPTFixture(stateRoot: URL, credential: NativeChatGPTLaunchCredential,
                                      forbiddenRoots: [URL] = [], program: NativeVendorProgram) throws -> Self {
        try prepareChatGPT(stateRoot: stateRoot, credential: credential, forbiddenRoots: forbiddenRoots, program: program)
    }
#endif

    private static func prepareChatGPT(stateRoot: URL, credential: NativeChatGPTLaunchCredential,
                                       forbiddenRoots: [URL], program: NativeVendorProgram) throws -> Self {
        let base = try prepare(stateRoot: stateRoot, forbiddenRoots: forbiddenRoots, requiresFreshRoot: true,
                               program: program, useFileCredentials: false, disposable: true)
        return Self(arguments: base.arguments + chatGPTProvider + ["-c", "cli_auth_credentials_store=\"ephemeral\""], directory: base.directory, environment: base.environment,
                    lease: base.lease, chatGPTCredential: credential, program: base.program)
    }

    /// The pinned catalog uses the same Responses provider configuration as project runs.
    static func prepareProjectCatalog(stateRoot: URL) throws -> Self {
        let base = try prepare(stateRoot: stateRoot, forbiddenRoots: [], requiresFreshRoot: true,
                               program: selectProgram(), sandboxProfile: offlineProfile)
        return Self(arguments: base.arguments + chatGPTProvider + ["-c", "check_for_update_on_startup=false"],
                    directory: base.directory, environment: base.environment, lease: base.lease, program: base.program)
    }

    private static let chatGPTProvider = ["-c", "model_provider=\"openai_chatgpt_plan\"", "-c",
        "model_providers.openai_chatgpt_plan={name=\"ChatGPT plan\",base_url=\"https://api.openai.com/v1\",wire_api=\"responses\",requires_openai_auth=true,supports_websockets=false}"]

    /// Used by explicit Connect and saved-account restore. Reads the public executable, never auth contents.
    static func prepare(stateRoot: URL, forbiddenRoots: [URL] = []) throws -> Self {
        try prepare(stateRoot: stateRoot, forbiddenRoots: forbiddenRoots, requiresFreshRoot: false,
                    program: selectProgram())
    }

    private static func selectProgram() throws -> NativeVendorProgram {
        do { return try NativeVendorPrograms.chooseCodex().program }
        catch NativeVendorPrograms.Failure.missing { throw NativeCodexAccountLaunchError.missingCLI }
        catch let rejection as NativeVendorCompatibility.Rejection { throw rejection }
        catch let rejection as NativeVendorPrograms.CandidateRejection { throw rejection }
        catch { throw NativeCodexTransportError.unsupportedVersion }
    }

    private static func prepare(stateRoot: URL, forbiddenRoots: [URL], requiresFreshRoot: Bool,
                                program: NativeVendorProgram, sandboxProfile: String = profile,
                                useFileCredentials: Bool = true, disposable: Bool = false) throws -> Self {
        let executable = program.executable
        let packageProfile = try Self.packageProfile(sandboxProfile, signedPaths: program.signedRelativePaths)
        // standardizedFileURL rewrites an existing /private/tmp path to the
        // /tmp symlink on macOS. Preserve the exact no-link authority path.
        let root = stateRoot
        guard root.isFileURL, root.host == nil || root.host == "", root.query == nil, root.fragment == nil,
              root.path != "/", !root.path.contains("\0"), root.path.utf8.count < 2048,
              !root.pathComponents.contains("."), !root.pathComponents.contains("..") else {
            throw NativeCodexTransportError.invalidRequest
        }
        let comparison = try comparisonRoot(root)
        guard try !forbiddenRoots.contains(where: { overlaps(comparison, try comparisonRoot($0)) }) else {
            throw NativeCodexTransportError.invalidRequest
        }
        try createDirectoryWithoutLinks(root, requiresFreshLeaf: requiresFreshRoot)
        var info = stat()
        guard lstat(root.path, &info) == 0 else { throw NativeCodexAccountLaunchError.privateStateUnavailable }
        guard info.st_uid == getuid(), info.st_mode & 0o777 == 0o700 else {
            throw NativeCodexAccountLaunchError.privateStatePermissions
        }
        let runDirectory = disposable ? try NativeSubscriptionRunDirectory(root: root, executable: executable) : nil
        var prepared = false
        defer { if !prepared { _ = runDirectory?.removeAfterOwnedDrain() } }
        let lock = open(root.appendingPathComponent(".fusion-lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw NativeCodexAccountLaunchError.privateStateUnavailable }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(lock); throw NativeCodexTransportError.busy }
        let lease = NativeCodexStateLease(lock, runDirectory: runDirectory)
        defer { if !prepared { _ = lease.releaseAfterOwnedDrain() } }
        try validatePrivateTree(root, executable: executable)
        let home = root.appendingPathComponent("home"), temporary = root.appendingPathComponent("tmp"), cwd = root.appendingPathComponent("neutral")
        for url in [home, temporary, cwd] { try createDirectoryWithoutLinks(url) }
        let disabled = ["shell_tool", "unified_exec", "shell_snapshot", "hooks", "plugins", "apps", "browser_use",
                        "browser_use_external", "browser_use_full_cdp_access", "computer_use", "code_mode_host",
                        "multi_agent", "remote_plugin", "skill_mcp_dependency_install", "workspace_dependencies",
                        "view_image", "goals"]
        var arguments = ["-D", "RUNTIME=" + root.path,
                         "-D", "INSTALL=" + executable.deletingLastPathComponent().deletingLastPathComponent().path,
                         "-D", "SKILLS=" + home.appendingPathComponent(".codex/skills").path, "-p", packageProfile, executable.path, "app-server", "--stdio", "--strict-config"]
        for flag in disabled { arguments += ["-c", "features.\(flag)=false"] }
        // The pinned vendor's agent tool catalog uses this setting independently
        // of the legacy multi_agent feature flag. Fusion owns delegated work.
        arguments += ["-c", "agents.enabled=false"]
        // Catalog-selected CodeModeOnly overrides feature flags. Keep Fusion's
        // exact namespace callable directly while the vendor host stays disabled.
        arguments += ["-c", "features.code_mode.direct_only_tool_namespaces=[\"fusion\"]"]
        arguments += ["-c", "orchestrator={skills={enabled=false},mcp={enabled=false}}",
                      "-c", "tools={update_plan={enabled=false},experimental_request_user_input={enabled=false}}"]
        arguments += ["-c", "web_search=\"disabled\""]
        if useFileCredentials { arguments += ["-c", "cli_auth_credentials_store=\"file\""] }
        prepared = true
        return Self(arguments: arguments, directory: cwd,
                    environment: ["HOME": home.path, "TMPDIR": temporary.path, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"], lease: lease, program: program)
    }
    private static func overlaps(_ a: URL, _ b: URL) -> Bool {
        a.path == b.path || a.path.hasPrefix(b.path + "/") || b.path.hasPrefix(a.path + "/") || b.path == "/"
    }
    /// POSIX canonical comparison only; never substitutes for the original
    /// launch path, whose every component must still pass lstat without links.
    private static func comparisonRoot(_ url: URL) throws -> URL {
        guard url.isFileURL, url.path.hasPrefix("/"), url.path.utf8.count < 2048 else {
            throw NativeCodexTransportError.invalidRequest
        }
        var ancestor = url, suffix: [String] = []
        while true {
            if let canonical = realpath(ancestor.path, nil) {
                defer { free(canonical) }
                var result = URL(fileURLWithPath: String(cString: canonical))
                for component in suffix.reversed() { result.appendPathComponent(component) }
                return result
            }
            guard errno == ENOENT, ancestor.path != "/" else {
                throw NativeCodexAccountLaunchError.privateStateUnavailable
            }
            suffix.append(ancestor.lastPathComponent)
            ancestor.deleteLastPathComponent()
        }
    }
    private static func createDirectoryWithoutLinks(_ url: URL, requiresFreshLeaf: Bool = false) throws {
        var path = ""
        for part in url.pathComponents.dropFirst() {
            path += "/" + part
            var value = stat()
            if requiresFreshLeaf, path == url.path {
                guard mkdir(path, 0o700) == 0, lstat(path, &value) == 0 else {
                    throw NativeCodexAccountLaunchError.privateStateUnavailable
                }
            } else if lstat(path, &value) != 0 {
                guard errno == ENOENT, mkdir(path, 0o700) == 0, lstat(path, &value) == 0 else { throw NativeCodexAccountLaunchError.privateStateUnavailable }
            }
            guard value.st_mode & S_IFMT == S_IFDIR else { throw NativeCodexAccountLaunchError.privateStateUnsupported }
        }
    }
    /// Metadata-only admission. Codex 0.149.1 installs its bundled system skills
    /// and may leave arg0 helper links after termination. They are not user config:
    /// the skill tree remains unreadable/unexecutable in the auth-only sandbox,
    /// and helper links must point directly to the selected verified binary.
    static func validatePrivateTree(_ root: URL, executable: URL = Self.executable) throws {
        var enumerationFailed = false
        guard let iterator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
            options: [], errorHandler: { _, _ in enumerationFailed = true; return false }) else {
            throw NativeCodexAccountLaunchError.privateStateUnavailable
        }
        let skills = "home/.codex/skills", systemSkills = "home/.codex/skills/.system"
        var count = 0
        for case let url as URL in iterator {
            count += 1
            guard count <= 4096 else { throw NativeCodexAccountLaunchError.privateStateLimit }
            var value = stat()
            guard lstat(url.path, &value) == 0 else { throw NativeCodexAccountLaunchError.privateStateUnavailable }
            guard value.st_uid == getuid(), value.st_mode & 0o022 == 0 else {
                throw NativeCodexAccountLaunchError.privateStatePermissions
            }
            let relative = String(url.path.dropFirst(root.path.count + 1))
            let kind = value.st_mode & S_IFMT
            if kind == S_IFLNK {
                guard try isVerifiedArgvHelper(url, relativePath: relative, executable: executable) else {
                    throw NativeCodexAccountLaunchError.privateStateUnsupported
                }
                continue
            }
            guard kind == S_IFDIR || (kind == S_IFREG && value.st_nlink == 1) else {
                throw NativeCodexAccountLaunchError.privateStateUnsupported
            }
            if relative == skills || relative == systemSkills {
                guard kind == S_IFDIR else { throw NativeCodexAccountLaunchError.privateStateUnsupported }
                continue
            }
            if relative.hasPrefix(skills + "/"), !relative.hasPrefix(systemSkills + "/") {
                throw NativeCodexAccountLaunchError.privateStateUnsupported
            }
            let name = url.lastPathComponent.lowercased()
            guard !["config.toml", "agents.md", "hooks", "plugins", "skills", "rules"].contains(name) else {
                throw NativeCodexAccountLaunchError.privateStateUnsupported
            }
        }
        guard !enumerationFailed else { throw NativeCodexAccountLaunchError.privateStateUnavailable }
    }

    private static func isVerifiedArgvHelper(_ url: URL, relativePath: String, executable: URL) throws -> Bool {
        let parts = relativePath.split(separator: "/").map(String.init)
        guard parts.count == 6, Array(parts.prefix(4)) == ["home", ".codex", "tmp", "arg0"],
              parts[4].hasPrefix("codex-arg0"),
              parts[4].dropFirst("codex-arg0".count).count == 6,
              parts[4].dropFirst("codex-arg0".count).utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
              }),
              ["applypatch", "apply_patch", "codex-execve-wrapper"].contains(parts[5]) else { return false }
        // readlink reads the link itself, never the destination or credentials.
        var bytes = [UInt8](repeating: 0, count: 2048)
        let size = readlink(url.path, &bytes, bytes.count)
        guard size > 0, size < bytes.count else { return false }
        return Data(bytes.prefix(size)) == Data(executable.path.utf8)
    }
    static func packageProfile(_ base: String, signedPaths: [String]) throws -> String {
        guard !signedPaths.isEmpty, signedPaths.allSatisfy({ path in
            path.utf8.allSatisfy { byte in
                (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || [45, 46, 47, 95].contains(byte)
            }
        }) else { throw NativeCodexTransportError.unsupportedVersion }
        let images = signedPaths.map { #" (literal (string-append (param "INSTALL") "/"# + $0 + #""))"# }
        let profile = base + "\n(define fusion-signed-images (require-any" + images.joined() + "))" + #"""

(deny process-exec file-map-executable (require-all (subpath (param "INSTALL")) (require-not fusion-signed-images)))
(allow file-map-executable fusion-signed-images)
"""#
        // Leave room for the sealed bootstrap rule added at spawn.
        guard profile.utf8.count <= 32_000 else { throw NativeCodexTransportError.unsupportedVersion }
        return profile
    }

    private static let offlineProfile = #"""
(version 1)
(deny default)
(allow process-exec)
(deny process-fork)
(deny process-exec (file-mode #o4000) (file-mode #o2000))
(allow file-read-metadata)
(allow file-read* file-map-executable
 (literal "/") (subpath "/bin") (subpath "/usr/bin") (subpath "/usr/lib") (subpath "/usr/share")
 (subpath "/System/Library") (subpath "/System/Cryptexes") (subpath "/System/Volumes/Preboot/Cryptexes")
 (subpath (param "RUNTIME")))
(allow file-read* (subpath (param "INSTALL")))
(allow file-write* (subpath (param "RUNTIME")))
(deny file-write* (literal (string-append (param "RUNTIME") "/.fusion-process.json"))
                  (literal (string-append (param "RUNTIME") "/.fusion-process.pending")))
; Bundled files may be recreated by the vendor, but auth never consumes skills.
(deny file-read-data file-map-executable process-exec (subpath (param "SKILLS")))
(deny file-link file-write-setugid)
(allow file-read* file-write-data (literal "/dev/null") (literal "/dev/zero"))
(allow file-read* (literal "/dev/random") (literal "/dev/urandom"))
; The pinned CLI synchronizes managed preferences before it serves initialize.
(allow mach-lookup (global-name "com.apple.cfprefsd.agent") (global-name "com.apple.cfprefsd.daemon"))
(allow ipc-posix-shm-read-data (ipc-posix-name-prefix "apple.cfprefs."))
(allow sysctl-read)
(deny appleevent-send)
"""#

    // Trusted vendor authentication and the separately gated, environment-free text path only.
    private static let profile = offlineProfile + "\n" + #"""
; The pinned vendor TLS verifier needs both certificate trust services.
; These are service capabilities, not filesystem grants. Keep this profile auth-only.
(allow mach-lookup (global-name "com.apple.SecurityServer") (global-name "com.apple.trustd.agent"))
(allow network-outbound (remote ip "*:*"))
(allow network-outbound (literal "/private/var/run/mDNSResponder"))
(allow file-read* (literal "/private/etc/ssl/openssl.cnf") (literal "/private/etc/ssl/cert.pem"))
(allow network-inbound (local ip "localhost:*"))
"""#
}
