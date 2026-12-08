import Darwin
import Foundation
import Security

/// Uses Docker Desktop's signed binaries only. No PATH search, user plugins, or
/// credential configuration can select the client or Compose implementation.
enum NativeAgentDockerExecutable {
    static let composePath = "/Applications/Docker.app/Contents/Resources/cli-plugins/docker-compose"

    static func verify(_ path: String) throws {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard url.path.hasPrefix("/Applications/Docker.app/Contents/Resources/") else {
            throw NativeAgentDockerActionFailure.unavailable
        }
        var before = stat(), after = stat()
        guard lstat(url.path, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_mode & 0o022 == 0, before.st_mode & 0o111 != 0 else {
            throw NativeAgentDockerActionFailure.unavailable
        }
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let rule = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"9BNSXJN65R\""
        guard SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(), &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, SecCSFlags(), &requirement) == errSecSuccess,
              let requirement,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), requirement) == errSecSuccess,
              lstat(url.path, &after) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino, before.st_gen == after.st_gen,
              before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
            throw NativeAgentDockerActionFailure.unavailable
        }
    }

    static func prepareConfiguration(home: URL, configuration: NativeAgentDockerExecutionConfiguration,
                                     needsCompose: Bool) throws {
        var document: [String: Any] = ["auths": ["fusion.invalid": [String: String]()]]
        if !configuration.isTesting {
            try verify(configuration.executablePath)
            if needsCompose {
                try verify(composePath)
                let plugins = home.appendingPathComponent("cli-plugins", isDirectory: true)
                try FileManager.default.createDirectory(at: plugins, withIntermediateDirectories: false,
                                                         attributes: [.posixPermissions: 0o700])
                try FileManager.default.createSymbolicLink(at: plugins.appendingPathComponent("docker-compose"),
                    withDestinationURL: URL(fileURLWithPath: composePath))
                document["cliPluginsExtraDirs"] = [plugins.path]
            }
        }
        try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys])
            .write(to: home.appendingPathComponent("config.json"), options: .withoutOverwriting)
    }
}
