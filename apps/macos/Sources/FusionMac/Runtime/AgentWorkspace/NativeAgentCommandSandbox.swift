import Foundation

/// Deliberately limited local preview. sandbox-exec is deprecated and this
/// profile uses Darwin-specific syscall numbers. Unsupported policy fails
/// closed; no direct-shell fallback is permitted.
///
/// The profile is pathname based: native descriptor checks before, during and
/// after execution detect external root/ancestor moves, but cannot provide a
/// VM's atomic isolation against another same-user process replacing the root.
/// Commands cannot themselves unlink/rename the granted root or recovery data.
enum NativeAgentCommandSandbox {
    private static let xcodeDeveloperRoot = "/Applications/Xcode.app/Contents/Developer/"
    private static let xcodePython = URL(fileURLWithPath: "/Applications/Xcode.app/Contents/Developer/Library/Frameworks/Python3.framework/Versions/Current/Resources/Python.app/Contents/MacOS/Python")
    private static let xcodeGit = URL(fileURLWithPath: "/Applications/Xcode.app/Contents/Developer/usr/bin/git")
    private static let xcodeMake = URL(fileURLWithPath: "/Applications/Xcode.app/Contents/Developer/usr/bin/make")
    private static let xcodeSwift = URL(fileURLWithPath: "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift")

    /// Keep ordinary Full access commands under the user's authority and
    /// reserve Docker Desktop's local daemon and credential paths for its broker.
    static let directProjectDockerBoundary = #"""
    (version 1)
    (allow default)
    (deny process-exec
      (subpath "/Applications/Docker.app/Contents/Resources")
      (regex #"/docker-credential-[^/]+$"))
    (deny network-outbound
      (literal "/var/run/docker.sock") (literal "/private/var/run/docker.sock")
      (subpath (string-append (param "USER_HOME") "/.docker"))
      (subpath (string-append (param "USER_HOME") "/Library/Containers/com.docker.docker")))
    (deny file-read* file-write*
      (subpath (string-append (param "USER_HOME") "/.docker"))
      (subpath (string-append (param "USER_HOME") "/Library/Containers/com.docker.docker")))
    """#

    static let recoveryNamespaceDenials = #"""
    (deny file-read* file-write* file-link (regex #"/[.][fF][uU][sS][iI][oO][nN]-(([aA][gG][eE][nN][tT]|[cC][hH][eE][cC][kK][pP][oO][iI][nN][tT])-[rR][eE][cC][oO][vV][eE][rR][yY]-|[sS][oO][uU][rR][cC][eE]-[sS][aA][vV][eE]-[vV]1-)[^/]*(/|$)"))
    """#

    static func recoveryDenials(rootCount: Int, ancestorCount: Int) -> String {
        "\n" + recoveryNamespaceDenials + (0..<rootCount).map {
            "\n(deny file-read* file-write* file-link (subpath (param \"RECOVERY_DENY_\($0)\")))"
        }.joined() + (0..<ancestorCount).map {
            "\n(deny file-write-unlink (literal (param \"RECOVERY_ANCESTOR_\($0)\")))"
        }.joined() + "\n"
    }

    // Whole protected namespace components at any depth, including case aliases.
    // Native tree admission rejects namespace symlinks before launch.
    private static let gitControlDenials = #"""
    (deny file-write* (regex #"/[.]([gG][iI][tT]|[aA][gG][eE][nN][tT][sS]|[cC][oO][dD][eE][xX]|[aA][wW][sS])(/|$)"))
    """#

    static let profile = #"""
    (version 1)
    (deny default)
    (allow process-exec process-fork)
    (deny process-exec (file-mode #o4000) (file-mode #o2000))
    (deny file-write-setugid file-link)
    (allow file-read-metadata)
    (allow file-read* file-map-executable
      (literal "/")
      (subpath "/bin") (subpath "/usr/bin") (subpath "/usr/lib") (subpath "/usr/share")
      (subpath "/System/Library") (subpath "/System/Cryptexes") (subpath "/System/Volumes/Preboot/Cryptexes")
      (subpath "/Library/Apple")
      (subpath "/Applications/Xcode.app/Contents")
      (subpath (param "WORKSPACE")) (subpath (param "SCRATCH")))
    (allow file-read* file-write-data (literal "/dev/null") (literal "/dev/zero"))
    (allow file-read* (literal "/dev/random") (literal "/dev/urandom"))
    (allow file-read-data file-write-data (subpath "/dev/fd"))
    (allow file-write* (subpath (param "WORKSPACE")) (subpath (param "SCRATCH")))
    (allow sysctl-read)
    (deny network*)
    (deny syscall-unix (syscall-number 82 147 244))
    (deny file-read* file-write* (regex #"/[.][fF][uU][sS][iI][oO][nN]-(([aA][gG][eE][nN][tT]|[cC][hH][eE][cC][kK][pP][oO][iI][nN][tT])-[rR][eE][cC][oO][vV][eE][rR][yY]-|[sS][oO][uU][rR][cC][eE]-[sS][aA][vV][eE]-[vV]1-)[^/]*(/|$)"))
    (deny file-write-unlink (literal (param "WORKSPACE")))
    """#

    /// Reviewed project commands can write ordinary workspace files while
    /// protected metadata and agent configuration namespaces remain immutable.
    /// Only the system TLS configuration and public root bundle are readable.
    static let projectProfile = profile + "\n" + gitControlDenials + "\n" + #"""
    (allow file-read* (literal "/private/etc/ssl/openssl.cnf") (literal "/private/etc/ssl/cert.pem"))
    (deny file-read* file-write* (subpath "/System/Library/Keychains") (subpath "/Library/Keychains"))
    """# + "\n"

    /// Add only outbound IP and system name resolution and trust evaluation to
    /// the ordinary project profile. Unix services, inbound binds and the
    /// Keychain service stay denied. The worker retains the same scratch environment.
    static let networkProjectProfile = projectProfile + #"""
    (allow network-outbound (remote ip "*:*"))
    (allow network-outbound (literal "/private/var/run/mDNSResponder"))
    (allow mach-lookup
      (global-name "com.apple.SystemConfiguration.DNSConfiguration")
      (global-name "com.apple.TrustEvaluationAgent")
      (global-name "com.apple.trustd.agent"))
    """# + "\n"

    /// Exact native `git init` runs in a private same-volume stage, never in
    /// the selected root. Only the stage's metadata directory is writable;
    /// native no-replace publication is a separate fenced operation.
    static let gitInitProfile = NativeGitReadSandbox.profile + #"""
    (allow file-write-create (literal (param "GITDIR")))
    (allow file-write* (subpath (param "GITDIR")))
    """# + "\n"

    static func restrictedWriteDenials(count: Int) -> String {
        (0..<count).map {
            "\n(deny file-write* (subpath (param \"COMMAND_WRITE_DENY_\($0)\")))"
        }.joined() + "\n"
    }

    /// Verification grants only the selected project and private scratch. The
    /// explicit denies also cover a protected path placed below a broad project
    /// root or reached through a pathname alias inside it.
    static func verificationProfile(protectedRootCount: Int) -> String {
        profile + "\n(deny file-write* (regex #\"/[.][gG][iI][tT](/|$)\"))\n"
            + (0..<protectedRootCount).map {
            "\n(deny file-read* file-write* (subpath (param \"VERIFICATION_DENY_\($0)\")))"
        }.joined() + "\n"
    }

    /// Separate direct-executable policy. Never append runtime grants to the
    /// generic shell or Local Worker policy. Paths remain parameter data.
    static func nodeProfile(imageCount: Int) throws -> String {
        guard (1...128).contains(imageCount) else { throw NativeAgentCommandFailure.invalidRequest }
        let images = (0..<imageCount).map { "(literal (param \"NODE_IMAGE_\($0)\"))" }
        let platform = ["(subpath \"/usr/lib\")", "(subpath \"/System/Library\")",
                        "(subpath \"/System/Cryptexes\")", "(subpath \"/System/Volumes/Preboot/Cryptexes\")"]
        let mappings = (["(literal (param \"NODE_EXEC\"))"] + platform + images).joined(separator: " ")
        return #"""
        (version 1)
        (deny default)
        (allow process-exec (literal (param "NODE_EXEC")))
        (deny process-exec (file-mode #o4000) (file-mode #o2000))
        (deny process-fork)
        (deny file-write-setugid file-link)
        (allow file-read-metadata)
        (allow file-read-data file-read-xattr
          (literal "/") (literal (param "NODE_EXEC"))
          (subpath "/usr/lib") (subpath "/usr/share") (subpath "/System/Library")
          (subpath "/System/Cryptexes") (subpath "/System/Volumes/Preboot/Cryptexes")
          (subpath "/Library/Apple")
          (subpath (param "WORKSPACE")) (subpath (param "SCRATCH")))
        (deny file-map-executable (subpath (param "WORKSPACE")) (subpath (param "SCRATCH")))
        (allow file-read-data file-write-data (literal "/dev/null") (literal "/dev/zero"))
        (allow file-read-data (literal "/dev/random") (literal "/dev/urandom"))
        (allow file-read-data file-write-data (subpath "/dev/fd"))
        (allow file-write* (subpath (param "WORKSPACE")) (subpath (param "SCRATCH")))
        (allow sysctl-read)
        (deny network*)
        (deny syscall-unix (syscall-number 82 147 244))
        (deny file-read* file-write* (regex #"/[.][fF][uU][sS][iI][oO][nN]-(([aA][gG][eE][nN][tT]|[cC][hH][eE][cC][kK][pP][oO][iI][nN][tT])-[rR][eE][cC][oO][vV][eE][rR][yY]-|[sS][oO][uU][rR][cC][eE]-[sS][aA][vV][eE]-[vV]1-)[^/]*(/|$)"))
        (deny file-write-unlink (literal (param "WORKSPACE")))
    """# + "\n" + gitControlDenials + "\n(allow file-read-data file-read-xattr " + images.joined(separator: " ") + ")\n"
            + "(define node-mappings (require-any " + mappings + "))\n"
            + "(allow file-map-executable node-mappings)\n"
            + "(deny file-map-executable (require-not node-mappings))\n"
    }

    static func nodeParameters(executablePath: String, imagePaths: [String]) -> [String] {
        ["-D", "NODE_EXEC=" + executablePath] + imagePaths.enumerated().flatMap {
            ["-D", "NODE_IMAGE_\($0.offset)=" + $0.element]
        }
    }

    /// /usr/bin/python3 is an Apple tool-selection launcher. Its spawning
    /// behavior conflicts with the command process-group policy. Resolve the
    /// real interpreter inside the already-readable Xcode tree, without granting
    /// another runtime directory or inheriting the user's shell environment.
    static func prepareTools(scratch: URL) throws {
        try prepareTools(scratch: scratch, gitCandidate: xcodeGit)
    }

    static func prepareTools(scratch: URL, gitCandidate: URL) throws {
        let tools = scratch.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        try installXcodeTool(alias: "python3", candidate: xcodePython, tools: tools,
            unavailableMessage: "Fusion: Python 3 requires the Xcode Python interpreter, which is unavailable.")
        // /usr/bin/git is an Xcode selection shim. It tries to create its own
        // cache and launch xcodebuild, both intentionally unavailable in this
        // scrubbed sandbox. The direct Xcode Git executable is already in the
        // allowed runtime tree, so use a private alias rather than relaxing the
        // sandbox or inheriting personal developer configuration.
        try installXcodeTool(alias: "git", candidate: gitCandidate, tools: tools,
            unavailableMessage: "Fusion: Git requires the Xcode Git executable, which is unavailable.")
        try installXcodeTool(alias: "make", candidate: xcodeMake, tools: tools,
            unavailableMessage: "Fusion: Make requires the Xcode Make executable, which is unavailable.")
        // /usr/bin/swift is another tool-selection launcher. In the scrubbed
        // environment it asks xcrun to resolve xcodebuild and fails before the
        // command itself starts. The Xcode toolchain driver is already within
        // the explicitly readable runtime tree, so pin the same private alias
        // pattern used for Git and Python.
        try installXcodeTool(alias: "swift", candidate: xcodeSwift, tools: tools,
            unavailableMessage: "Fusion: Swift requires the Xcode toolchain, which is unavailable.")
    }

    private static func installXcodeTool(alias: String, candidate: URL, tools: URL,
                                         unavailableMessage: String) throws {
        let destination = tools.appendingPathComponent(alias)
        let canonicalCandidate = candidate.standardizedFileURL
        let target = canonicalCandidate.resolvingSymlinksInPath()
        if canonicalCandidate.path.hasPrefix(xcodeDeveloperRoot), target.path.hasPrefix(xcodeDeveloperRoot),
           FileManager.default.isExecutableFile(atPath: target.path) {
            try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: target)
        } else {
            // Never run a system tool-selection shim as an invisible fallback or
            // add another runtime automatically when this exact Xcode tool is unavailable.
            let message = "#!/bin/sh\nprintf '%s\\n' '\(unavailableMessage)' >&2\nexit 127\n"
            try Data(message.utf8).write(to: destination, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destination.path)
        }
    }

    static func environment(scratch: URL, fullAccess: Bool = false) -> [String] {
        if fullAccess {
            return [
                "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                "HOME=\(FileManager.default.homeDirectoryForCurrentUser.path)",
                "TMPDIR=\(scratch.path)/",
                "LANG=C",
                "LC_ALL=C",
            ]
        }
        return ["PATH=\(scratch.appendingPathComponent("bin").path):/usr/bin:/bin", "HOME=\(scratch.path)", "TMPDIR=\(scratch.path)/",
                "CFFIXED_USER_HOME=\(scratch.path)", "XDG_CACHE_HOME=\(scratch.path)",
                "LANG=C", "LC_ALL=C"]
    }
}
