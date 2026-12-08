import CryptoKit
import Foundation
@testable import FusionMac

/// Keeps opt-in 2.1.133 compatibility tests bound to their original executable.
enum NativeClaudeLegacyPinnedFixture {
    static let version = "2.1.133"
    static let executable = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".local/share/claude/versions/2.1.133")
    static let expectedSHA256 = "d38f34444911c86c73f32beb82821008b26be889fa0d0caf7085580cf5737e14"

    static func prepare(stateRoot: URL) throws -> NativeClaudeAccountLaunch {
        guard executable.resolvingSymlinksInPath() == executable else { throw NativeClaudeAccountError.unsupportedVersion }
        guard FileManager.default.fileExists(atPath: executable.path) else { throw NativeClaudeAccountError.missingCLI }
        let file = try FileHandle(forReadingFrom: executable)
        defer { try? file.close() }
        var hash = SHA256()
        while let bytes = try file.read(upToCount: 1024 * 1024), !bytes.isEmpty { hash.update(data: bytes) }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == expectedSHA256 else {
            throw NativeClaudeAccountError.unsupportedVersion
        }
        let base = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: stateRoot)
        return NativeClaudeAccountLaunch(directory: base.directory, environment: base.environment,
            prefixArguments: ["-D", "RUNTIME=" + stateRoot.path, "-D", "EXECUTABLE=" + executable.path,
                              "-p", NativeClaudeAccountLaunch.profile, executable.path],
            lease: base.lease, protocolProfile: .pinned2_1_133)
    }
}
