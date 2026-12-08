import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeGitReadSandboxTests: XCTestCase {
    func testActualUnbornStagedWorkingStatusAndDiffNeverWriteRepository() async throws {
        let f = try GitSandboxFixture(); defer { f.removeIfSettled() }
        let tool = try await f.locate()
        try await f.setupRepository(tool)
        try Data("base\n".utf8).write(to: f.repo.appendingPathComponent("sample.txt"))
        let description = try NativeGitReadSandbox.prepare(tool: tool, repository: f.repo, scratch: f.home)
        let unborn = try await f.read(description, .status)
        XCTAssertTrue(unborn.stdout.containsBytes(Data("# branch.oid (initial)\0".utf8)))
        XCTAssertTrue(unborn.stdout.containsBytes(Data("? sample.txt\0".utf8)))
        _ = try await f.git(tool, ["add", "--", "sample.txt"])
        let stagedUnborn = try await f.read(description, .diff(path: Data("sample.txt".utf8), staged: true))
        XCTAssertTrue(stagedUnborn.stdout.containsBytes(Data("+base".utf8)))
        _ = try await f.git(tool, ["-c", "user.name=Synthetic", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", "commit", "--quiet", "-m", "base"])
        try Data("staged\n".utf8).write(to: f.repo.appendingPathComponent("sample.txt"))
        _ = try await f.git(tool, ["add", "--", "sample.txt"])
        try Data("working\n".utf8).write(to: f.repo.appendingPathComponent("sample.txt"))
        let index = try Data(contentsOf: f.repo.appendingPathComponent(".git/index"))
        let config = try Data(contentsOf: f.repo.appendingPathComponent(".git/config"))
        let status = try await f.read(description, .status)
        XCTAssertTrue(status.stdout.containsBytes(Data("1 MM ".utf8)))
        let working = try await f.read(description, .diff(path: Data("sample.txt".utf8), staged: false))
        XCTAssertTrue(working.stdout.containsBytes(Data("+working".utf8)))
        let staged = try await f.read(description, .diff(path: Data("sample.txt".utf8), staged: true))
        XCTAssertTrue(staged.stdout.containsBytes(Data("+staged".utf8)))
        XCTAssertEqual(try Data(contentsOf: f.repo.appendingPathComponent(".git/index")), index)
        XCTAssertEqual(try Data(contentsOf: f.repo.appendingPathComponent(".git/config")), config)
        let denied = try await f.rawSandboxGit(tool, ["config", "--local", "fixture.forbidden", "yes"])
        XCTAssertFalse(f.isComplete(denied))
        XCTAssertFalse(denied.stderr.isEmpty)
        XCTAssertEqual(try Data(contentsOf: f.repo.appendingPathComponent(".git/config")), config)
    }

    func testActualFsmonitorExternalDiffAndCleanFilterCannotExecute() async throws {
        let f = try GitSandboxFixture(); defer { f.removeIfSettled() }
        let tool = try await f.locate(); try await f.setupRepository(tool)
        let source = f.repo.appendingPathComponent("sample.txt")
        try Data("base\n".utf8).write(to: source)
        _ = try await f.git(tool, ["add", "--", "sample.txt"])
        let marker = f.root.appendingPathComponent("helper-ran")
        let helper = f.repo.appendingPathComponent("helper")
        // Native fixed script is fixture setup only; positive control executes
        // it explicitly before testing its denial as a repository helper.
        try Data("#!/bin/sh\nprintf invoked > '\(marker.path)'\n/bin/cat\n".utf8).write(to: helper)
        XCTAssertEqual(chmod(helper.path, 0o700), 0)
        let positive = try await f.run(URL(fileURLWithPath: "/bin/sh"), [helper.path])
        XCTAssertTrue(f.isComplete(positive)); XCTAssertEqual(try Data(contentsOf: marker), Data("invoked".utf8))
        try FileManager.default.removeItem(at: marker)
        try Data("edit\n".utf8).write(to: source) // equal length forces hashing
        let description = try NativeGitReadSandbox.prepare(tool: tool, repository: f.repo, scratch: f.home)
        _ = try await f.git(tool, ["config", "core.fsmonitor", helper.path])
        _ = try await f.read(description, .status) // override is functional control
        let fsmonitor = try await f.rawSandboxGit(tool, ["-c", "core.fsmonitor=" + helper.path, "status", "--porcelain=v2", "-z"])
        XCTAssertFalse(f.isComplete(fsmonitor), "Exit zero with stderr is still unsupported")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        _ = try await f.git(tool, ["config", "diff.external", helper.path])
        _ = try await f.read(description, .diff(path: Data("sample.txt".utf8), staged: false))
        let external = try await f.rawSandboxGit(tool, ["diff", "--ext-diff", "--", "sample.txt"])
        XCTAssertFalse(f.isComplete(external)); XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        _ = try await f.git(tool, ["config", "filter.fixture.clean", helper.path])
        _ = try await f.git(tool, ["config", "filter.fixture.required", "true"])
        try Data("sample.txt filter=fixture\n".utf8).write(to: f.repo.appendingPathComponent(".gitattributes"))
        let preflight = try await f.read(description, .configuration)
        XCTAssertTrue(preflight.stdout.containsBytes(Data("filter.fixture.clean\n".utf8)))
        let clean = try await f.rawSandboxGit(tool, ["status", "--porcelain=v2", "-z"])
        XCTAssertFalse(f.isComplete(clean)); XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testExactKernelPolicyDeniesSocketForkExecAndWritesOutsideScratch() async throws {
        let f = try GitSandboxFixture(); defer { f.removeIfSettled() }
        let source = f.root.appendingPathComponent("probe.c"), binary = f.root.appendingPathComponent("probe")
        try Data(Self.probe.utf8).write(to: source)
        let compilerResult = try await f.run(URL(fileURLWithPath: "/usr/bin/xcrun"), ["--no-cache", "--find", "clang"])
        XCTAssertTrue(f.isComplete(compilerResult))
        let compiler = try XCTUnwrap(String(data: compilerResult.stdout, encoding: .utf8)?.trimmingCharacters(in: .newlines))
        let sdkResult = try await f.run(URL(fileURLWithPath: "/usr/bin/xcrun"), ["--sdk", "macosx", "--show-sdk-path"])
        XCTAssertTrue(f.isComplete(sdkResult))
        let sdk = try XCTUnwrap(String(data: sdkResult.stdout, encoding: .utf8)?.trimmingCharacters(in: .newlines))
        let compile = try await f.run(URL(fileURLWithPath: compiler), ["-isysroot", sdk, source.path, "-o", binary.path], timeout: .seconds(30))
        XCTAssertTrue(f.isComplete(compile), String(decoding: compile.stderr, as: UTF8.self))
        // Seatbelt can allow socket creation while denying actual networking.
        // Only this disposable loopback listener participates in the control.
        let listener = try GitLoopbackListener(); defer { listener.close() }
        let positive = try await f.run(binary, ["network-control", String(listener.port)])
        XCTAssertEqual(positive.stdout, Data("network-connected\n".utf8)); XCTAssertTrue(f.isComplete(positive))
        XCTAssertTrue(listener.acceptOne())
        let args = try NativeGitReadSandbox.probeArgumentsForTesting(executable: binary, repository: f.repo, scratch: f.home,
            arguments: [f.repo.appendingPathComponent("denied-write").path, f.home.appendingPathComponent("allowed-write").path, String(listener.port)])
        let denied = try await f.run(URL(fileURLWithPath: "/usr/bin/sandbox-exec"), args)
        XCTAssertTrue(f.isComplete(denied), "exit=\(String(describing: denied.exitCode)) state=\(denied.snapshot) stderr=\(String(decoding: denied.stderr, as: UTF8.self))")
        XCTAssertEqual(denied.stdout, Data("network=denied fork=denied exec=denied repo=denied scratch=allowed\n".utf8))
        XCTAssertFalse(listener.acceptOne(), "Sandboxed probe must not connect")
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.repo.appendingPathComponent("denied-write").path))
        XCTAssertEqual(try Data(contentsOf: f.home.appendingPathComponent("allowed-write")), Data("ok".utf8))
    }

    func testSandboxRefusesOverlapsAndPreservesExactLiteralPathBytes() async throws {
        let f = try GitSandboxFixture(); defer { f.removeIfSettled() }
        let tool = try await f.locate()
        XCTAssertThrowsError(try NativeGitReadSandbox.prepare(tool: tool, repository: f.root, scratch: f.home))
        XCTAssertThrowsError(try NativeGitReadSandbox.prepare(tool: tool, repository: f.repo, scratch: f.repo))
        let description = try NativeGitReadSandbox.prepare(tool: tool, repository: f.repo, scratch: f.home)
        for value in ["é.txt", "e\u{301}.txt", ":(glob)*", "-flag", "line\nbreak"] {
            let args = try description.arguments(for: .diff(path: Data(value.utf8), staged: false))
            XCTAssertEqual(Data(try XCTUnwrap(args.last).utf8), Data(value.utf8))
            XCTAssertEqual(args[args.count - 2], "--")
        }
        for path in [Data(), Data([0xff]), Data("/absolute".utf8), Data("a/../b".utf8), Data("a//b".utf8), Data("a\0b".utf8)] {
            XCTAssertThrowsError(try description.arguments(for: .diff(path: path, staged: false)))
        }
        let env = description.environment
        XCTAssertEqual(Set(env.keys), Set(["PATH", "HOME", "TMPDIR", "CFFIXED_USER_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "LANG", "LC_ALL", "GIT_CONFIG_NOSYSTEM", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_OPTIONAL_LOCKS", "GIT_NO_LAZY_FETCH", "GIT_NO_REPLACE_OBJECTS", "GIT_TERMINAL_PROMPT", "GIT_ATTR_NOSYSTEM"]))
        XCTAssertEqual(env["HOME"], f.home.path)
    }

    func testCaseAliasCannotHideRepositoryScratchOverlap() async throws {
        let f = try GitSandboxFixture(); defer { f.removeIfSettled() }
        let tool = try await f.locate()
        let nested = f.repo.appendingPathComponent("private", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let aliased = f.root.appendingPathComponent("REPO/private", isDirectory: true)
        var direct = stat(), alternate = stat()
        XCTAssertEqual(lstat(nested.path, &direct), 0)
        guard lstat(aliased.path, &alternate) == 0, direct.st_dev == alternate.st_dev, direct.st_ino == alternate.st_ino else {
            throw XCTSkip("Disposable filesystem does not provide case aliases")
        }
        XCTAssertThrowsError(try NativeGitReadSandbox.prepare(tool: tool, repository: f.repo, scratch: aliased)) {
            XCTAssertEqual($0 as? NativeGitReadSandbox.Failure, .overlappingScratch)
        }
        _ = try NativeGitReadSandbox.prepare(tool: tool, repository: f.repo, scratch: f.home)
    }

    func testDescriptionRejectsRetargetedDirectoryAndSymlinkScratch() async throws {
        let f = try GitSandboxFixture(); defer { f.removeIfSettled() }
        let tool = try await f.locate()
        let description = try NativeGitReadSandbox.prepare(tool: tool, repository: f.repo, scratch: f.home)
        _ = try description.arguments(for: .status)
        let link = f.root.appendingPathComponent("home-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f.home)
        XCTAssertThrowsError(try NativeGitReadSandbox.prepare(tool: tool, repository: f.repo, scratch: link))
        try FileManager.default.moveItem(at: f.home, to: f.root.appendingPathComponent("old-home"))
        try FileManager.default.createDirectory(at: f.home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        XCTAssertThrowsError(try description.arguments(for: .status)) {
            XCTAssertEqual($0 as? NativeGitReadSandbox.Failure, .invalidDirectory)
        }
        _ = try NativeGitReadSandbox.prepare(tool: tool, repository: f.repo, scratch: f.home)
    }

    private static let probe = #"""
    #include <sys/socket.h>
    #include <sys/wait.h>
    #include <arpa/inet.h>
    #include <stdlib.h>
    #include <unistd.h>
    #include <fcntl.h>
    #include <errno.h>
    #include <stdio.h>
    #include <string.h>
    int main(int argc, char **argv) {
      int control = argc == 3 && strcmp(argv[1], "network-control") == 0;
      if (!control && argc != 4) return 3;
      int s = socket(AF_INET, SOCK_STREAM, 0);
      if (s < 0) return 2;
      struct sockaddr_in peer = {0}; peer.sin_family = AF_INET;
      peer.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
      peer.sin_port = htons((unsigned short)atoi(argv[control ? 2 : 3]));
      int connected = connect(s, (struct sockaddr *)&peer, sizeof(peer)); int ce = errno;
      close(s);
      if (control) { if (connected != 0) return 4; puts("network-connected"); return 0; }
      if (connected != -1 || ce != EPERM) { puts("unexpected connect result"); return 4; }
      int local = socket(AF_INET, SOCK_STREAM, 0);
      if (local < 0) return 2;
      peer.sin_port = 0;
      int bound = bind(local, (struct sockaddr *)&peer, sizeof(peer)); int be = errno;
      close(local);
      if (bound != -1 || be != EPERM) { puts("unexpected bind result"); return 4; }
      pid_t child = fork(); int fe = errno;
      if (child == 0) _exit(5);
      if (child > 0) { int status; waitpid(child, &status, 0); puts("unexpected fork success"); return 5; }
      char *const args[] = {"/usr/bin/true", NULL}; char *const env[] = {NULL};
      int executed = execve(args[0], args, env); int ee = errno;
      int outside = open(argv[1], O_CREAT|O_WRONLY|O_EXCL, 0600); int we = errno;
      if (outside >= 0) { close(outside); puts("unexpected repository write success"); return 6; }
      int scratch = open(argv[2], O_CREAT|O_WRONLY|O_EXCL, 0600);
      if (scratch < 0 || write(scratch, "ok", 2) != 2) return 7;
      close(scratch);
      if (fe != EPERM || executed != -1 || ee != EPERM || we != EPERM) return 8;
      puts("network=denied fork=denied exec=denied repo=denied scratch=allowed");
      return 0;
    }
    """#
}

final class GitSandboxFixture: @unchecked Sendable {
    let root: URL, repo: URL, home: URL, locatorScratch: URL
    private let descriptor: Int32
    private var processes: [NativeOwnedReadProcess] = []
    private(set) var locator: NativeGitToolLocator.Operation?
    init(rootURL: URL? = nil) throws {
        root = rootURL ?? URL(fileURLWithPath: "/private/tmp/FusionGitSandbox-" + UUID().uuidString, isDirectory: true)
        repo = root.appendingPathComponent("repo", isDirectory: true)
        home = root.appendingPathComponent("home", isDirectory: true)
        locatorScratch = root.appendingPathComponent("locator", isDirectory: true)
        for url in [root, repo, home, locatorScratch] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 3 else { throw CocoaError(.fileReadUnknown) }
    }
    deinit { Darwin.close(descriptor) }
    func makeLocator(deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(15)),
                     beforeProbePreparationForTesting: (@Sendable () -> Void)? = nil) throws -> NativeGitToolLocator.Operation {
        let fd = open(locatorScratch.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC); defer { Darwin.close(fd) }
        let operation = try NativeGitToolLocator.Operation(scratch: locatorScratch, cwdDescriptor: fd, lifetime: GitFixtureLifetime(), deadline: deadline, beforeProbePreparationForTesting: beforeProbePreparationForTesting)
        locator = operation; return operation
    }
    func locate() async throws -> NativeGitToolLocator.Tool {
        let operation = try makeLocator()
        let outcome = await operation.result()
        guard case .ready(let tool) = outcome else {
            XCTFail("Installed trusted Git discovery/probes failed at \(operation.diagnosticStage): \(outcome)"); throw CocoaError(.featureUnsupported)
        }
        return tool
    }
    func setupRepository(_ tool: NativeGitToolLocator.Tool) async throws {
        let result = try await git(tool, ["init", "--quiet", "-b", "main", repo.path])
        XCTAssertTrue(isComplete(result), String(decoding: result.stderr, as: UTF8.self))
    }
    @discardableResult
    func git(_ tool: NativeGitToolLocator.Tool, _ arguments: [String]) async throws -> NativeOwnedReadProcess.Capture {
        let result = try await run(tool.executable, NativeGitReadSandbox.commonArguments(repository: repo) + arguments)
        XCTAssertTrue(isComplete(result), String(decoding: result.stderr, as: UTF8.self)); return result
    }
    func read(_ description: NativeGitReadSandbox.Description, _ command: NativeGitReadSandbox.Command) async throws -> NativeOwnedReadProcess.Capture {
        try description.revalidate()
        let result = try await run(description.executable, description.arguments(for: command), environment: description.environment)
        XCTAssertTrue(isComplete(result), String(decoding: result.stderr, as: UTF8.self)); return result
    }
    func rawSandboxGit(_ tool: NativeGitToolLocator.Tool, _ arguments: [String]) async throws -> NativeOwnedReadProcess.Capture {
        let args = try NativeGitReadSandbox.probeArgumentsForTesting(executable: tool.executable, repository: repo, scratch: home,
            arguments: NativeGitReadSandbox.commonArguments(repository: repo) + arguments)
        return try await run(tool.sandboxExecutable, args)
    }
    func run(_ executable: URL, _ arguments: [String], environment: [String: String]? = nil,
             timeout: Duration = .seconds(10)) async throws -> NativeOwnedReadProcess.Capture {
        let repoFD = open(repo.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC); defer { Darwin.close(repoFD) }
        let process = try NativeOwnedReadProcess.launch(executable: executable, arguments: arguments, cwdDescriptor: executable.path == "/usr/bin/sandbox-exec" ? repoFD : descriptor,
            environment: environment ?? NativeGitReadSandbox.environment(scratch: home), lifetime: GitFixtureLifetime(),
            admission: .init(deadline: .now.advanced(by: timeout)))
        processes.append(process)
        guard case .settled(let capture) = await process.result() else {
            XCTFail("Fixture cleanup incomplete; retain directory and owner"); throw CocoaError(.fileReadUnknown)
        }
        return capture
    }
    func isComplete(_ value: NativeOwnedReadProcess.Capture) -> Bool {
        value.snapshot.termination == .exited && value.exitCode == 0 && value.stderr.isEmpty &&
        value.snapshot.stdoutEOF && value.snapshot.stderrEOF && value.snapshot.readersClosed && value.snapshot.process == .confirmed
    }
    func removeIfSettled() {
        locator?.cancel() // Also synchronously retires a never-started owner.
        guard locator == nil || locator?.isSettled == true else { return }
        guard processes.allSatisfy({ $0.snapshot.cleanup == .settled }) else { return }
        try? FileManager.default.removeItem(at: root)
    }
}
private final class GitFixtureLifetime: @unchecked Sendable {}
private extension Data {
    func containsBytes(_ other: Data) -> Bool { range(of: other) != nil }
}

private final class GitLoopbackListener {
    private var fd: Int32
    let port: UInt16
    init() throws {
        let listeningFD = socket(AF_INET, SOCK_STREAM, 0)
        fd = listeningFD
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listeningFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0, listen(fd, 4) == 0 else { Darwin.close(fd); throw CocoaError(.fileReadUnknown) }
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listeningFD, $0, &size) }
        }
        guard named == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { Darwin.close(fd); throw CocoaError(.fileReadUnknown) }
        port = UInt16(bigEndian: address.sin_port)
    }
    func acceptOne() -> Bool {
        let connection = accept(fd, nil, nil)
        guard connection >= 0 else { return false }
        Darwin.close(connection); return true
    }
    func close() { if fd >= 0 { Darwin.close(fd); fd = -1 } }
    deinit { close() }
}
