import Darwin
import Foundation
import Security

/// Trusted Apple developer-tool discovery only. No project PATH, account state,
/// shell, inherited environment or unsandboxed Git fallback participates.
enum NativeGitToolLocator {
    enum Failure: Error, Equatable, Sendable {
        case invalidPath, invalidSignature, changedTool, unsupportedVersion
        case invalidScratch, cancelled, timedOut, discoveryFailed, capabilityFailed
    }
    enum Outcome: Sendable {
        case ready(Tool)
        case failed(Failure)
        /// The registrable operation retains its exact process and lifetime.
        case cleanupIncomplete(Failure)
    }

    struct Tool: Sendable {
        let executable: URL
        let sandboxExecutable: URL
        let version: String
        private let gitIdentity: BinaryIdentity
        private let sandboxIdentity: BinaryIdentity
        fileprivate init(git: BinaryIdentity, sandbox: BinaryIdentity, version: String) {
            executable = git.url; sandboxExecutable = sandbox.url; self.version = version
            gitIdentity = git; sandboxIdentity = sandbox
        }
        /// Required immediately before each launch. This checks current disk
        /// identity, not atomic exec-by-descriptor against a same-user rename.
        func revalidate() throws {
            guard try BinaryIdentity.read(executable, identifier: "com.apple.git") == gitIdentity,
                  try BinaryIdentity.read(sandboxExecutable, identifier: "com.apple.sandbox-exec") == sandboxIdentity else {
                throw Failure.changedTool
            }
        }
    }

    /// Fixed Apple Git for the one typed repository-initialization command.
    /// It performs no resolver or capability-probe child process. The captured
    /// signatures and file identities must still match at each admission edge.
    struct FixedInitTool: Sendable {
        let executable: URL
        let sandboxExecutable: URL
        private let gitIdentity: BinaryIdentity
        private let sandboxIdentity: BinaryIdentity

        fileprivate init(git: BinaryIdentity, sandbox: BinaryIdentity) {
            executable = git.url; sandboxExecutable = sandbox.url
            gitIdentity = git; sandboxIdentity = sandbox
        }

        func revalidate() throws {
            guard try BinaryIdentity.read(executable, identifier: "com.apple.git") == gitIdentity,
                  try BinaryIdentity.read(sandboxExecutable, identifier: "com.apple.sandbox-exec") == sandboxIdentity else {
                throw Failure.changedTool
            }
        }
    }

    static func fixedInitTool() throws -> FixedInitTool {
        let developerRoot = "/Applications/Xcode.app/Contents/Developer/"
        let candidate = URL(fileURLWithPath: developerRoot + "usr/bin/git").standardizedFileURL
        let resolved = candidate.resolvingSymlinksInPath()
        guard candidate.path.hasPrefix(developerRoot), resolved.path.hasPrefix(developerRoot) else {
            throw Failure.invalidPath
        }
        return try FixedInitTool(
            git: BinaryIdentity.read(resolved, identifier: "com.apple.git"),
            sandbox: BinaryIdentity.read(URL(fileURLWithPath: "/usr/bin/sandbox-exec"),
                identifier: "com.apple.sandbox-exec"))
    }

    /// Construct and register this owner before calling result(). No child is
    /// launched in init. One original deadline spans all discovery/probe phases.
    /// Scratch must be private, empty, and owned by the caller, which removes it
    /// only after isSettled, which joins resolver completion and physical child
    /// cleanup. unresolvedProcess alone is diagnostic, not release authority.
    final class Operation: @unchecked Sendable {
        private let lock = NSLock()
        private let scratch: URL
        private let retained: Lifetime
        private let deadline: ContinuousClock.Instant
        private var cancelled = false
        private var admission: NativeOwnedReadProcess.Admission?
        private var process: NativeOwnedReadProcess?
        private var task: Task<Outcome, Never>?
        private var finished = false
        // Narrow nonthrowing fixture gate between process phases. Production
        // callers omit it; internal visibility itself is not a trust boundary.
        private let beforeProbePreparationForTesting: (@Sendable () -> Void)?
        // Closed local probe labels only; no stderr/path/content is exposed.
        private var probeStage = "not-started"
        var diagnosticStage: String { lock.withLock { probeStage } }
        private func stage(_ value: String) { lock.withLock { probeStage = value } }

        init(scratch: URL, cwdDescriptor: Int32, lifetime: any Sendable,
             deadline: ContinuousClock.Instant,
             beforeProbePreparationForTesting: (@Sendable () -> Void)? = nil) throws {
            try NativeGitReadSandbox.validateDirectory(scratch, privateToUser: true)
            let descriptor = fcntl(cwdDescriptor, F_DUPFD_CLOEXEC, 3)
            guard descriptor >= 3 else { throw Failure.invalidScratch }
            var adopted = false
            defer { if !adopted { Darwin.close(descriptor) } }
            var actual = stat(), named = stat()
            guard fstat(descriptor, &actual) == 0, lstat(scratch.path, &named) == 0,
                  actual.st_dev == named.st_dev, actual.st_ino == named.st_ino,
                  actual.st_mode & S_IFMT == S_IFDIR,
                  try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty else {
                throw Failure.invalidScratch
            }
            self.scratch = scratch; self.deadline = deadline
            self.beforeProbePreparationForTesting = beforeProbePreparationForTesting
            retained = Lifetime(descriptor: descriptor, caller: lifetime); adopted = true
        }

        func cancel() {
            let current = lock.withLock { () -> NativeOwnedReadProcess? in
                cancelled = true; admission?.cancel()
                // No resolver can start after this synchronous retirement.
                if task == nil { finished = true }
                return process
            }
            current?.cancel()
        }
        /// Diagnostic only: nil also occurs while resolution prepares a phase.
        var unresolvedProcess: NativeOwnedReadProcess? {
            lock.withLock { process?.snapshot.cleanup == .settled ? nil : process }
        }
        var isSettled: Bool {
            lock.withLock { finished && (process == nil || process?.snapshot.cleanup == .settled) }
        }
        func result() async -> Outcome {
            let shared = lock.withLock { () -> Task<Outcome, Never> in
                if let task { return task }
                if cancelled {
                    let cancelledTask = Task<Outcome, Never> { .failed(.cancelled) }
                    task = cancelledTask; return cancelledTask
                }
                let created = Task { [self] in await resolve() }
                task = created; return created
            }
            return await withTaskCancellationHandler { await shared.value } onCancel: { self.cancel() }
        }

        private func resolve() async -> Outcome {
            defer { lock.withLock { finished = true } }
            do {
                try checkAdmission()
                let resolver = try BinaryIdentity.read(URL(fileURLWithPath: "/usr/bin/xcrun"), identifier: "com.apple.xcrun")
                let sandbox = try BinaryIdentity.read(URL(fileURLWithPath: "/usr/bin/sandbox-exec"), identifier: "com.apple.sandbox-exec")
                guard try BinaryIdentity.read(resolver.url, identifier: "com.apple.xcrun") == resolver else { throw Failure.changedTool }
                stage("resolver")
                let output = try await run(executable: resolver.url, arguments: ["--no-cache", "--find", "git"],
                    environment: NativeGitReadSandbox.environment(scratch: scratch), failure: .discoveryFailed)
                guard let raw = String(data: output, encoding: .utf8), raw.last == "\n",
                      raw.dropLast().utf8.count <= 4096, !raw.dropLast().contains("\n"), !raw.contains("\r") else {
                    throw Failure.discoveryFailed
                }
                let path = String(raw.dropLast())
                guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw Failure.discoveryFailed }
                let git = try BinaryIdentity.read(URL(fileURLWithPath: path), identifier: "com.apple.git")
                let provisional = Tool(git: git, sandbox: sandbox, version: "")
                beforeProbePreparationForTesting?()
                try checkAdmission()
                // No project data is opened by discovery. These fixed probe
                // files belong exclusively to the supplied private scratch.
                let repo = scratch.appendingPathComponent("capability-repository", isDirectory: true)
                let home = scratch.appendingPathComponent("capability-home", isDirectory: true)
                try createProbeRepository(repo: repo, home: home)
                let description = try NativeGitReadSandbox.prepare(tool: provisional, repository: repo, scratch: home)
                stage("version")
                let versionBytes = try await run(description, command: .version)
                let version = try Self.supportedVersion(versionBytes)
                stage("configuration")
                let config = try await run(description, command: .configuration)
                guard config == Data("core.repositoryformatversion\n0\0core.bare\nfalse\0".utf8) else { throw Failure.capabilityFailed }
                stage("status")
                let status = try await run(description, command: .status)
                guard status == Data("# branch.oid (initial)\0# branch.head main\0? probe.txt\0".utf8) else { throw Failure.capabilityFailed }
                stage("working-diff")
                guard try await run(description, command: .diff(path: Data("probe.txt".utf8), staged: false)).isEmpty else { throw Failure.capabilityFailed }
                stage("staged-diff")
                guard try await run(description, command: .diff(path: Data("probe.txt".utf8), staged: true)).isEmpty else {
                    throw Failure.capabilityFailed
                }
                try provisional.revalidate(); try checkAdmission()
                return .ready(Tool(git: git, sandbox: sandbox, version: version))
            } catch {
                let failure = (error as? Failure) ?? (error is CancellationError ? .cancelled : .capabilityFailed)
                return unresolvedProcess == nil ? .failed(failure) : .cleanupIncomplete(failure)
            }
        }

        private func run(_ description: NativeGitReadSandbox.Description,
                         command: NativeGitReadSandbox.Command) async throws -> Data {
            let descriptor = open(description.repository.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw Failure.capabilityFailed }
            defer { Darwin.close(descriptor) }
            let arguments = try description.arguments(for: command)
            return try await run(executable: description.executable, arguments: arguments,
                environment: description.environment, failure: .capabilityFailed, cwd: descriptor)
        }
        private func run(executable: URL, arguments: [String], environment: [String: String], failure: Failure, cwd: Int32? = nil) async throws -> Data {
            let child: NativeOwnedReadProcess = try lock.withLock {
                try checkAdmissionLocked()
                guard process == nil else { throw failure }
                let admission = NativeOwnedReadProcess.Admission(deadline: deadline)
                self.admission = admission
                // Adoption is synchronous under the same lock as cancellation.
                let child = try NativeOwnedReadProcess.launch(executable: executable, arguments: arguments,
                    cwdDescriptor: cwd ?? retained.descriptor, environment: environment, lifetime: retained,
                    admission: admission, limits: .init(stdoutBytes: 8192, stderrBytes: 8192))
                process = child; return child
            }
            let outcome = await child.result()
            guard case .settled(let capture) = outcome else { throw failure }
            lock.withLock { process = nil; admission = nil }
            try checkAdmission()
            guard capture.snapshot.termination == .exited, capture.exitCode == 0,
                  capture.snapshot.stdoutEOF, capture.snapshot.stderrEOF, capture.snapshot.readersClosed,
                  capture.snapshot.process == .confirmed, capture.stderr.isEmpty else { throw failure }
            return capture.stdout
        }
        private func checkAdmission() throws { try lock.withLock { try checkAdmissionLocked() } }
        private func checkAdmissionLocked() throws {
            guard !cancelled else { throw Failure.cancelled }
            guard ContinuousClock.now < deadline else { throw Failure.timedOut }
        }
        private func createProbeRepository(repo: URL, home: URL) throws {
            let fm = FileManager.default
            for directory in [repo, home, repo.appendingPathComponent(".git"),
                              repo.appendingPathComponent(".git/objects"), repo.appendingPathComponent(".git/refs")] {
                try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            try Data("[core]\nrepositoryformatversion = 0\nbare = false\n".utf8).write(to: repo.appendingPathComponent(".git/config"), options: .withoutOverwriting)
            try Data("ref: refs/heads/main\n".utf8).write(to: repo.appendingPathComponent(".git/HEAD"), options: .withoutOverwriting)
            try Data("probe\n".utf8).write(to: repo.appendingPathComponent("probe.txt"), options: .withoutOverwriting)
        }
        /// Closed tested Apple-Git families plus real global/status/config/diff
        /// probes. A newly admitted family must be added here deliberately;
        /// discovery never accepts a project-controlled PATH executable.
        static func supportedVersion(_ bytes: Data) throws -> String {
            guard let value = String(data: bytes, encoding: .utf8), value.hasSuffix("\n"),
                  !value.dropLast().contains("\n") else { throw Failure.unsupportedVersion }
            let version = String(value.dropLast())
            let expression = #"^git version 2\.(50|54)\.[0-9]+ \(Apple Git-[0-9]+\)$"#
            guard version.range(of: expression, options: .regularExpression) != nil else { throw Failure.unsupportedVersion }
            return version
        }
    }

    /// Negative fixture validation does not construct or return a trusted Tool.
    static func validateGitBinaryForTesting(_ url: URL) throws {
        _ = try BinaryIdentity.read(url, identifier: "com.apple.git")
    }

    private final class Lifetime: @unchecked Sendable {
        let descriptor: Int32
        let caller: any Sendable
        init(descriptor: Int32, caller: any Sendable) { self.descriptor = descriptor; self.caller = caller }
        deinit { Darwin.close(descriptor) }
    }
    fileprivate struct BinaryIdentity: Equatable, Sendable {
        let url: URL
        let device: dev_t, inode: ino_t, generation: UInt32, size: off_t
        let modifiedSeconds: Int, modifiedNanoseconds: Int, changedSeconds: Int, changedNanoseconds: Int
        let codeDirectoryHash: Data
        static func read(_ url: URL, identifier: String) throws -> Self {
            try NativeGitReadSandbox.validateCanonicalPath(url)
            var before = stat(), after = stat()
            guard lstat(url.path, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
                  before.st_mode & 0o111 != 0, before.st_size > 0, access(url.path, X_OK) == 0 else { throw Failure.invalidPath }
            var code: SecStaticCode?, requirement: SecRequirement?
            let rule = "anchor apple and identifier \"\(identifier)\""
            guard SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(), &code) == errSecSuccess, let code,
                  SecRequirementCreateWithString(rule as CFString, SecCSFlags(), &requirement) == errSecSuccess, let requirement,
                  SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), requirement) == errSecSuccess else {
                throw Failure.invalidSignature
            }
            var information: CFDictionary?
            guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
                  let information, let hash = (information as NSDictionary)[kSecCodeInfoUnique] as? Data, !hash.isEmpty,
                  lstat(url.path, &after) == 0,
                  before.st_dev == after.st_dev, before.st_ino == after.st_ino, before.st_gen == after.st_gen,
                  before.st_size == after.st_size, before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
                  before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw Failure.changedTool }
            return Self(url: url, device: after.st_dev, inode: after.st_ino, generation: after.st_gen, size: after.st_size,
                modifiedSeconds: after.st_mtimespec.tv_sec, modifiedNanoseconds: after.st_mtimespec.tv_nsec,
                changedSeconds: after.st_ctimespec.tv_sec, changedNanoseconds: after.st_ctimespec.tv_nsec, codeDirectoryHash: hash)
        }
    }
}
