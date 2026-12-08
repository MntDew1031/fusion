import Foundation

/// Isolated hook execution only. This description never grants live writes.
enum NativeGitCommitSandbox {
    // Hooks inherit one contained group. Fork/exec is permitted; group/session
    // escape and posix_spawn (which can set a new group atomically) remain denied.
    static let profile = #"""
    (version 1)
    (deny default)
    (allow process-fork)
    (allow process-exec
      (literal (param "GIT")) (subpath "/bin") (subpath "/usr/bin")
      (subpath (param "REPO")) (subpath (param "SCRATCH")))
    (deny process-exec (file-mode #o4000) (file-mode #o2000))
    (deny file-write-setugid file-link)
    (allow file-read-metadata)
    (allow file-read* file-map-executable
      (literal "/") (literal (param "GIT"))
      (subpath "/bin") (subpath "/usr/bin") (subpath "/usr/lib") (subpath "/usr/share")
      (subpath "/System/Library") (subpath "/System/Cryptexes")
      (subpath "/System/Volumes/Preboot/Cryptexes") (subpath "/Library/Apple")
      (subpath (param "REPO")) (subpath (param "SCRATCH")))
    (allow file-read* file-write-data (literal "/dev/null") (literal "/dev/zero"))
    (allow file-read* (literal "/dev/random") (literal "/dev/urandom"))
    (allow file-read-data file-write-data (subpath "/dev/fd"))
    (allow file-write* (subpath (param "SCRATCH")))
    (allow sysctl-read)
    (deny network*)
    (deny syscall-unix (syscall-number 82 147 244))
    """#

    enum Publication { case object, reference }

    /// Trusted Git plumbing only, with no hook or arbitrary command execution.
    /// Reference hooks already ran in the same-branch isolated commit.
    static func publicationArguments(tool: NativeGitToolLocator.Tool, repository: URL,
                                     scratch: URL, kind: Publication,
                                     gitArguments: [String], layout: NativeGitRepositoryLayout? = nil) throws -> [String] {
        _ = try NativeGitReadSandbox.prepare(tool: tool, repository: repository, scratch: scratch, layout: layout)
        let gitDirectory = layout?.gitDirectory ?? repository.appendingPathComponent(".git")
        let commonDirectory = layout?.commonDirectory ?? gitDirectory
        let paths = kind == .object ? [commonDirectory.appendingPathComponent("objects")] :
            [commonDirectory.appendingPathComponent("refs"),
             commonDirectory.appendingPathComponent(layout?.isLinked == true ? "logs/refs" : "logs")]
        var parameters = paths.enumerated().flatMap { ["-D", "WRITE_\($0.offset)=" + $0.element.path] }
        var grants = paths.indices.map { "(allow file-write* (subpath (param \"WRITE_\($0)\")))" }.joined(separator: "\n")
        if kind == .reference {
            parameters += ["-D", "HEAD_LOCK=" + gitDirectory.appendingPathComponent("HEAD.lock").path]
            grants += "\n(allow file-write* (literal (param \"HEAD_LOCK\")))"
            if layout?.isLinked == true {
                parameters += ["-D", "COMMON_LOGS=" + commonDirectory.appendingPathComponent("logs").path,
                               "-D", "HEAD_LOG=" + gitDirectory.appendingPathComponent("logs/HEAD").path,
                               "-D", "HEAD_LOG_LOCK=" + gitDirectory.appendingPathComponent("logs/HEAD.lock").path]
                grants += "\n(allow file-write-create (literal (param \"COMMON_LOGS\")))"
                grants += "\n(allow file-write* (literal (param \"HEAD_LOG\")) (literal (param \"HEAD_LOG_LOCK\")))"
            }
        }
        var readPolicy = NativeGitReadSandbox.profile
        var readParameters: [String] = []
        if let layout, layout.isLinked {
            let linked = NativeGitReadSandbox.linkedReadGrants(layout: layout)
            readParameters = linked.parameters; readPolicy += linked.policy
        }
        return ["-D", "GIT=" + tool.executable.path, "-D", "REPO=" + repository.path,
                "-D", "SCRATCH=" + scratch.path] + readParameters + parameters +
            ["-p", readPolicy + "\n" + grants, tool.executable.path] +
            NativeGitReadSandbox.commonArguments(repository: repository, layout: layout) + gitArguments
    }

    static func arguments(tool: NativeGitToolLocator.Tool, repository: URL, scratch: URL,
                          gitArguments: [String], layout: NativeGitRepositoryLayout? = nil) throws -> [String] {
        _ = try NativeGitReadSandbox.prepare(tool: tool, repository: repository, scratch: scratch, layout: layout)
        var parameters: [String] = []
        var policy = profile
        if let layout, layout.isLinked {
            let linked = NativeGitReadSandbox.linkedReadGrants(layout: layout)
            parameters = linked.parameters + ["-D", "COMMON_HOOKS=" + layout.commonDirectory.appendingPathComponent("hooks").path]
            policy += linked.policy + "\n(allow file-read* file-map-executable process-exec (subpath (param \"COMMON_HOOKS\")))"
        }
        return ["-D", "GIT=" + tool.executable.path, "-D", "REPO=" + repository.path,
                "-D", "SCRATCH=" + scratch.path] + parameters + ["-p", policy, tool.executable.path] + gitArguments
    }
}
