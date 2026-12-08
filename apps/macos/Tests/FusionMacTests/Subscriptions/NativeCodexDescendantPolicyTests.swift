import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexDescendantPolicyTests: XCTestCase {
    func testExactAccountProfileDeniesForkAndPosixSpawnWithPositiveControl() throws {
        guard ProcessInfo.processInfo.environment["FUSION_TEST_CODEX_INITIALIZE_ONLY"] == "1" else {
            throw XCTSkip("Set FUSION_TEST_CODEX_INITIALIZE_ONLY=1 for compiled descendant policy fixture.")
        }
        let root = URL(fileURLWithPath: "/private/tmp/fusion-codex-descendant-policy-" + UUID().uuidString)
        let launch = try NativeCodexAccountLaunch.prepare(stateRoot: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = launch.directory.appendingPathComponent("fork-probe.c")
        let executable = launch.directory.appendingPathComponent("fork-probe")
        try Data(Self.probe.utf8).write(to: source)
        let compilation = try run(URL(fileURLWithPath: "/usr/bin/cc"), [source.path, "-o", executable.path], launch: launch, customEnvironment: false)
        XCTAssertEqual(compilation.0, 0, compilation.1)
        guard compilation.0 == 0 else { return }
        let index = try XCTUnwrap(launch.arguments.firstIndex(of: NativeCodexAccountLaunch.executable.path))
        let sandbox = try run(URL(fileURLWithPath: "/usr/bin/sandbox-exec"), Array(launch.arguments[..<index]) + [executable.path], launch: launch)
        let control = try run(executable, [], launch: launch)
        XCTAssertEqual(sandbox.0, 0); XCTAssertEqual(sandbox.1, "fork=1 spawn=1\n")
        XCTAssertEqual(control.0, 0); XCTAssertEqual(control.1, "fork=0 spawn=0\n")
    }
    private func run(_ executable: URL, _ arguments: [String], launch: NativeCodexAccountLaunch,
        customEnvironment: Bool = true) throws -> (Int32, String) {
        let process = Process(), output = Pipe()
        process.executableURL = executable; process.arguments = arguments
        process.currentDirectoryURL = launch.directory
        if customEnvironment { process.environment = launch.environment }
        process.standardOutput = output; process.standardError = output
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        return (process.terminationStatus, String(decoding: bytes, as: UTF8.self))
    }
    private static let probe = #"""
    #include <errno.h>
    #include <stdio.h>
    #include <spawn.h>
    #include <sys/wait.h>
    #include <unistd.h>
    int main(void) {
        pid_t p = fork(); int f = errno;
        if (p == 0) _exit(0);
        if (p > 0) waitpid(p, NULL, 0);
        char *argv[] = {"true", NULL}; char *env[] = {NULL};
        pid_t child; int s = posix_spawn(&child, "/usr/bin/true", NULL, NULL, argv, env);
        if (s == 0) waitpid(child, NULL, 0);
        printf("fork=%d spawn=%d\n", p < 0 ? f : 0, s);
        return 0;
    }
    """#
}
