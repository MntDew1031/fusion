import Darwin
import Foundation
import Security

struct NativeVendorProgram: Equatable, Sendable {
    let executable: URL
    let version: String
    let origin: String
    fileprivate let identity: NativeVendorPrograms.FileIdentity?
    let packageSnapshot: NativeVendorPackage?

    init(executable: URL, version: String, origin: String, packageSnapshot: NativeVendorPackage? = nil) {
        self.executable = executable
        self.version = version
        self.origin = origin
        self.packageSnapshot = packageSnapshot
        identity = NativeVendorPrograms.FileIdentity(executable)
    }

    var signedRelativePaths: [String] { packageSnapshot?.files.filter(\.signed).map(\.path).sorted() ?? [] }
    var packageRoot: URL? {
        guard let snapshot = packageSnapshot else { return nil }
        var root = executable
        for _ in snapshot.executable.split(separator: "/") { root.deleteLastPathComponent() }
        return root
    }
    func verifyPackage() throws {
        try NativeVendorPrograms.requireKnownProbeOwnership()
        guard isCurrent(), let packageSnapshot, packageSnapshot.version == version else {
            throw NativeVendorPrograms.Failure.incompatible
        }
        try packageSnapshot.verifyExecutable(at: executable)
        guard isCurrent() else { throw NativeVendorPrograms.Failure.incompatible }
    }

    func isCurrent() -> Bool {
        guard let identity else { return false }
        return NativeVendorPrograms.FileIdentity(executable) == identity
    }
}

enum NativeVendorPrograms {
    enum Failure: Error, Equatable {
        case missing
        case incompatible
        case probeUnsettled
    }

    enum VerificationReason: String, Error, Equatable, Sendable {
        case unsignedExecutableContent = "Unsigned executable content is not permitted."
        case packageVerificationFailed = "The package could not be verified."
        case unsafeMetadata = "The package file has unsafe metadata."
        case signatureRejected = "The package signature could not be verified."
        case notarizationUnavailable = "Apple notarization could not be verified, and no verified result is cached for these bytes. Connect to the internet and check again."
        case invalidImage = "The package contains an invalid executable image."
        case contentChanged = "The package file changed during verification."
    }

    struct PackageRejection: Error, Equatable, Sendable {
        let relativePath: String?
        let reason: VerificationReason
    }

    struct CandidateRejection: Error, LocalizedError, Equatable, Sendable {
        let version: String
        let relativePath: String?
        let reason: VerificationReason
        var errorDescription: String? { "Installed CLI \(version) could not be verified. " + (status.reason ?? reason.rawValue) }
        var status: NativeVendorProgramStatus {
            .init(installedVersion: version, state: .incompatible,
                reason: (relativePath.map { "\($0): " } ?? "") + reason.rawValue)
        }
    }

    static func verifyingCandidate<T>(version: String, _ operation: () throws -> T) throws -> T {
        guard versionParts(version) != nil else { throw Failure.incompatible }
        do { return try operation() }
        catch let rejection as NativeVendorCompatibility.Rejection { throw rejection }
        catch Failure.probeUnsettled { throw Failure.probeUnsettled }
        catch let rejection as PackageRejection {
            throw CandidateRejection(version: version,
                relativePath: rejection.relativePath.flatMap(NativeVendorPackage.safeRelativePath), reason: rejection.reason)
        } catch {
            throw CandidateRejection(version: version, relativePath: nil, reason: .packageVerificationFailed)
        }
    }

    struct Selection: Equatable, Sendable {
        let program: NativeVendorProgram
        let notice: String?
        var status: NativeVendorProgramStatus? = nil
    }

    struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanoseconds: Int
        let mode: mode_t

        init?(_ url: URL, requiresExecutable: Bool = true) {
            var file = stat()
            guard url.isFileURL, let canonical = realpath(url.path, nil) else { return nil }
            defer { free(canonical) }
            guard String(cString: canonical) == url.path, lstat(url.path, &file) == 0 else { return nil }
            self.init(file, requiresExecutable: requiresExecutable)
        }

        init?(_ descriptor: AgentWorkspaceDescriptor) {
            var file = stat()
            guard fstat(descriptor.value, &file) == 0 else { return nil }
            self.init(file, requiresExecutable: false)
        }

        private init?(_ file: stat, requiresExecutable: Bool) {
            guard file.st_mode & S_IFMT == S_IFREG,
                  file.st_nlink == 1, (!requiresExecutable || file.st_mode & 0o111 != 0),
                  file.st_mode & 0o7022 == 0 else { return nil }
            device = file.st_dev
            inode = file.st_ino
            size = file.st_size
            seconds = file.st_ctimespec.tv_sec
            nanoseconds = file.st_ctimespec.tv_nsec
            mode = file.st_mode
        }
    }

    private static let privateSubdirectory = "Library/Application Support/Fusion/VendorPrograms"
    static let privateRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(privateSubdirectory, isDirectory: true)
    private static let copyGate = NSLock()

    static func package(for vendor: NativeVendorExec.Vendor) -> NativeVendorPackage {
        vendor == .codex ? .codex : .claude
    }

    static func installedSource(for vendor: NativeVendorExec.Vendor) -> URL {
        let version = package(for: vendor).version
        if vendor == .codex {
            return URL(fileURLWithPath: "/opt/homebrew/Caskroom/codex/" + version, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/claude/versions/" + version)
    }

    static func privateExecutable(for vendor: NativeVendorExec.Vendor,
                                  home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                  version: String? = nil) -> URL {
        let pin = package(for: vendor)
        return home.appendingPathComponent(privateSubdirectory, isDirectory: true)
            .appendingPathComponent(pin.name, isDirectory: true)
            .appendingPathComponent(version ?? pin.version, isDirectory: true).appendingPathComponent(pin.executable)
    }

    private static func installationRoots(for vendor: NativeVendorExec.Vendor) -> [URL] {
        if vendor == .codex {
            return ["/opt/homebrew/Caskroom/codex", "/usr/local/Caskroom/codex"].map {
                URL(fileURLWithPath: $0, isDirectory: true)
            }
        }
        return [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/claude/versions", isDirectory: true)]
    }

    /// Only immediate canonical version entries in expected absolute roots are candidates.
    static func installedCandidates(in roots: [URL], singleFile: Bool) throws -> [(source: URL, version: String)] {
        var candidates: [(source: URL, version: String)] = []
        for root in roots {
            var namedRoot = stat()
            if lstat(root.path, &namedRoot) != 0 {
                if errno == ENOENT { continue }
                throw Failure.incompatible
            }
            let directory = try AgentWorkspaceRoot.openAbsoluteDirectory(root.path)
            var openedRoot = stat()
            guard fstat(directory.value, &openedRoot) == 0, namedRoot.st_dev == openedRoot.st_dev,
                  namedRoot.st_ino == openedRoot.st_ino, openedRoot.st_mode & 0o7022 == 0 else { throw Failure.incompatible }
            let names = try NativeVendorPackage.names(directory.value)
            guard names.count <= 128 else { throw Failure.incompatible }
            for name in names {
                guard versionParts(name) != nil else { continue }
                var info = stat()
                guard fstatat(directory.value, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      info.st_dev == openedRoot.st_dev, info.st_mode & 0o7022 == 0,
                      info.st_mode & S_IFMT == (singleFile ? S_IFREG : S_IFDIR),
                      !singleFile || info.st_nlink == 1 else { throw Failure.incompatible }
                candidates.append((root.appendingPathComponent(name, isDirectory: !singleFile), name))
                guard candidates.count <= 128 else { throw Failure.incompatible }
            }
        }
        return candidates.sorted { versionParts($1.version)!.lexicographicallyPrecedes(versionParts($0.version)!) }
    }

    private static func prepare(_ vendor: NativeVendorExec.Vendor) throws -> Selection {
        try copyGate.withLock {
            let template = package(for: vendor)
            let candidates = try installedCandidates(in: installationRoots(for: vendor), singleFile: template.singleFileSource)
            guard let candidate = candidates.first else { throw Failure.missing }
            return try verifyingCandidate(version: candidate.version) {
                let snapshot = try template.inspect(from: candidate.source, version: candidate.version, signature: verifySignature)
                var directory = privateRoot.deletingLastPathComponent().deletingLastPathComponent()
                for name in ["Fusion", privateRoot.lastPathComponent, template.name] {
                    let parent = try AgentWorkspaceRoot.openAbsoluteDirectory(directory.path)
                    guard mkdirat(parent.value, name, 0o700) == 0 || errno == EEXIST else { throw Failure.incompatible }
                    var info = stat()
                    guard fstatat(parent.value, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                          info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
                          info.st_mode & 0o777 == 0o700 else { throw Failure.incompatible }
                    directory = directory.appendingPathComponent(name, isDirectory: true)
                }
                let executable = try snapshot.prepare(from: candidate.source, under: directory, signature: verifySignature)
                let program = NativeVendorProgram(executable: executable, version: candidate.version,
                                                  origin: "verified private copy", packageSnapshot: snapshot)
                try program.verifyPackage()
                if vendor == .codex {
                    let metadata = try snapshot.resource("codex-package.json", beside: executable, maximum: 65_536)
                    try NativeSubscriptionStrictJSON.validate(metadata, maximumBytes: 65_536)
                    guard let object = try JSONSerialization.jsonObject(with: metadata) as? [String: Any],
                          object["version"] as? String == program.version else { throw Failure.incompatible }
                }
                let output = try withProbe(program) { try $0.run(program, arguments: ["--version"]) }
                guard verifiedVersion(output, vendor: vendor) == program.version else { throw Failure.incompatible }
                let status = try NativeVendorCompatibility.admit(program, vendor: vendor,
                    probeCodex: { try probeCodexSchema(program) })
                return Selection(program: program, notice: status.reason, status: status)
            }
        }
    }

    static func verifiedVersion(_ output: String, vendor: NativeVendorExec.Vendor) -> String? {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let version: String
        if vendor == .codex {
            guard text.hasPrefix("codex-cli ") else { return nil }
            version = String(text.dropFirst("codex-cli ".count))
        } else {
            guard text.hasSuffix(" (Claude Code)") else { return nil }
            version = String(text.dropLast(" (Claude Code)".count))
        }
        return versionParts(version) == nil ? nil : version
    }

    static func chooseCodex() throws -> Selection { try prepare(.codex) }
    static func chooseClaude() throws -> NativeVendorProgram { try prepare(.claude).program }

    static func status(for vendor: NativeVendorExec.Vendor) -> NativeVendorProgramStatus {
        do { return try prepare(vendor).status! }
        catch let rejection as NativeVendorCompatibility.Rejection { return rejection.status }
        catch let rejection as CandidateRejection { return rejection.status }
        catch Failure.missing {
            return .init(installedVersion: nil, state: .unavailable, reason: "No supported installation was found.")
        } catch {
            return .init(installedVersion: nil, state: .unavailable,
                         reason: "The installed program could not be verified. Reinstall it from the vendor and try again.")
        }
    }

    static func probeCodexSchema(_ program: NativeVendorProgram) throws {
        try program.verifyPackage()
        try withProbe(program) { probe in
            let schemas = probe.root.appendingPathComponent("schemas", isDirectory: true)
            try FileManager.default.createDirectory(at: schemas, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            _ = try probe.run(program, arguments: ["app-server", "generate-json-schema", "--experimental", "--out", schemas.path])
            try NativeCodexSchemaCompatibility.validate(directory: schemas)
        }
        try program.verifyPackage()
    }

    static func versionParts(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.allSatisfy({ part in
            (1...6).contains(part.utf8.count) && part.utf8.allSatisfy { (48...57).contains($0) }
                && (part.utf8.count == 1 || part.first != "0")
        }) else { return nil }
        return parts.compactMap { Int($0) }
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    static func select(_ candidates: [NativeVendorProgram], tool: String = "Codex",
                       signature: (NativeVendorProgram) -> Bool = { _ in true },
                       compatibility: (NativeVendorProgram) throws -> Void) throws -> Selection {
        let sorted = candidates.compactMap { program in versionParts(program.version).map { (program, $0) } }
            .sorted { $1.1.lexicographicallyPrecedes($0.1) }
        guard !sorted.isEmpty else { throw Failure.missing }
        for (program, _) in sorted where signature(program) {
            do {
                try compatibility(program)
                let newer = sorted[0].0.version
                let notice = program.version == newer ? nil :
                    "\(tool) \(newer) is installed but not supported yet. Using \(program.version)."
                return .init(program: program, notice: notice)
            } catch Failure.probeUnsettled { throw Failure.probeUnsettled }
              catch { continue }
        }
        throw Failure.incompatible
    }

#endif

    private static let signatureVerifier = NativeVendorSignatureVerifier()

    static func checkSignature(_ executable: URL, team: String) -> Bool {
        (try? verifySignature(executable, team: team)) == true
    }

    static func verifySignature(_ executable: URL, team: String) throws -> Bool {
        try signatureVerifier.verify(executable, team: team)
    }

    private static func withProbe<T>(_ program: NativeVendorProgram,
                                     _ body: (Probe) throws -> T) throws -> T {
        guard let identity = program.identity, program.isCurrent() else { throw Failure.incompatible }
        let probe = try probeGate.admit(identity: identity)
        defer { probeGate.finished(probe) }
        do {
            let result = try body(probe)
            guard FileIdentity(program.executable) == identity else { throw Failure.incompatible }
            return result
        } catch Failure.probeUnsettled { throw Failure.probeUnsettled }
          catch { throw Failure.incompatible }
    }

#if DEBUG && !FUSION_RELEASE_BUILD
    /// Test seam for the same isolated probe path, without vendor signature authority.
    static func probeForTesting(_ program: NativeVendorProgram, arguments: [String],
                                observeRoot: (URL) -> Void) throws -> String {
        try withProbe(program) { probe in
            observeRoot(probe.root)
            return try probe.run(program, arguments: arguments)
        }
    }

#endif

    private static let probeGate = ProbeGate()

    static func requireKnownProbeOwnership() throws {
        try probeGate.requireKnownOwnership()
    }

    /// A timed-out call cannot release admission while its owned child is unsettled.
    private final class ProbeGate: @unchecked Sendable {
        private let lock = NSLock()
        private var outstanding: Probe?
        private var active = false

        func requireKnownOwnership() throws {
            try lock.withLock {
                guard outstanding?.ownershipIsKnown != false else { throw Failure.probeUnsettled }
            }
        }

        func admit(identity: FileIdentity) throws -> Probe {
            try lock.withLock {
                guard !active, outstanding?.isSettled != false else { throw Failure.probeUnsettled }
                let probe = try Probe(identity: identity)
                outstanding = probe
                active = true
                return probe
            }
        }

        func settled(_ probe: Probe) {
            lock.withLock {
                if !active, outstanding === probe, probe.isSettled { outstanding = nil }
            }
        }

        func finished(_ probe: Probe) {
            lock.withLock {
                guard outstanding === probe else { return }
                active = false
                if probe.isSettled { outstanding = nil }
            }
        }
    }

    private final class Probe: @unchecked Sendable {
        let root: URL
        let identity: FileIdentity
        private let directoryIdentity: (dev_t, ino_t)
        private let lock = NSLock()
        private var childSettled = true
        private var ownershipUncertain = false
        var isSettled: Bool { lock.withLock { childSettled } }
        var ownershipIsKnown: Bool { lock.withLock { !ownershipUncertain } }

        init(identity: FileIdentity) throws {
            self.identity = identity
            var template = Array("/private/tmp/fusion-vendor-XXXXXXXX".utf8CString)
            guard mkdtemp(&template) != nil else { throw Failure.incompatible }
            root = URL(fileURLWithPath: String(cString: template), isDirectory: true)
            var metadata = stat()
            guard lstat(root.path, &metadata) == 0, metadata.st_uid == getuid(),
                  metadata.st_mode & 0o777 == 0o700 else { throw Failure.incompatible }
            directoryIdentity = (metadata.st_dev, metadata.st_ino)
        }

        deinit {
            var current = stat()
            if lock.withLock({ childSettled }), lstat(root.path, &current) == 0,
               current.st_dev == directoryIdentity.0, current.st_ino == directoryIdentity.1 {
                try? FileManager.default.removeItem(at: root)
            }
        }

        func run(_ program: NativeVendorProgram, arguments: [String]) throws -> String {
            guard FileIdentity(program.executable) == identity else { throw Failure.incompatible }
            let cwd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard cwd >= 0 else { throw Failure.incompatible }
            defer { Darwin.close(cwd) }
            let admission = NativeOwnedReadProcess.Admission(deadline: .now.advanced(by: .seconds(8)))
            let limits = NativeOwnedReadProcess.Limits(stdoutBytes: 4096, stderrBytes: 4096,
                                                       cleanupTimeout: .seconds(5))
            // Darwin may permit one write past RLIMIT_FSIZE; leave room below the 4 MiB schema cap.
            let shell = "ulimit -Sf 4000 && ulimit -Hf 4000 && exec /usr/bin/sandbox-exec \"$@\""
            var profile = NativeVendorPrograms.probeSandbox
            var bindings = ["-D", "PROGRAM=" + program.executable.path, "-D", "PROBE=" + root.path]
            if let packageRoot = program.packageRoot {
                bindings += ["-D", "INSTALL=" + packageRoot.path]
                profile += "\n(allow file-read* (subpath (param \"INSTALL\")))"
                let mappings = program.signedRelativePaths.map { path in
                    "(literal (string-append (param \"INSTALL\") \"/\(path)\"))"
                }
                // Group the same exact paths so packages with more helpers
                // can fit the owned launcher's per-argument limit.
                if !mappings.isEmpty {
                    profile += "\n(allow file-map-executable " + mappings.joined(separator: " ") + ")"
                }
            }
            let command = ["-c", shell, "fusion-vendor-probe"] + bindings + ["-p", profile,
                           program.executable.path] + arguments
            let process = try NativeOwnedReadProcess.launch(executable: URL(fileURLWithPath: "/bin/bash"),
                arguments: command, cwdDescriptor: cwd,
                environment: ["HOME": root.path, "CODEX_HOME": root.path, "CLAUDE_CONFIG_DIR": root.path,
                              "TMPDIR": root.path, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"],
                lifetime: self, admission: admission, limits: limits)
            lock.withLock { childSettled = false }
            let completion = ProbeCompletion()
            Task.detached { completion.finish(await process.result()) }
            var withinDiskLimit = true
            while completion.done.wait(timeout: .now() + .milliseconds(25)) == .timedOut {
                if !scratchWithinLimit() { withinDiskLimit = false; process.cancel() }
            }
            guard let outcome = completion.value else { throw Failure.probeUnsettled }
            let capture: NativeOwnedReadProcess.Capture
            switch outcome {
            case .settled(let value):
                lock.withLock { childSettled = true }
                capture = value
            case .incomplete:
                lock.withLock { ownershipUncertain = true }
                Task.detached { [self, process] in
                    while process.snapshot.cleanup != .settled && process.snapshot.cleanup != .ownershipUnknown {
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                    if process.snapshot.cleanup == .settled {
                        lock.withLock { childSettled = true; ownershipUncertain = false }
                        NativeVendorPrograms.probeGate.settled(self)
                    }
                }
                throw Failure.probeUnsettled
            }
            guard withinDiskLimit, scratchWithinLimit(),
                  capture.snapshot.termination == .exited, capture.snapshot.process == .confirmed,
                  capture.snapshot.stdoutEOF, capture.snapshot.stderrEOF, capture.snapshot.readersClosed,
                  capture.exitCode == 0,
                  let text = String(data: capture.stdout, encoding: .utf8) else { throw Failure.incompatible }
            return text
        }

        private func scratchWithinLimit() -> Bool {
            var valid = true, count = 0, bytes: Int64 = 0
            guard let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                options: [], errorHandler: { _, _ in valid = false; return false }) else { return false }
            for case let url as URL in entries {
                var info = stat()
                guard lstat(url.path, &info) == 0,
                      info.st_mode & S_IFMT == S_IFREG || info.st_mode & S_IFMT == S_IFDIR,
                      info.st_mode & S_IFMT != S_IFREG || info.st_nlink == 1 else { return false }
                count += 1
                if info.st_mode & S_IFMT == S_IFREG {
                    guard info.st_size >= 0, info.st_size <= 64 * 1024 * 1024 else { return false }
                    bytes += info.st_size
                }
                if count > 2048 || bytes > 64 * 1024 * 1024 { return false }
            }
            return valid
        }
    }

    private final class ProbeCompletion: @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var stored: NativeOwnedReadProcess.Outcome?
        var value: NativeOwnedReadProcess.Outcome? { lock.withLock { stored } }
        func finish(_ outcome: NativeOwnedReadProcess.Outcome) {
            lock.withLock { stored = outcome }
            done.signal()
        }
    }

    private static let probeSandbox = #"""
    (version 1)
    (deny default)
    (allow process-exec (literal (param "PROGRAM")))
    (deny process-fork)
    (allow file-read-metadata)
    (allow file-read* file-map-executable
      (literal "/") (subpath "/System/Library") (subpath "/System/Cryptexes")
      (subpath "/System/Volumes/Preboot/Cryptexes") (subpath "/usr/lib")
      (literal (param "PROGRAM")))
    (allow file-read* (subpath (param "PROBE")))
    (allow file-write* (subpath (param "PROBE")))
    (deny file-link file-write-setugid)
    (allow file-read* file-write-data (literal "/dev/null") (literal "/dev/zero"))
    (allow file-read* (literal "/dev/random") (literal "/dev/urandom"))
    (allow sysctl-read)
    """#
}
