import CryptoKit
import Foundation

enum NativeSSHAuthentication: Codable, Equatable, Sendable {
    case agent
    case keyFile(bookmark: Data)
}

struct NativeSSHHost: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var hostname: String
    var port: Int
    var user: String
    var authentication: NativeSSHAuthentication
    var pin: NativeSSHHostKey?
    var lastCheck: NativeSSHCheckResult?

    func validate() throws {
#if FUSION_SSH_RECONNECT_QA_PROFILE
        guard hostname == "127.0.0.1", port == NativeQAProfile.configuration.sshFixturePort,
              case .keyFile = authentication else { throw NativeSSHFailure.invalidHost }
#endif
        let hostCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-:")
        let userCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.count <= 120,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !hostname.isEmpty, hostname.utf8.count <= 253, !hostname.hasPrefix("-"),
              hostname.unicodeScalars.allSatisfy({ hostCharacters.contains($0) }),
              (1...65535).contains(port), !user.isEmpty, user.count <= 128, !user.hasPrefix("-"),
              user.unicodeScalars.allSatisfy({ userCharacters.contains($0) }) else { throw NativeSSHFailure.invalidHost }
        if case .keyFile(let bookmark) = authentication {
            guard !bookmark.isEmpty, bookmark.count <= 64 * 1024 else { throw NativeSSHFailure.keyUnavailable }
        }
        try pin?.validate()
    }
    var knownHostsName: String { "fusion-" + id.uuidString.lowercased() }

    func matchesEnrollment(_ other: Self?) -> Bool {
        guard var other else { return false }
        other.lastCheck = lastCheck
        return self == other
    }
}

struct NativeSSHHostKey: Codable, Equatable, Sendable {
    let algorithm: String
    let key: String
    var fingerprint: String {
        guard let data = Data(base64Encoded: key) else { return "Invalid key" }
        return "SHA256:" + Data(SHA256.hash(data: data)).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }
    func validate() throws {
        guard ["ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "ssh-rsa"].contains(algorithm),
              let blob = Data(base64Encoded: key), blob.count >= 8, blob.count <= 16 * 1024 else {
            throw NativeSSHFailure.invalidHostKey
        }
        let length = blob.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard length == algorithm.utf8.count, blob.count > Int(length) + 4,
              String(data: blob.dropFirst(4).prefix(Int(length)), encoding: .utf8) == algorithm else {
            throw NativeSSHFailure.invalidHostKey
        }
    }
    var negotiationAlgorithms: String { algorithm == "ssh-rsa" ? "rsa-sha2-512,rsa-sha2-256" : algorithm }
}

enum NativeSSHCheckResult: Codable, Equatable, Sendable {
    case succeeded
    case failed(NativeSSHFailure)

    var summary: String {
        switch self {
        case .succeeded: "Connection test succeeded."
        case .failed(let failure): failure.localizedDescription
        }
    }
}

enum NativeSSHFailure: String, Error, LocalizedError, Codable, Equatable, Sendable {
    case unreachable, refused, timeout, hostKeyUnknown, hostKeyChanged, authFailed, agentUnavailable
    case invalidHost, invalidHostKey, keyUnavailable, storageUnavailable, cancelled, cleanupIncomplete, disconnected, enrollmentChanged

    var errorDescription: String? {
        switch self {
        case .unreachable: "The SSH host is unreachable. Check its address and network."
        case .refused: "The SSH host refused the connection. Check its port and SSH service."
        case .timeout: "The SSH connection timed out."
        case .hostKeyUnknown: "This host key has not been trusted. Review its fingerprint first."
        case .hostKeyChanged: "The SSH host key changed. Authentication was refused. Verify the new fingerprint before replacing the pin."
        case .authFailed: "SSH authentication failed. Check the selected key and remote user."
        case .agentUnavailable: "The selected SSH agent is unavailable or has no usable identity."
        case .invalidHost: "Enter a name, valid hostname or IP address, port 1–65535, and SSH user."
        case .invalidHostKey: "The host did not provide a supported SSH host key."
        case .keyUnavailable: "The selected key is unavailable. Select it again. Key paths containing %, $, newlines, or control characters are unsupported."
        case .storageUnavailable: "Fusion could not safely read or save its private SSH host records."
        case .cancelled: "The SSH operation was cancelled."
        case .cleanupIncomplete: "The SSH process is still stopping. Wait before trying again."
        case .disconnected: "The SSH transport disconnected. Reconnect when the host is available."
        case .enrollmentChanged: "This SSH enrollment changed. Select the host and try again."
        }
    }

    static func classify(stderr: String) -> Self {
        let value = stderr.lowercased()
        if value.contains("remote host identification has changed") || value.contains("host key for") && value.contains("has changed") { return .hostKeyChanged }
        if value.contains("no matching host key type") { return .hostKeyChanged }
        if value.contains("host key verification failed") { return .hostKeyUnknown }
        if value.contains("connection refused") { return .refused }
        if value.contains("timed out") || value.contains("timeout") { return .timeout }
        if value.contains("could not resolve hostname") || value.contains("no route to host") || value.contains("network is unreachable") { return .unreachable }
        if value.contains("communication with agent failed") || value.contains("agent contains no identities") { return .agentUnavailable }
        if value.contains("permission denied") || value.contains("authentication failed") || value.contains("load key") { return .authFailed }
        return .disconnected
    }
}
