import Darwin
import Foundation

/// Seatbelt description for an independently authorized repository.
/// No arbitrary URL becomes a repository lease here. The caller must bind these
/// names to its retained descriptors and revalidate controls before publication.
/// Seatbelt names are not atomic containment against same-user rename races.
enum NativeGitReadSandbox {
    enum Failure: Error, Equatable { case invalidPath, invalidDirectory, overlappingScratch, unsupportedPath }
    enum Command: Sendable {
        case configuration, status, version
        case diff(path: Data, staged: Bool)
        case diffSummary(path: Data, staged: Bool)
        case branches, history(oid: String, skip: Int), commitFiles(oid: String)
        case commitDiff(oid: String, path: Data)
        case worktrees
    }
    struct Description: Sendable {
        let executable: URL
        let environment: [String: String]
        private let tool: NativeGitToolLocator.Tool
        let repository: URL
        private let layout: NativeGitRepositoryLayout?
        private let scratch: URL
        private let repositoryChain: [DirectoryIdentity]
        private let scratchChain: [DirectoryIdentity]
        fileprivate init(tool: NativeGitToolLocator.Tool, repository: URL, scratch: URL, layout: NativeGitRepositoryLayout?,
                         repositoryChain: [DirectoryIdentity], scratchChain: [DirectoryIdentity]) {
            self.tool = tool; self.repository = repository; self.scratch = scratch; self.layout = layout
            self.repositoryChain = repositoryChain; self.scratchChain = scratchChain
            executable = tool.sandboxExecutable
            environment = NativeGitReadSandbox.environment(scratch: scratch, layout: layout)
        }
        func revalidate() throws {
            try tool.revalidate()
            try layout?.revalidate()
            try NativeGitReadSandbox.validateDirectory(repository)
            try NativeGitReadSandbox.validateDirectory(scratch, privateToUser: true)
            let current = try NativeGitReadSandbox.disjointChains(repository: repository, scratch: scratch)
            guard current.0 == repositoryChain, current.1 == scratchChain else { throw Failure.invalidDirectory }
            if let layout, layout.isLinked {
                _ = try NativeGitReadSandbox.disjointChains(repository: layout.gitDirectory, scratch: scratch)
                _ = try NativeGitReadSandbox.disjointChains(repository: layout.commonDirectory, scratch: scratch)
            }
        }
        func arguments(for command: Command) throws -> [String] {
            try revalidate()
            let gitArguments: [String]
            switch command {
            case .version: gitArguments = ["version"]
            case .configuration:
                gitArguments = ["config", "--file", (layout?.commonDirectory ?? repository.appendingPathComponent(".git")).appendingPathComponent("config").path, "--no-includes", "--null", "--list"]
            case .status:
                gitArguments = ["status", "--porcelain=v2", "-z", "--branch", "--ahead-behind", "--untracked-files=all", "--find-renames=50%", "--ignore-submodules=all"]
            case .diff(let path, let staged):
                let value = try NativeGitReadSandbox.argumentPath(path)
                gitArguments = ["diff"] + (staged ? ["--cached"] : []) +
                    ["--patch", "--no-ext-diff", "--no-textconv", "--no-renames", "--no-color", "--no-relative",
                     "--src-prefix=a/", "--dst-prefix=b/", "--unified=3", "--inter-hunk-context=0", "--", value]
            case .diffSummary(let path, let staged):
                let value = try NativeGitReadSandbox.argumentPath(path)
                gitArguments = ["diff"] + (staged ? ["--cached"] : []) +
                    ["--numstat", "-z", "--no-ext-diff", "--no-textconv", "--no-renames", "--no-color", "--no-relative", "--", value]
            case .branches:
                gitArguments = ["for-each-ref", "--sort=refname", "--format=%(refname)%00%(objectname)%00%(symref)",
                                "refs/heads", "refs/remotes"]
            case .history(let oid, let skip):
                guard (0...5000).contains(skip) else { throw Failure.unsupportedPath }
                gitArguments = ["log", "--format=%H%x00%s%x00%an%x00%ar%x00", "--max-count=50",
                                "--skip=\(skip)", try NativeGitReadSandbox.objectID(oid)]
            case .commitFiles(let oid):
                gitArguments = ["diff-tree", "--root", "--no-commit-id", "--name-status", "-z", "-r",
                                "--no-renames", "--diff-merges=first-parent", try NativeGitReadSandbox.objectID(oid)]
            case .commitDiff(let oid, let path):
                gitArguments = ["show", "--format=", "--patch", "--no-ext-diff", "--no-textconv",
                                "--no-renames", "--diff-merges=first-parent", "--no-color", "--no-relative", "--src-prefix=a/", "--dst-prefix=b/",
                                "--unified=3", "--inter-hunk-context=0", try NativeGitReadSandbox.objectID(oid), "--",
                                try NativeGitReadSandbox.argumentPath(path)]
            case .worktrees:
                gitArguments = ["worktree", "list", "--porcelain", "-z"]
            }
            let registry: Bool
            if case .worktrees = command { registry = true } else { registry = false }
            return NativeGitReadSandbox.sandboxArguments(git: tool.executable, repository: repository, scratch: scratch,
                layout: layout, worktreeRegistry: registry) +
                [tool.executable.path] + NativeGitReadSandbox.commonArguments(repository: repository, layout: layout) + gitArguments
        }
    }

    static func prepare(tool: NativeGitToolLocator.Tool, repository: URL, scratch: URL,
                        layout: NativeGitRepositoryLayout? = nil) throws -> Description {
        try validateDirectory(repository)
        try validateDirectory(scratch, privateToUser: true)
        let chains = try disjointChains(repository: repository, scratch: scratch)
        if let layout {
            guard layout.repository == repository else { throw Failure.invalidDirectory }
            try layout.revalidate()
            if layout.isLinked {
                _ = try disjointChains(repository: layout.gitDirectory, scratch: scratch)
                _ = try disjointChains(repository: layout.commonDirectory, scratch: scratch)
            }
        }
        try tool.revalidate()
        return Description(tool: tool, repository: repository, scratch: scratch, layout: layout,
            repositoryChain: chains.0, scratchChain: chains.1)
    }

    // Fixed policy. Parameters are data supplied via sandbox-exec -D, not
    // interpolated Seatbelt expressions. No process-fork permission exists.
    // Local Darwin SDK numbers: setpgid=82, setsid=147, posix_spawn=244.
    // Deny group/session escape and spawning; process-fork remains denied.
    static let profile = #"""
    (version 1)
    (deny default)
    (allow process-exec (literal (param "GIT")))
    (deny process-exec (file-mode #o4000) (file-mode #o2000))
    (allow file-read-metadata)
    (allow file-read*
      (literal "/") (literal (param "GIT"))
      (subpath "/usr/lib") (subpath "/usr/share")
      (subpath "/System/Library") (subpath "/System/Cryptexes")
      (subpath "/System/Volumes/Preboot/Cryptexes")
      (subpath "/Library/Apple")
      (subpath (param "REPO")) (subpath (param "SCRATCH")))
    (allow file-map-executable
      (literal (param "GIT")) (subpath "/usr/lib")
      (subpath "/System/Library") (subpath "/System/Cryptexes")
      (subpath "/System/Volumes/Preboot/Cryptexes") (subpath "/Library/Apple"))
    (allow file-read* file-write-data (literal "/dev/null") (literal "/dev/zero"))
    (allow file-read* (literal "/dev/random") (literal "/dev/urandom"))
    (allow file-read-data file-write-data (subpath "/dev/fd"))
    (allow file-write* (subpath (param "SCRATCH")))
    (allow sysctl-read)
    (deny network*)
    (deny syscall-unix (syscall-number 82 147 244))
    """#

    // Git v2.50.1 attr.c git_attr_system_is_enabled() independently reads
    // GIT_ATTR_NOSYSTEM; core.attributesFile only controls the global file.
    static func environment(scratch: URL, layout: NativeGitRepositoryLayout? = nil) -> [String: String] {
        var result = ["PATH": "/usr/bin:/bin", "HOME": scratch.path, "TMPDIR": scratch.path + "/",
         "CFFIXED_USER_HOME": scratch.path, "XDG_CONFIG_HOME": scratch.path, "XDG_CACHE_HOME": scratch.path,
         "LANG": "C", "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
         "GIT_CONFIG_SYSTEM": "/dev/null", "GIT_OPTIONAL_LOCKS": "0", "GIT_NO_LAZY_FETCH": "1",
         "GIT_NO_REPLACE_OBJECTS": "1", "GIT_TERMINAL_PROMPT": "0", "GIT_ATTR_NOSYSTEM": "1"]
        if let layout, layout.isLinked { result["GIT_COMMON_DIR"] = layout.commonDirectory.path }
        return result
    }
    static func commonArguments(repository: URL, layout: NativeGitRepositoryLayout? = nil) -> [String] {
        var result = ["--git-dir=" + (layout?.gitDirectory ?? repository.appendingPathComponent(".git")).path,
                      "--work-tree=" + repository.path, "--no-pager", "--literal-pathspecs",
                      "--no-optional-locks", "--no-lazy-fetch"]
        for setting in ["core.fsmonitor=false", "core.hooksPath=/dev/null", "core.attributesFile=/dev/null",
                        "core.excludesFile=/dev/null", "submodule.recurse=false", "status.submoduleSummary=false",
                        "maintenance.auto=false", "gc.auto=0", "color.ui=false"] {
            result += ["-c", setting]
        }
        return result
    }
    static func objectID(_ value: String) throws -> String {
        guard value.utf8.count == 40,
              value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw Failure.unsupportedPath
        }
        return value
    }
    static func sandboxArguments(git: URL, repository: URL, scratch: URL,
                                 layout: NativeGitRepositoryLayout? = nil, worktreeRegistry: Bool = false) -> [String] {
        var parameters = ["-D", "GIT=" + git.path, "-D", "REPO=" + repository.path, "-D", "SCRATCH=" + scratch.path]
        var policy = profile
        if let layout, layout.isLinked {
            let linked = linkedReadGrants(layout: layout, worktreeRegistry: worktreeRegistry)
            parameters += linked.parameters
            policy += linked.policy
        }
        return parameters + ["-p", policy]
    }
    static func linkedReadGrants(layout: NativeGitRepositoryLayout, worktreeRegistry: Bool = false) -> (parameters: [String], policy: String) {
        var parameters = ["-D", "GIT_DIR=" + layout.gitDirectory.path,
                           "-D", "COMMON_OBJECTS=" + layout.commonDirectory.appendingPathComponent("objects").path,
                           "-D", "COMMON_REFS=" + layout.commonDirectory.appendingPathComponent("refs").path,
                           "-D", "COMMON_CONFIG=" + layout.commonDirectory.appendingPathComponent("config").path,
                           "-D", "COMMON_PACKED_REFS=" + layout.commonDirectory.appendingPathComponent("packed-refs").path,
                           "-D", "COMMON_EXCLUDE=" + layout.commonDirectory.appendingPathComponent("info/exclude").path,
                           "-D", "COMMON_ATTRIBUTES=" + layout.commonDirectory.appendingPathComponent("info/attributes").path]
        var policy = "\n" + #"""
            (allow file-read* (subpath (param "GIT_DIR")) (subpath (param "COMMON_OBJECTS"))
              (subpath (param "COMMON_REFS")) (literal (param "COMMON_CONFIG"))
              (literal (param "COMMON_PACKED_REFS")) (literal (param "COMMON_ATTRIBUTES"))
              (literal (param "COMMON_EXCLUDE")))
            """#
        if worktreeRegistry {
            parameters += ["-D", "COMMON_WORKTREES=" + layout.commonDirectory.appendingPathComponent("worktrees").path,
                           "-D", "COMMON_HEAD=" + layout.commonDirectory.appendingPathComponent("HEAD").path]
            policy += "\n(allow file-read* (subpath (param \"COMMON_WORKTREES\")) (literal (param \"COMMON_HEAD\")))"
        }
        return (parameters, policy)
    }
    /// Explicit fixture seam exercises the identical kernel policy with a small
    /// native denial probe. It cannot mint a trusted Tool or a production command.
    static func probeArgumentsForTesting(executable: URL, repository: URL, scratch: URL, arguments: [String],
                                         layout: NativeGitRepositoryLayout? = nil) throws -> [String] {
        try validateCanonicalPath(executable); try validateDirectory(repository); try validateDirectory(scratch, privateToUser: true)
        _ = try disjointChains(repository: repository, scratch: scratch)
        if let layout {
            guard layout.repository == repository else { throw Failure.invalidDirectory }
            try layout.revalidate()
        }
        return sandboxArguments(git: executable, repository: repository, scratch: scratch, layout: layout) + [executable.path] + arguments
    }
    static func argumentPath(_ bytes: Data) throws -> String {
        guard !bytes.isEmpty, bytes.count <= 4096, !bytes.contains(0), bytes.first != 47,
              let value = String(data: bytes, encoding: .utf8), Data(value.utf8) == bytes,
              !value.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw Failure.unsupportedPath
        }
        return value
    }
    static func validateCanonicalPath(_ url: URL) throws {
        guard url.isFileURL, url.host == nil || url.host == "", url.query == nil, url.fragment == nil,
              url.path.hasPrefix("/"), url.path.utf8.count <= 4096, !url.path.utf8.contains(0) else { throw Failure.invalidPath }
        var path = URL(fileURLWithPath: "/", isDirectory: true)
        let components = url.pathComponents.dropFirst()
        for (index, component) in components.enumerated() {
            guard component != ".", component != ".." else { throw Failure.invalidPath }
            path.appendPathComponent(component)
            var value = stat()
            guard lstat(path.path, &value) == 0, value.st_mode & S_IFMT != S_IFLNK,
                  index == components.count - 1 || value.st_mode & S_IFMT == S_IFDIR else { throw Failure.invalidPath }
        }
    }
    static func validateDirectory(_ url: URL, privateToUser: Bool = false) throws {
        try validateCanonicalPath(url)
        var value = stat()
        guard lstat(url.path, &value) == 0, value.st_mode & S_IFMT == S_IFDIR else { throw Failure.invalidDirectory }
        if privateToUser {
            guard value.st_uid == getuid(), value.st_mode & 0o077 == 0 else { throw Failure.invalidDirectory }
        }
    }
    fileprivate struct DirectoryIdentity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let generation: UInt32
    }
    private static func disjointChains(repository: URL, scratch: URL) throws -> ([DirectoryIdentity], [DirectoryIdentity]) {
        let repo = try directoryChain(repository), home = try directoryChain(scratch)
        guard let repositoryRoot = repo.last, let scratchRoot = home.last,
              !home.contains(repositoryRoot), !repo.contains(scratchRoot) else { throw Failure.overlappingScratch }
        return (repo, home)
    }
    private static func directoryChain(_ url: URL) throws -> [DirectoryIdentity] {
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        var result: [DirectoryIdentity] = []
        for component in [""] + Array(url.pathComponents.dropFirst()) {
            if !component.isEmpty { current.appendPathComponent(component) }
            var value = stat()
            guard lstat(current.path, &value) == 0, value.st_mode & S_IFMT == S_IFDIR else { throw Failure.invalidDirectory }
            result.append(DirectoryIdentity(device: value.st_dev, inode: value.st_ino, generation: value.st_gen))
        }
        return result
    }
}
