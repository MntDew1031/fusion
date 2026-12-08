import Foundation

enum NativeGitWorktreeSandbox {
    enum Command {
        case checkBranch(String), list, create(branch: String), inspect, remove
    }

    /// No shell, hooks, credential helper, network, or arbitrary child binary.
    /// Git's worktree commands spawn only the same verified Git executable.
    static func arguments(tool: NativeGitToolLocator.Tool, repository: URL, scratch: URL,
                          destination: NativeGitWorktreeDestinationGrant, command: Command) throws -> [String] {
        _ = try NativeGitReadSandbox.prepare(tool: tool, repository: repository, scratch: scratch)
        try destination.requireDisjoint(from: repository)
        let git: [String]
        let writes: Bool
        switch command {
        case .checkBranch(let branch):
            guard !branch.isEmpty, branch.utf8.count <= 1024, !branch.hasPrefix("-"),
                  !branch.utf8.contains(0), !branch.contains("@{") else {
                throw NativeGitWorktreeSnapshot.Failure.malformed
            }
            git = ["check-ref-format", "--branch", branch]; writes = false
        case .list: git = ["worktree", "list", "--porcelain", "-z"]; writes = false
        case .create(let branch):
            git = ["worktree", "add", "--quiet", "-b", branch, "--", destination.url.path, "HEAD"]; writes = true
        case .inspect:
            // The exact selected worktree is separately bound to the main
            // registry before this command. Ignored files also block removal.
            git = ["-C", destination.url.path, "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignored", "--ignore-submodules=none"]
            writes = false
        case .remove: git = ["worktree", "remove", "--", destination.url.path]; writes = true
        }
        let grants = writes ? """
        (allow process-fork)
        (allow file-write* (subpath (param "DEST")))
        (allow file-write* (literal (param "DEST")))
        (allow file-write* (subpath (param "ADMIN")))
        (allow file-write* (subpath (param "REFS")))
        (allow file-write* (subpath (param "LOGS")))
        """ : ""
        // Child Git needs PATH resolution, but only this exact executable can exec.
        let base = NativeGitReadSandbox.profile + "\n(allow file-read* (subpath (param \"DEST\")))\n" + grants
        let common: [String]
        if case .inspect = command {
            common = ["--no-pager", "--literal-pathspecs", "--no-optional-locks", "--no-lazy-fetch",
                      "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
                      "-c", "core.attributesFile=/dev/null", "-c", "core.excludesFile=/dev/null",
                      "-c", "submodule.recurse=false", "-c", "maintenance.auto=false", "-c", "gc.auto=0"]
        } else { common = NativeGitReadSandbox.commonArguments(repository: repository) }
        return ["-D", "GIT=" + tool.executable.path, "-D", "REPO=" + repository.path,
                "-D", "SCRATCH=" + scratch.path, "-D", "DEST=" + destination.url.path,
                "-D", "ADMIN=" + repository.appendingPathComponent(".git/worktrees").path,
                "-D", "REFS=" + repository.appendingPathComponent(".git/refs").path,
                "-D", "LOGS=" + repository.appendingPathComponent(".git/logs").path,
                "-p", base, tool.executable.path] + common +
                ["-c", "core.trustctime=true", "-c", "core.checkstat=default", "-c", "core.ignorestat=false"] + git
    }

    static func environment(tool: NativeGitToolLocator.Tool, scratch: URL) -> [String: String] {
        var environment = NativeGitReadSandbox.environment(scratch: scratch)
        environment["PATH"] = tool.executable.deletingLastPathComponent().path
        environment["GIT_EXEC_PATH"] = tool.executable.deletingLastPathComponent().path
        return environment
    }
}
