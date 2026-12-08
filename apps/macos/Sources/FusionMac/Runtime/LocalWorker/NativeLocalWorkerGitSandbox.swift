import Foundation

/// Fixed, no-network Git commands for an app-private Local Worker snapshot.
/// This is deliberately separate from `NativeGitReadSandbox`: it may write the
/// copied task checkout, but it can never write the selected source checkout.
/// It has no model-provided executable, argument, environment, branch, cwd or
/// repository value.
enum NativeLocalWorkerGitSandbox {
    enum Failure: Error, Equatable, Sendable {
        case invalidScratch
        case overlappingRoots
        case changedCheckout
    }

    enum Command: Sendable {
        case createTaskBranch
        case head
        case status
        case diff
    }

    struct Invocation: Sendable {
        let executable: URL
        let arguments: [String]
        let environment: [String: String]
        private let description: Description
        private let command: Command

        fileprivate init(description: Description, command: Command, arguments: [String]) {
            self.description = description
            self.command = command
            executable = description.tool.sandboxExecutable
            self.arguments = arguments
            environment = description.environment
        }

        /// Revalidate immediately before the owned process is admitted. The
        /// initial branch creation additionally verifies the copied `HEAD` is
        /// untouched; later evidence commands intentionally allow its expected
        /// branch update while retaining root and `.git` directory anchors.
        func revalidate() throws {
            try description.revalidate(command: command, requiresInitialHead: command == .createTaskBranch)
        }

        /// Branch creation is the one fixed command that changes `HEAD`.
        /// After every settled process we retain the trusted executable,
        /// checkout root, `.git` directory, scratch and ancestor chains, while
        /// intentionally no longer comparing the pre-branch `HEAD` inode.
        func revalidateAfterExecution() throws {
            try description.revalidate(command: command, requiresInitialHead: false)
        }
    }

    struct Description: Sendable {
        fileprivate let tool: NativeGitToolLocator.Tool
        /// Retains the exact descriptor whose name is still checked below the
        /// Fusion-owned checkout parent. Never recover this owner from the
        /// durable snapshot/path alone.
        let checkout: NativeLocalWorkerPrivateCheckout
        let scratch: URL
        let environment: [String: String]
        private let scratchIdentity: NativeLocalWorkerTaskSnapshot.Identity
        private let checkoutChain: [NativeLocalWorkerTaskSnapshot.Identity]
        private let scratchChain: [NativeLocalWorkerTaskSnapshot.Identity]

        fileprivate init(tool: NativeGitToolLocator.Tool,
                         checkout: NativeLocalWorkerPrivateCheckout,
                         scratch: URL,
                         scratchIdentity: NativeLocalWorkerTaskSnapshot.Identity,
                         checkoutChain: [NativeLocalWorkerTaskSnapshot.Identity],
                         scratchChain: [NativeLocalWorkerTaskSnapshot.Identity]) {
            self.tool = tool
            self.checkout = checkout
            self.scratch = scratch
            self.scratchIdentity = scratchIdentity
            self.checkoutChain = checkoutChain
            self.scratchChain = scratchChain
            environment = NativeLocalWorkerGitSandbox.environment(scratch: scratch)
        }

        func invocation(for command: Command) throws -> Invocation {
            try revalidate(command: command, requiresInitialHead: command == .createTaskBranch)
            let git: [String]
            switch command {
            case .createTaskBranch:
                git = ["checkout", "--quiet", "--no-track", "-b", NativeLocalWorkerTaskSnapshot.branchName(for: checkout.snapshot.taskID)]
            case .head:
                git = ["rev-parse", "--verify", "--quiet", "HEAD"]
            case .status:
                git = ["status", "--porcelain=v2", "-z", "--branch", "--ahead-behind", "--untracked-files=all", "--no-renames", "--ignore-submodules=all"]
            case .diff:
                git = ["diff", "--patch", "--no-ext-diff", "--no-textconv", "--no-renames", "--no-color", "--no-relative", "--src-prefix=a/", "--dst-prefix=b/", "--unified=3", "--inter-hunk-context=0"]
            }
            let arguments = ["-D", "GIT=" + tool.executable.path,
                             "-D", "ROOT=" + checkout.root.path,
                             "-D", "SCRATCH=" + scratch.path,
                             "-p", NativeLocalWorkerGitSandbox.profile,
                             tool.executable.path] + commonArguments + git
            return Invocation(description: self, command: command, arguments: arguments)
        }

        fileprivate func revalidate(command: Command, requiresInitialHead: Bool) throws {
            try tool.revalidate()
            try checkout.validate(initialHead: requiresInitialHead)
            guard try NativeLocalWorkerTaskSnapshot.directoryIdentity(scratch, privateToUser: true) == scratchIdentity,
                  try NativeLocalWorkerGitSandbox.directoryChain(checkout.root) == checkoutChain,
                  try NativeLocalWorkerGitSandbox.directoryChain(scratch) == scratchChain else {
                throw Failure.changedCheckout
            }
        }

        private var commonArguments: [String] {
            var result = ["--no-pager", "--literal-pathspecs", "--no-optional-locks", "--no-lazy-fetch"]
            for setting in ["core.fsmonitor=false", "core.hooksPath=/dev/null", "core.attributesFile=/dev/null",
                            "core.excludesFile=/dev/null", "submodule.recurse=false", "status.submoduleSummary=false",
                            "maintenance.auto=false", "gc.auto=0", "color.ui=false", "core.pager=cat"] {
                result += ["-c", setting]
            }
            return result
        }
    }

    static func prepare(tool: NativeGitToolLocator.Tool,
                        checkout: NativeLocalWorkerPrivateCheckout,
                        scratch: URL) throws -> Description {
        try tool.revalidate()
        // Final evidence is prepared after task-branch creation, which
        // intentionally replaces .git/HEAD. The branch-creation invocation
        // below remains the one path that requires the original HEAD witness.
        try checkout.validate(initialHead: false)
        let scratchIdentity = try NativeLocalWorkerTaskSnapshot.directoryIdentity(scratch, privateToUser: true)
        let checkoutChain = try directoryChain(checkout.root)
        let scratchChain = try directoryChain(scratch)
        guard !checkoutChain.contains(scratchIdentity), !scratchChain.contains(checkout.snapshot.rootIdentity) else {
            throw Failure.overlappingRoots
        }
        return Description(tool: tool, checkout: checkout, scratch: scratch,
                           scratchIdentity: scratchIdentity, checkoutChain: checkoutChain, scratchChain: scratchChain)
    }

    // The app-private snapshot can be writable; the selected source project is
    // not mentioned anywhere in this policy. Direct Git commands do not need a
    // child process, so a helper, shell and `process-fork` remain unavailable.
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
      (subpath (param "ROOT")) (subpath (param "SCRATCH")))
    (allow file-map-executable
      (literal (param "GIT")) (subpath "/usr/lib")
      (subpath "/System/Library") (subpath "/System/Cryptexes")
      (subpath "/System/Volumes/Preboot/Cryptexes") (subpath "/Library/Apple"))
    (allow file-read* file-write-data (literal "/dev/null") (literal "/dev/zero"))
    (allow file-read* (literal "/dev/random") (literal "/dev/urandom"))
    (allow file-read-data file-write-data (subpath "/dev/fd"))
    (allow file-write* (subpath (param "ROOT")) (subpath (param "SCRATCH")))
    (allow sysctl-read)
    (deny network*)
    (deny syscall-unix (syscall-number 82 147 244))
    """#

    static func environment(scratch: URL) -> [String: String] {
        ["PATH": "/usr/bin:/bin", "HOME": scratch.path, "TMPDIR": scratch.path + "/",
         "CFFIXED_USER_HOME": scratch.path, "XDG_CONFIG_HOME": scratch.path, "XDG_CACHE_HOME": scratch.path,
         "LANG": "C", "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
         "GIT_CONFIG_SYSTEM": "/dev/null", "GIT_OPTIONAL_LOCKS": "0", "GIT_NO_LAZY_FETCH": "1",
         "GIT_NO_REPLACE_OBJECTS": "1", "GIT_TERMINAL_PROMPT": "0", "GIT_ATTR_NOSYSTEM": "1"]
    }

    private static func directoryChain(_ url: URL) throws -> [NativeLocalWorkerTaskSnapshot.Identity] {
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        var result: [NativeLocalWorkerTaskSnapshot.Identity] = []
        for component in [""] + Array(url.pathComponents.dropFirst()) {
            if !component.isEmpty { current.appendPathComponent(component, isDirectory: true) }
            result.append(try NativeLocalWorkerTaskSnapshot.directoryIdentity(current, requireCurrentUser: false, requireNoFlags: false))
        }
        return result
    }
}
