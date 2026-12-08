import Darwin
import Foundation

struct NativeSSHLaunch: Sendable {
    let hostID: UUID
    let arguments: [String]
    let agentSocket: String?
    let lifetime: NativeSSHLaunchLifetime
    var persistent: NativeSSHPTYPlan? = nil
}

/// Retained by the original process owner until confirmed settlement, including
/// cancellation and failed cleanup. Views never release a live child's scope.
final class NativeSSHLaunchLifetime: @unchecked Sendable {
    let home: NativeTerminalHome
    private let scopedKey: URL?
    init(home: NativeTerminalHome, scopedKey: URL? = nil) { self.home = home; self.scopedKey = scopedKey }
    deinit {
        scopedKey?.stopAccessingSecurityScopedResource()
        _ = unlinkat(home.descriptor, "known_hosts", 0)
        _ = home.removeIfEmptyAfterSettlement()
    }
}

enum NativeSSHTransport {
    static func environment(agentSocket: String?) -> [String: String] {
        var result = ["PATH": "/usr/bin:/bin", "HOME": "/var/empty", "LANG": "C", "LC_ALL": "C",
                      "TERM": "xterm-256color", "SSH_ASKPASS_REQUIRE": "never"]
        if let agentSocket { result["SSH_AUTH_SOCK"] = agentSocket }
        return result
    }

    static func observe(host: NativeSSHHost, sessionsDirectory: URL? = nil) async throws -> NativeSSHHostKey {
        try host.validate()
        let home = try NativeTerminalHome.create(in: sessionsDirectory ?? NativeSSHPrivateStorage.applicationRoot.appendingPathComponent("Sessions"))
        let lifetime = NativeSSHLaunchLifetime(home: home)
        let capture = try await run(executable: "/usr/bin/ssh-keyscan",
            arguments: ["-T", "5", "-p", String(host.port), "-t", "ed25519,ecdsa,rsa", host.hostname],
            lifetime: lifetime, agentSocket: nil)
        if let key = try parseObservation(capture.stdout, preferredAlgorithm: host.pin?.algorithm) { return key }
        // ssh-keyscan silently drops several network errors. This handshake has
        // every authentication method disabled and supplies readable SSH errors.
        let fallback = try await run(executable: "/usr/bin/ssh",
            arguments: baseArguments(host: host, knownHosts: "/dev/null") + [
                "-o", "IdentityFile=none", "-o", "IdentityAgent=none", "-o", "PubkeyAuthentication=no",
                "-o", "PreferredAuthentications=none", "-T", "--", host.hostname, "true"
            ], lifetime: lifetime, agentSocket: nil)
        throw NativeSSHFailure.classify(stderr: String(decoding: fallback.stderr, as: UTF8.self))
    }

    static func parseObservation(_ data: Data, preferredAlgorithm: String? = nil) throws -> NativeSSHHostKey? {
        guard data.count <= 64 * 1024, let text = String(data: data, encoding: .utf8) else {
            throw NativeSSHFailure.invalidHostKey
        }
        var keys: [NativeSSHHostKey] = []
        for line in text.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 3 else { throw NativeSSHFailure.invalidHostKey }
            let key = NativeSSHHostKey(algorithm: String(fields[1]), key: String(fields[2]))
            try key.validate()
            if let existing = keys.first(where: { $0.algorithm == key.algorithm }), existing != key {
                throw NativeSSHFailure.invalidHostKey
            }
            keys.append(key)
        }
        if let preferredAlgorithm, let match = keys.first(where: { $0.algorithm == preferredAlgorithm }) { return match }
        return keys.first(where: { $0.algorithm == "ssh-ed25519" }) ?? keys.first
    }

    static func test(host: NativeSSHHost, agentSocket: String?, sessionsDirectory: URL? = nil) async throws {
        let launch = try prepareLaunch(host: host, agentSocket: agentSocket, interactive: false, sessionsDirectory: sessionsDirectory)
        let capture = try await run(executable: "/usr/bin/ssh", arguments: launch.arguments,
            lifetime: launch.lifetime, agentSocket: launch.agentSocket)
        guard capture.exitCode == 0, capture.stdout == Data("fusion-ssh-ok\n".utf8) else {
            throw NativeSSHFailure.classify(stderr: String(decoding: capture.stderr, as: UTF8.self))
        }
    }

    static func prepareLaunch(host: NativeSSHHost, agentSocket: String?, interactive: Bool = true,
                              sessionsDirectory: URL? = nil) throws -> NativeSSHLaunch {
        try host.validate()
        guard let pin = host.pin else { throw NativeSSHFailure.hostKeyUnknown }
        let home = try NativeTerminalHome.create(in: sessionsDirectory ?? NativeSSHPrivateStorage.applicationRoot.appendingPathComponent("Sessions"))
        var scopedKey: URL?
        do {
            var authentication = ["-o", "IdentityFile=none", "-o", "CertificateFile=none"]
            var selectedSocket: String?
            switch host.authentication {
            case .agent:
                guard let socket = agentSocket, socket.hasPrefix("/"), socket.utf8.count < 104,
                      !socket.contains("%"), !socket.contains("$"),
                      !socket.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                    throw NativeSSHFailure.agentUnavailable
                }
                var info = stat()
                guard lstat(socket, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid() else {
                    throw NativeSSHFailure.agentUnavailable
                }
                selectedSocket = socket
                authentication += ["-o", "IdentityAgent=" + quotedPath(socket), "-o", "IdentitiesOnly=no"]
            case .keyFile(let bookmark):
                let resolution: ProjectBookmarkResolution
                do { resolution = try SecurityScopedBookmarks().resolve(bookmark) }
                catch { throw NativeSSHFailure.keyUnavailable }
                guard !resolution.isStale else { throw NativeSSHFailure.keyUnavailable }
                try validateKeyURL(resolution.url)
                guard resolution.url.startAccessingSecurityScopedResource() else { throw NativeSSHFailure.keyUnavailable }
                scopedKey = resolution.url
                var info = stat()
                guard lstat(resolution.url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                    throw NativeSSHFailure.keyUnavailable
                }
                authentication += ["-o", "IdentityAgent=none", "-o", "IdentitiesOnly=yes", "-i", resolution.url.path]
            }
            let storage = try NativeSSHPrivateStorage(directory: home.url)
            try storage.write(Data("\(host.knownHostsName) \(pin.algorithm) \(pin.key)\n".utf8), to: "known_hosts")
            let path = home.url.appendingPathComponent("known_hosts").path
            guard !path.contains("%"), !path.contains("$"), !path.contains("\n") else { throw NativeSSHFailure.storageUnavailable }
            var arguments = baseArguments(host: host, knownHosts: path) + authentication
            arguments += ["-o", "HostKeyAlgorithms=" + pin.negotiationAlgorithms, interactive ? "-tt" : "-T", "--", host.hostname]
            if !interactive { arguments += ["printf 'fusion-ssh-ok\\n'"] }
            return NativeSSHLaunch(hostID: host.id, arguments: arguments, agentSocket: selectedSocket,
                lifetime: NativeSSHLaunchLifetime(home: home, scopedKey: scopedKey))
        } catch {
            scopedKey?.stopAccessingSecurityScopedResource()
            _ = unlinkat(home.descriptor, "known_hosts", 0)
            _ = home.removeIfEmptyAfterSettlement()
            throw error
        }
    }

    static func prepareTerminalLaunch(host: NativeSSHHost, agentSocket: String?, paneID: UUID) async throws -> NativeSSHLaunch {
        var launch = try prepareLaunch(host: host, agentSocket: agentSocket)
        let helper = NativeSSHHelper(host: host, agentSocket: agentSocket)
        do {
            let pin = try await helper.pin()
            switch try await helper.status(pin: pin) {
            case .installed:
                launch.persistent = try NativeSSHPTYPlan(host: host, agentSocket: agentSocket, pin: pin, paneID: paneID)
            case .missing, .updateRequired:
                break
            case .mismatch:
                throw NativeSSHHelperError.mismatch
            }
        } catch NativeSSHHelperError.unsupportedArchitecture {
            // The legacy interactive SSH path continues to support non-Linux hosts.
        }
        return launch
    }

    static func validateKeyURL(_ url: URL) throws {
        guard url.isFileURL, url.host == nil || url.host == "", url.query == nil, url.fragment == nil,
              url.path.hasPrefix("/"), url.path.utf8.count <= 2048,
              !url.path.contains("%"), !url.path.contains("$"),
              !url.path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw NativeSSHFailure.keyUnavailable
        }
    }

    static func prepareHelperLaunch(host: NativeSSHHost, agentSocket: String?, command: NativeSSHHelperCommand,
                                    sessionsDirectory: URL? = nil) throws -> NativeSSHLaunch {
        let launch = try prepareLaunch(host: host, agentSocket: agentSocket, interactive: false,
                                       sessionsDirectory: sessionsDirectory)
        return NativeSSHLaunch(hostID: launch.hostID, arguments: Array(launch.arguments.dropLast()) + [command.argument],
                               agentSocket: launch.agentSocket, lifetime: launch.lifetime)
    }

    static func prepareSFTPReadLaunch(host: NativeSSHHost, agentSocket: String?,
                                      sessionsDirectory: URL? = nil) throws -> NativeSSHLaunch {
        let launch = try prepareLaunch(host: host, agentSocket: agentSocket, interactive: false,
                                       sessionsDirectory: sessionsDirectory)
        return NativeSSHLaunch(hostID: launch.hostID,
            arguments: Array(launch.arguments.dropLast(4)) + ["-T", "-s", "--", host.hostname, "sftp"],
            agentSocket: launch.agentSocket, lifetime: launch.lifetime)
    }

    static func runHelperControl(_ launch: NativeSSHLaunch) async throws -> NativeOwnedReadProcess.Capture {
        try await run(executable: "/usr/bin/ssh", arguments: launch.arguments,
                      lifetime: launch.lifetime, agentSocket: launch.agentSocket)
    }

    private static func quotedPath(_ path: String) -> String {
        "\"" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static func baseArguments(host: NativeSSHHost, knownHosts: String) -> [String] {
        ["-F", "/dev/null", "-p", String(host.port), "-l", host.user, "-e", "none",
         "-o", "UserKnownHostsFile=" + quotedPath(knownHosts), "-o", "GlobalKnownHostsFile=/dev/null",
         "-o", "HostKeyAlias=" + host.knownHostsName, "-o", "StrictHostKeyChecking=yes",
         "-o", "UpdateHostKeys=no", "-o", "VerifyHostKeyDNS=no", "-o", "KnownHostsCommand=none",
         "-o", "CheckHostIP=no", "-o", "BatchMode=yes", "-o", "PasswordAuthentication=no",
         "-o", "KbdInteractiveAuthentication=no", "-o", "GSSAPIAuthentication=no",
         "-o", "HostbasedAuthentication=no", "-o", "NumberOfPasswordPrompts=0",
         "-o", "UseKeychain=no", "-o", "AddKeysToAgent=no", "-o", "ForwardAgent=no",
         "-o", "ForwardX11=no", "-o", "ClearAllForwardings=yes", "-o", "ProxyCommand=none",
         "-o", "ProxyJump=none", "-o", "PermitLocalCommand=no", "-o", "LocalCommand=none",
         "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "ControlPersist=no",
         "-o", "CanonicalizeHostname=no", "-o", "ConnectionAttempts=1", "-o", "ConnectTimeout=8",
         "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=1", "-o", "LogLevel=ERROR"]
    }

    private static func run(executable: String, arguments: [String], lifetime: NativeSSHLaunchLifetime,
                            agentSocket: String?) async throws -> NativeOwnedReadProcess.Capture {
        let admission = NativeOwnedReadProcess.Admission(deadline: .now.advanced(by: .seconds(12)))
        return try await withTaskCancellationHandler {
            if Task.isCancelled { admission.cancel() }
            let child: NativeOwnedReadProcess
            do {
                child = try NativeOwnedReadProcess.launch(executable: URL(fileURLWithPath: executable), arguments: arguments,
                    cwdDescriptor: lifetime.home.descriptor, environment: environment(agentSocket: agentSocket), lifetime: lifetime,
                    admission: admission, limits: .init(stdoutBytes: 64 * 1024, stderrBytes: 16 * 1024))
            } catch NativeOwnedReadProcess.LaunchError.cancelled { throw NativeSSHFailure.cancelled }
            catch NativeOwnedReadProcess.LaunchError.timedOut { throw NativeSSHFailure.timeout }
            catch { throw NativeSSHFailure.unreachable }
            switch await child.result() {
            case .incomplete:
                await waitForSettlement(child)
                throw NativeSSHFailure.cleanupIncomplete
            case .settled(let capture):
                if capture.snapshot.termination == .cancelled { throw NativeSSHFailure.cancelled }
                if capture.snapshot.termination == .timedOut { throw NativeSSHFailure.timeout }
                guard capture.snapshot.termination == .exited, capture.snapshot.stdoutEOF, capture.snapshot.stderrEOF,
                      capture.snapshot.readersClosed, capture.snapshot.process == .confirmed else { throw NativeSSHFailure.disconnected }
                return capture
            }
        } onCancel: { admission.cancel() }
    }

    static func waitForSettlement(_ child: NativeOwnedReadProcess) async {
        while child.snapshot.cleanup != .settled {
            // Cancellation closes admission; it must not abandon an owned
            // process or turn this cleanup wait into a cancelled-task spin.
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { continuation.resume() }
            }
        }
    }
}
