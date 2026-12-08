import Foundation

/// Compose's parser runs before any daemon operation. Its file reads are
/// confined independently of what an untrusted YAML include/extends requests.
/// Unsupported Seatbelt/Compose versions fail closed; no unsandboxed fallback.
enum NativeAgentDockerNormalizationSandbox {
    static func arguments(executablePath: String, workspace: URL, scratch: URL,
                          deniedPaths: [String], dockerArguments: [String]) throws -> [String] {
        // The protected-path adapter emits both ordinary and APFS Data-volume
        // spellings. Encode each pair once so the actual protected-root set
        // stays within the shared transport's bounded argv admission.
        let dataPrefix = "/System/Volumes/Data"
        let spellings = Set(deniedPaths)
        let parameters = spellings.filter { path in
            !(path.hasPrefix(dataPrefix + "/") && spellings.contains(String(path.dropFirst(dataPrefix.count))))
        }.sorted()
        let denials = parameters.enumerated().map { index, path in
            let original = "(subpath (param \"PROTECTED_\(index)\"))"
            let alias = spellings.contains(dataPrefix + path)
                ? " (subpath (string-append \"/System/Volumes/Data\" (param \"PROTECTED_\(index)\")))" : ""
            return "(deny file-read* file-write* " + original + alias + ")"
        }.joined(separator: "\n")
        let profile = #"""
        (version 1)
        (deny default)
        (allow process-exec process-fork)
        (deny process-exec (file-mode #o4000) (file-mode #o2000))
        (deny file-write-setugid file-link)
        (allow file-read-metadata)
        (allow file-read* file-map-executable
          (literal "/") (subpath "/bin") (subpath "/usr/bin")
          (subpath "/usr/lib") (subpath "/usr/share")
          (subpath "/System/Library") (subpath "/System/Cryptexes")
          (subpath "/System/Volumes/Preboot/Cryptexes") (subpath "/Library/Apple")
          (subpath "/Applications/Docker.app/Contents")
          (literal (param "DOCKER_EXEC"))
          (subpath (param "WORKSPACE")) (subpath (param "SCRATCH")))
        (allow file-write* (subpath (param "SCRATCH")))
        (allow file-read* file-write-data (literal "/dev/null") (literal "/dev/zero"))
        (allow file-read* (literal "/dev/random") (literal "/dev/urandom"))
        (allow file-read-data file-write-data (subpath "/dev/fd"))
        (allow sysctl-read)
        (deny network*)
        (deny syscall-unix (syscall-number 82 147 244))
        (deny file-read* file-write* (regex #"/[.]([gG][iI][tT]|[sS][sS][hH]|[aA][wW][sS]|[cC][oO][dD][eE][xX]|[cC][lL][aA][uU][dD][eE]|[dD][oO][cC][kK][eE][rR])(/|$)"))
        """# + "\n" + denials
        let profileURL = scratch.appendingPathComponent("compose-normalization.sb")
        try Data(profile.utf8).write(to: profileURL, options: .withoutOverwriting)
        return ["-D", "DOCKER_EXEC=" + executablePath, "-D", "WORKSPACE=" + workspace.path,
                "-D", "SCRATCH=" + scratch.path]
            + parameters.enumerated().flatMap { ["-D", "PROTECTED_\($0.offset)=" + $0.element] }
            + ["-f", profileURL.path, executablePath] + dockerArguments
    }
}
