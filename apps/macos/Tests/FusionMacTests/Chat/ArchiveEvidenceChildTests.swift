import Darwin
import Foundation
import XCTest

final class ArchiveEvidenceChildTests: XCTestCase {
    func testPreservesExitStatusEnvironmentAndBothOutputStreams() async throws {
        try await withLog { log, url in
            let status = try await runArchiveEvidenceChild(
                executable: "/bin/sh",
                arguments: ["-c", "printf '%s\\n' \"$FUSION_CHILD_VALUE\"; printf 'stderr\\n' >&2; exit 7"],
                environment: ["FUSION_CHILD_VALUE": "literal value"], log: log, timeout: 5
            )
            XCTAssertEqual(status & 0x7f, 0)
            XCTAssertEqual((status >> 8) & 0xff, 7)
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "literal value\nstderr\n")
        }
    }

    func testDeadlineKillsAndReapsBeforeReturning() async throws {
        try await withLog { log, url in
            do {
                _ = try await runArchiveEvidenceChild(
                    executable: "/bin/sh", arguments: ["-c", "echo $$; exec /bin/sleep 60"],
                    environment: [:], log: log, timeout: 2
                )
                XCTFail("sleep child completed before deadline")
            } catch let error as POSIXError {
                XCTAssertEqual(error.code, .ETIMEDOUT)
            }
            try assertReaped(url)
        }
    }

    func testCancellationKillsAndReapsBeforeReturning() async throws {
        try await withLog { log, url in
            let task = Task {
                try await runArchiveEvidenceChild(
                    executable: "/bin/sh", arguments: ["-c", "echo $$; exec /bin/sleep 60"],
                    environment: [:], log: log, timeout: 30
                )
            }
            do {
                let deadline = ProcessInfo.processInfo.systemUptime + 5
                while try Data(contentsOf: url).isEmpty,
                      ProcessInfo.processInfo.systemUptime < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertFalse(try Data(contentsOf: url).isEmpty, "child never reached readiness")
                task.cancel()
                do {
                    _ = try await task.value
                    XCTFail("cancelled child returned success")
                } catch is CancellationError {}
                try assertReaped(url)
            } catch {
                task.cancel()
                _ = try? await task.value
                throw error
            }
        }
    }

    private func assertReaped(_ url: URL) throws {
        let text = try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try XCTUnwrap(pid_t(text))
        guard pid > 0 else { throw POSIXError(.EINVAL) }
        var status: Int32 = 0
        let waited = Darwin.waitpid(pid, &status, WNOHANG)
        let error = errno
        XCTAssertEqual(waited, -1)
        XCTAssertEqual(error, ECHILD)
    }

    private func withLog(_ body: (FileHandle, URL) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("archive-child-\(UUID().uuidString).log")
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data()))
        defer { try? FileManager.default.removeItem(at: url) }
        let log = try FileHandle(forWritingTo: url)
        defer { try? log.close() }
        try await body(log, url)
    }
}
