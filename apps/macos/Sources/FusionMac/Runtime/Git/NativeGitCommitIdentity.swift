import Darwin
import Foundation

enum NativeGitCommitIdentity {
    enum Refusal: Error {
        case configuration, identity, signing, hooks, template, signingProgram

        var message: String {
            switch self {
            case .configuration: "Git could not safely read the identity configuration."
            case .identity: "Git could not resolve a commit identity. Configure user.name and user.email."
            case .signing: "Commit requires signing because commit.gpgsign is enabled."
            case .hooks: "Commit uses the repository hooks directory. core.hooksPath selects a custom location."
            case .template: "Commit templates are unsupported. commit.template is set."
            case .signingProgram: "Custom signing programs are unsupported. gpg.program is set."
            }
        }
    }

    enum Query {
        case policy, hookPath, author, committer

        var arguments: [String] {
            switch self {
            case .policy:
                ["config", "--null", "--get-regexp", #"^(core\.hookspath|commit\.gpgsign|commit\.template|gpg\.program)$"#]
            case .hookPath: ["config", "--name-only", "--get-regexp", #"^core\.hookspath$"#]
            case .author: ["var", "GIT_AUTHOR_IDENT"]
            case .committer: ["var", "GIT_COMMITTER_IDENT"]
            }
        }
    }

    static func launch(_ query: Query, tool: NativeGitToolLocator.Tool, repository: URL,
                       scratch: URL, home: URL, layout: NativeGitRepositoryLayout? = nil) throws -> (arguments: [String], environment: [String: String]) {
        try NativeGitReadSandbox.prepare(tool: tool, repository: repository, scratch: scratch, layout: layout).revalidate()
        try NativeGitReadSandbox.validateCanonicalPath(home)
        let configHome = home.appendingPathComponent(".config", isDirectory: true)
        let paths = [home.appendingPathComponent(".gitconfig"),
                     configHome.appendingPathComponent("git/config")]
        for url in paths {
            var info = stat()
            if lstat(url.path, &info) == 0 {
                try NativeGitReadSandbox.validateCanonicalPath(url)
                guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                      info.st_size <= 1_048_576 else { throw Refusal.configuration }
            } else if errno != ENOENT {
                throw Refusal.configuration
            }
        }
        var sandbox = NativeGitReadSandbox.profile + "\n" + #"""
        (allow file-read* (literal (param "GLOBAL_CONFIG")) (literal (param "XDG_GIT_CONFIG")))
        """#
        var linkedParameters: [String] = []
        if let layout, layout.isLinked {
            let linked = NativeGitReadSandbox.linkedReadGrants(layout: layout)
            linkedParameters = linked.parameters; sandbox += linked.policy
        }
        let arguments = ["-D", "GIT=" + tool.executable.path, "-D", "REPO=" + repository.path,
                         "-D", "SCRATCH=" + scratch.path, "-D", "GLOBAL_CONFIG=" + paths[0].path,
                         "-D", "XDG_GIT_CONFIG=" + paths[1].path] + linkedParameters + ["-p", sandbox, tool.executable.path,
                         "--git-dir=" + (layout?.gitDirectory ?? repository.appendingPathComponent(".git")).path,
                         "--work-tree=" + repository.path, "--no-pager", "--no-optional-locks",
                         "-c", "user.useConfigOnly=true"] + query.arguments
        var environment = NativeGitReadSandbox.environment(scratch: scratch, layout: layout)
        environment.removeValue(forKey: "GIT_CONFIG_GLOBAL")
        environment["HOME"] = home.path
        environment["XDG_CONFIG_HOME"] = configHome.path
        return (arguments, environment)
    }

    static func validatePolicy(_ bytes: Data) throws {
        guard bytes.isEmpty || bytes.last == 0 else { throw Refusal.configuration }
        var signing = false
        for entry in bytes.split(separator: 0) {
            let fields = entry.split(separator: 10, maxSplits: 1, omittingEmptySubsequences: false)
            switch String(decoding: fields[0], as: UTF8.self) {
            case "core.hookspath": throw Refusal.hooks
            case "commit.template": throw Refusal.template
            case "gpg.program": throw Refusal.signingProgram
            case "commit.gpgsign":
                signing = fields.count == 1 || !["false", "no", "off", "0", ""]
                    .contains(String(decoding: fields[1], as: UTF8.self).lowercased())
            default: throw Refusal.configuration
            }
        }
        if signing { throw Refusal.signing }
    }

    static func identity(_ bytes: Data, kind: String) throws -> [String: String] {
        guard bytes.count <= 16_384, bytes.last == 10,
              let line = String(data: bytes.dropLast(), encoding: .utf8),
              !line.contains("\n"), !line.contains("\r"), !line.utf8.contains(0),
              let end = line.lastIndex(of: ">"),
              let start = line[..<end].range(of: " <", options: .backwards),
              start.lowerBound != line.startIndex, start.upperBound != end,
              line[line.index(after: end)...].first == " " else { throw Refusal.identity }
        return ["GIT_\(kind)_NAME": String(line[..<start.lowerBound]),
                "GIT_\(kind)_EMAIL": String(line[start.upperBound..<end])]
    }
}
