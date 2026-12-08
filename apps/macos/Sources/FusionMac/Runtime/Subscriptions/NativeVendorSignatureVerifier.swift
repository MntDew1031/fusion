import Darwin
import Foundation
import os
import Security

/// Native platform trust; injected evaluators exist only in test builds.
final class NativeVendorSignatureVerifier {
    enum ExecutionError: Error, Equatable { case mainThread }
    enum Phase: Equatable { case signature, notarizationOffline, notarizationOnline }
    typealias Architectures = [(cpu: UInt32, subtype: UInt32, executable: Bool)]
    typealias Evaluator = (URL, String, Architectures, Phase) -> OSStatus
    private let evaluate: Evaluator
    private let now: () -> ContinuousClock.Instant
    private struct Key: Hashable { let team: String; let digest: String }
    private let lock = NSLock()
    private var verified: [Key: ContinuousClock.Instant] = [:]

    init() {
        now = { .now }
        evaluate = Self.platformEvaluate
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    init(now: @escaping () -> ContinuousClock.Instant = { .now }, evaluate: @escaping Evaluator) {
        self.now = now
        self.evaluate = evaluate
    }
#endif

    func verify(_ executable: URL, team: String) throws -> Bool {
        guard !Thread.isMainThread else { throw ExecutionError.mainThread }
        return try lock.withLock { try verifyLocked(executable, team: team) }
    }

    private func verifyLocked(_ executable: URL, team: String) throws -> Bool {
        assert(!Thread.isMainThread, "Vendor signature verification must remain off the main thread")
        typealias Reason = NativeVendorPrograms.VerificationReason
        guard team == "2DC432GLL2" || team == "Q6L2SF6YDW",
              let identity = NativeVendorPrograms.FileIdentity(executable, requiresExecutable: false),
              identity.size >= 0, identity.size <= 512 * 1024 * 1024 else { throw Reason.signatureRejected }
        let parentURL = executable.deletingLastPathComponent()
        let parents = try Self.openDirectoryChain(parentURL)
        let parentMetadata = try parents.map { try $0.metadata() }
        let file = try AgentWorkspaceDescriptor(openat(parents[parents.count - 1].value, executable.lastPathComponent,
            O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK))
        guard NativeVendorPrograms.FileIdentity(file) == identity,
              let architectures = try NativeVendorPackage.machArchitectures(file) else { throw Reason.signatureRejected }
        func digest() throws -> String {
            guard lseek(file.value, 0, SEEK_SET) == 0 else { throw Reason.contentChanged }
            return try NativeVendorPackage.digest(of: file, count: Int(identity.size))
        }
        let before = try digest()
        let key = Key(team: team, digest: before)
        guard evaluate(executable, team, architectures, .signature) == errSecSuccess else {
            verified.removeValue(forKey: key)
            throw Reason.signatureRejected
        }
        let offline = evaluate(executable, team, architectures, .notarizationOffline)
        var reusedCachedResult = false
        if offline != errSecSuccess {
            // Only missing notarization evidence may use a previous exact-byte result.
            guard offline == errSecCSReqFailed, team == "2DC432GLL2" else {
                verified.removeValue(forKey: key)
                throw Reason.signatureRejected
            }
            if let expires = verified[key], now() < expires {
                reusedCachedResult = true
            } else {
                let online = evaluate(executable, team, architectures, .notarizationOnline)
                guard online == errSecSuccess else {
                    verified.removeValue(forKey: key)
                    throw online == errSecCSReqFailed ? Reason.notarizationUnavailable : Reason.signatureRejected
                }
            }
        }
        // Security evaluates the path. Keep the opened ancestry and reject
        // changed directories, including changes restored before validation.
        guard try digest() == before, NativeVendorPrograms.FileIdentity(file) == identity,
              NativeVendorPrograms.FileIdentity(executable, requiresExecutable: false) == identity,
              (try? Self.openDirectoryChain(parentURL).map { try $0.metadata() }) == parentMetadata,
              (try? parents.map { try $0.metadata() }) == parentMetadata else {
            verified.removeValue(forKey: key)
            throw Reason.contentChanged
        }
        // Cache hits never extend the lifetime of platform verification.
        if team == "2DC432GLL2", !reusedCachedResult {
            if verified.count >= 4096 { verified.removeAll(keepingCapacity: true) }
            verified[key] = now().advanced(by: .seconds(24 * 60 * 60))
        }
        return true
    }

    private static func openDirectoryChain(_ url: URL) throws -> [AgentWorkspaceDescriptor] {
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        var current = try AgentWorkspaceDescriptor(Darwin.open("/", flags))
        var directories = [current]
        for component in url.pathComponents.dropFirst() {
            current = try AgentWorkspaceDescriptor(openat(current.value, component, flags))
            directories.append(current)
        }
        return directories
    }

    static let offlineFlags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | (1 << 29))

    private static func forceAppleNotarizationCheck(_ executable: URL, requirement: String) -> Bool {
        guard let cwd = try? AgentWorkspaceRoot.openAbsoluteDirectory("/") else { return false }
        let admission = NativeOwnedReadProcess.Admission(deadline: .now.advanced(by: .seconds(8)))
        let limits = NativeOwnedReadProcess.Limits(stdoutBytes: 4096, stderrBytes: 4096, cleanupTimeout: .seconds(5))
        guard let child = try? NativeOwnedReadProcess.launch(
            executable: URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: ["--verify", "--strict", "--all-architectures", "--check-notarization",
                        "-R", "=" + requirement, "--", executable.path],
            cwdDescriptor: cwd.value, environment: ["HOME": "/", "LANG": "C"],
            lifetime: executable, admission: admission, limits: limits
        ) else { return false }
        let done = DispatchSemaphore(value: 0)
        let accepted = OSAllocatedUnfairLock(initialState: false)
        Task.detached {
            defer { done.signal() }
            guard case .settled(let capture) = await child.result() else { return }
            let state = capture.snapshot
            let valid = state.termination == .exited && state.process == .confirmed && capture.exitCode == 0
                && state.stdoutEOF && state.stderrEOF && state.readersClosed
            accepted.withLock { $0 = valid }
        }
        guard done.wait(timeout: .now() + .seconds(14)) == .success else {
            child.cancel()
            return false
        }
        return accepted.withLock { $0 }
    }

    private static func platformEvaluate(_ executable: URL, team: String,
                                         architectures: Architectures, phase: Phase) -> OSStatus {
        let rule = """
            anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and
            certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "\(team)"
            """ + (phase == .signature ? "" : " and notarized")
        if phase == .notarizationOnline {
            // Merely clearing NoNetworkAccess does not force ticket lookup
            // for standalone Mach-O helpers. Use Apple's documented check.
            let accepted = forceAppleNotarizationCheck(executable, requirement: rule)
            let offline = platformEvaluate(executable, team: team, architectures: architectures, phase: .notarizationOffline)
            return !accepted && offline == errSecSuccess ? errSecCSReqFailed : offline
        }
        var requirement: SecRequirement?
        let created = SecRequirementCreateWithString(rule as CFString, [], &requirement)
        guard created == errSecSuccess, let requirement else { return created == errSecSuccess ? errSecParam : created }
        for architecture in architectures {
            var code: SecStaticCode?, info: CFDictionary?
            let attributes = [kSecCodeAttributeArchitecture as String: NSNumber(value: architecture.cpu),
                              kSecCodeAttributeSubarchitecture as String: NSNumber(value: architecture.subtype)]
            let opened = SecStaticCodeCreateWithPathAndAttributes(executable as CFURL, [], attributes as CFDictionary, &code)
            guard opened == errSecSuccess, let code else { return opened == errSecSuccess ? errSecParam : opened }
            let status = SecStaticCodeCheckValidity(code, offlineFlags, requirement)
            guard status == errSecSuccess else { return status }
            guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
                  let info, let signingFlags = (info as NSDictionary)[kSecCodeInfoFlags] as? NSNumber,
                  (!architecture.executable || signingFlags.uint32Value & 0x10000 != 0),
                  (info as NSDictionary)[kSecCodeInfoTeamIdentifier] as? String == team else { return errSecCSSignatureFailed }
        }
        return errSecSuccess
    }
}
