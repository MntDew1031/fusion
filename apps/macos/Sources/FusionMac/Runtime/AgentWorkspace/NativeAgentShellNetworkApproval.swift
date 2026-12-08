import Foundation

/// Classifies a request for one network-enabled project command. Only a small,
/// literal grammar can earn automatic approval. All other admitted requests
/// show the exact shell text before the worker gets a network profile.
struct NativeAgentShellNetworkApproval: Equatable, Sendable {
    let reason: String
    let allowsAutomaticApproval: Bool

    private static let registryHosts: Set<String> = [
        "registry.npmjs.org", "pypi.org", "files.pythonhosted.org",
        "crates.io", "static.crates.io", "proxy.golang.org", "rubygems.org",
    ]
    private static let networkPrograms: Set<Substring> = ["curl", "wget", "ssh", "scp", "sftp"]
    private static let packagePrograms: Set<Substring> = ["npm", "pnpm", "yarn", "pip", "pip3", "gem", "cargo"]
    private static let packageOperations: Set<Substring> = ["install", "add", "fetch", "download", "update", "ci"]
    private static let remoteGitOperations: Set<Substring> = ["clone", "fetch", "pull", "push", "ls-remote"]
    private static let wheelInstallPrefix = [
        "python3", "-I", "-m", "pip", "--isolated", "install", "--index-url", "https://pypi.org/simple",
        "--only-binary=:all:", "--no-deps", "--no-cache-dir", "--disable-pip-version-check", "--target",
    ]

    static func prepare(command: String, workingDirectory: String, explicitlyRequested: Bool,
                        literalHTTP: NativeAgentCommandNetworkRequest?) -> Self? {
        let words = command.split(whereSeparator: \.isWhitespace)
        let ordinaryDirectory = workingDirectory == "." ||
            !NativeAgentApprovalMode.requiresScopedMutationReview(paths: [workingDirectory])
        if let literalHTTP, ordinaryDirectory {
            if isRegistryFetch(literalHTTP) {
                return .init(reason: "This command only fetches from a known HTTPS package registry.",
                             allowsAutomaticApproval: true)
            }
            if explicitlyRequested, !literalHTTP.needsExplicitReview {
                return .init(reason: literalHTTP.riskReason, allowsAutomaticApproval: true)
            }
        }
        if ordinaryDirectory, isPinnedWheelInstall(words, command: command) {
            return .init(reason: "This command installs one pinned wheel from PyPI with dependencies disabled into a project folder.",
                         allowsAutomaticApproval: true)
        }
        // A literal request can still use the narrower native HTTP worker.
        if !explicitlyRequested, literalHTTP != nil { return nil }
        guard explicitlyRequested || looksLikeNetworkProgram(words) else { return nil }
        return .init(reason: "This shell command can contact destinations or have effects beyond the automatic approval rules.",
                     allowsAutomaticApproval: false)
    }

    private static func isRegistryFetch(_ request: NativeAgentCommandNetworkRequest) -> Bool {
        guard let url = URLComponents(url: request.url, resolvingAgainstBaseURL: false),
              url.scheme == "https", url.port == nil || url.port == 443, let host = url.host,
              url.percentEncodedPath.utf8.allSatisfy({
                  isASCIIAlphanumeric($0) || [37, 43, 45, 46, 47, 64, 95, 126].contains($0)
              }) else { return false }
        return registryHosts.contains(host)
    }

    private static func looksLikeNetworkProgram(_ words: [Substring]) -> Bool {
        guard let program = words.first?.split(separator: "/").last else { return false }
        if networkPrograms.contains(program) { return true }
        guard words.count > 1 else { return false }
        if program == "git" { return remoteGitOperations.contains(words[1]) }
        return packagePrograms.contains(program) && packageOperations.contains(words[1])
    }

    private static func isPinnedWheelInstall(_ words: [Substring], command: String) -> Bool {
        guard words.count == wheelInstallPrefix.count + 2,
              zip(words, wheelInstallPrefix).allSatisfy({ $0.0 == $0.1 }),
              !command.contains(where: \.isNewline) else { return false }
        let target = String(words[wheelInstallPrefix.count])
        guard NativeWorkspaceToolLimits.validPath(target),
              !NativeAgentApprovalMode.requiresScopedMutationReview(paths: [target]),
              target.utf8.allSatisfy({ isASCIIAlphanumeric($0) || [45, 46, 47, 95].contains($0) }),
              !target.hasPrefix("-"), let requirement = words.last,
              let pin = requirement.range(of: "==") else { return false }
        let name = requirement[..<pin.lowerBound]
        let version = requirement[pin.upperBound...]
        guard let first = name.utf8.first, isASCIIAlphanumeric(first),
              let firstVersion = version.utf8.first, (48...57).contains(firstVersion) else { return false }
        return name.utf8.allSatisfy { isASCIIAlphanumeric($0) || [45, 46, 95].contains($0) } &&
            version.utf8.allSatisfy { isASCIIAlphanumeric($0) || [43, 45, 46, 95].contains($0) }
    }

    private static func isASCIIAlphanumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }
}
