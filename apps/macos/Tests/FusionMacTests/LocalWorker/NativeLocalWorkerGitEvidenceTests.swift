import CryptoKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeLocalWorkerGitEvidenceTests: XCTestCase {
    private let oid = String(repeating: "a", count: 40)

    func testCapturesOnlyFixedHeadStatusAndDiffFromExactPrivateDescriptor() async throws {
        let fixture = try await EvidenceFixture.make()
        defer { fixture.removeIfSettled() }
        let status = Data("# branch.oid \(oid)\0# branch.head \(fixture.branch)\0? changed.txt\0".utf8)
        let diff = Data("diff --git a/changed.txt b/changed.txt\n+review\n".utf8)
        let launcher = EvidenceLauncher(outputs: [Data("\(oid)\n".utf8), status, diff])
        let operation = NativeLocalWorkerGitEvidence(sandbox: fixture.sandbox, launcher: launcher.launch)

        let evidence: NativeLocalWorkerGitEvidence.Evidence
        switch await operation.result() {
        case .captured(let value): evidence = value
        case .failed(let failure): XCTFail("Unexpected evidence failure: \(failure)"); return
        case .cleanupIncomplete(let failure): XCTFail("Unexpected cleanup failure: \(failure)"); return
        }

        XCTAssertEqual(evidence.head, oid)
        XCTAssertEqual(evidence.statusBytes, status)
        XCTAssertEqual(evidence.status.entries.map(\.path.bytes), [Data("changed.txt".utf8)])
        XCTAssertEqual(evidence.diff, diff)
        XCTAssertEqual(evidence.digest, Self.digest(status: status, diff: diff))

        let requests = launcher.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertTrue(requests.allSatisfy { $0.cwdDescriptor == fixture.checkout.descriptor })
        XCTAssertTrue(requests.allSatisfy { $0.executable == fixture.tool.sandboxExecutable })
        XCTAssertEqual(requests.map(\.stdoutLimit), [
            NativeLocalWorkerGitEvidence.maximumHeadBytes,
            NativeLocalWorkerGitEvidence.maximumStatusBytes,
            NativeLocalWorkerGitEvidence.maximumDiffBytes,
        ])
        XCTAssertTrue(requests[0].arguments.contains("rev-parse"))
        XCTAssertTrue(requests[1].arguments.contains("status"))
        XCTAssertTrue(requests[2].arguments.contains("diff"))
        XCTAssertFalse(requests.flatMap(\.arguments).contains("checkout"))
        XCTAssertTrue(requests.allSatisfy { $0.environment["GIT_TERMINAL_PROMPT"] == "0" })
    }

    func testRejectsNonStrictProcessSettlementBeforeParsingHead() async throws {
        let fixture = try await EvidenceFixture.make()
        defer { fixture.removeIfSettled() }
        let launcher = EvidenceLauncher(outputs: [Data("\(oid)\n".utf8)], mutate: { capture in
            .init(
                completedNormally: capture.completedNormally,
                cleanupSettled: capture.cleanupSettled,
                ownershipConfirmed: capture.ownershipConfirmed,
                exitCode: capture.exitCode,
                stdoutEOF: capture.stdoutEOF,
                stderrEOF: capture.stderrEOF,
                readersClosed: false,
                stdout: capture.stdout,
                stderr: capture.stderr,
                observedStdoutBytes: capture.observedStdoutBytes,
                observedStderrBytes: capture.observedStderrBytes
            )
        })
        let operation = NativeLocalWorkerGitEvidence(sandbox: fixture.sandbox, launcher: launcher.launch)

        let outcome = await operation.result()
        XCTAssertEqual(outcome.failure, .gitExecutionFailed)
        XCTAssertEqual(launcher.requests.count, 1)
    }

    func testRejectsMalformedOrMismatchedStatusWithoutRequestingDiff() async throws {
        let fixture = try await EvidenceFixture.make()
        defer { fixture.removeIfSettled() }
        let other = String(repeating: "b", count: 40)
        let status = Data("# branch.oid \(other)\0# branch.head \(fixture.branch)\0".utf8)
        let launcher = EvidenceLauncher(outputs: [Data("\(oid)\n".utf8), status])
        let operation = NativeLocalWorkerGitEvidence(sandbox: fixture.sandbox, launcher: launcher.launch)

        let outcome = await operation.result()
        XCTAssertEqual(outcome.failure, .malformedGitEvidence)
        XCTAssertEqual(launcher.requests.count, 2)
        XCTAssertFalse(launcher.requests.flatMap(\.arguments).contains("diff"))
    }

    func testRetainsIncompleteOriginalProcessAndDoesNotAdvance() async throws {
        let fixture = try await EvidenceFixture.make()
        defer { fixture.removeIfSettled() }
        let launcher = EvidenceLauncher(outputs: [Data("\(oid)\n".utf8)], incomplete: true)
        let operation = NativeLocalWorkerGitEvidence(sandbox: fixture.sandbox, launcher: launcher.launch)

        switch await operation.result() {
        case .cleanupIncomplete(let failure): XCTAssertEqual(failure, .cleanupIncomplete)
        case .captured: XCTFail("Incomplete process published Git evidence")
        case .failed(let failure): XCTFail("Incomplete cleanup was collapsed to \(failure)")
        }
        XCTAssertEqual(launcher.requests.count, 1)
        let drained = await operation.drain()
        XCTAssertFalse(drained)
    }

    private static func digest(status: Data, diff: Data) -> String {
        var bytes = Data("fusion.local-worker.git-evidence-v1\0".utf8)
        for value in [status, diff] {
            var count = UInt64(value.count).bigEndian
            withUnsafeBytes(of: &count) { bytes.append(contentsOf: $0) }
            bytes.append(value)
        }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

private final class EvidenceLauncher: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: [Data]
    private var recorded: [NativeLocalWorkerGitEvidence.LaunchRequest] = []
    private let mutate: @Sendable (NativeLocalWorkerGitEvidence.ProcessCapture) -> NativeLocalWorkerGitEvidence.ProcessCapture
    private let incomplete: Bool

    init(
        outputs: [Data],
        mutate: @escaping @Sendable (NativeLocalWorkerGitEvidence.ProcessCapture) -> NativeLocalWorkerGitEvidence.ProcessCapture = { $0 },
        incomplete: Bool = false
    ) {
        remaining = outputs
        self.mutate = mutate
        self.incomplete = incomplete
    }

    var requests: [NativeLocalWorkerGitEvidence.LaunchRequest] { lock.withLock { recorded } }

    func launch(
        _ request: NativeLocalWorkerGitEvidence.LaunchRequest,
        _: NativeLocalWorkerGitEvidence
    ) throws -> NativeLocalWorkerGitEvidence.RunningProcess {
        let output: Data = try lock.withLock {
            recorded.append(request)
            guard !remaining.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            return remaining.removeFirst()
        }
        let initial = NativeLocalWorkerGitEvidence.ProcessCapture(
            completedNormally: true,
            cleanupSettled: !incomplete,
            ownershipConfirmed: true,
            exitCode: 0,
            stdoutEOF: true,
            stderrEOF: true,
            readersClosed: true,
            stdout: output,
            stderr: Data(),
            observedStdoutBytes: UInt64(output.count),
            observedStderrBytes: 0
        )
        let capture = mutate(initial)
        return .init(
            result: { [incomplete] in incomplete ? .incomplete(capture) : .settled(capture) },
            cancel: {},
            isSettled: { [incomplete] in !incomplete }
        )
    }
}

private final class EvidenceFixture: @unchecked Sendable {
    let git: GitSandboxFixture
    let tool: NativeGitToolLocator.Tool
    let parent: NativeLocalWorkerPrivateCheckoutParent
    let checkout: NativeLocalWorkerPrivateCheckout
    let sandbox: NativeLocalWorkerGitSandbox.Description
    let scratch: URL
    let branch: String

    static func make() async throws -> EvidenceFixture {
        let git = try GitSandboxFixture()
        let tool = try await git.locate()
        try await git.setupRepository(tool)
        try Data("base\n".utf8).write(to: git.repo.appendingPathComponent("README.md"))
        _ = try await git.git(tool, ["add", "--", "README.md"])
        _ = try await git.git(tool, [
            "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
            "-c", "commit.gpgsign=false", "commit", "--quiet", "-m", "base",
        ])

        let privateRoot = git.root.appendingPathComponent("private", isDirectory: true)
        let scratch = git.root.appendingPathComponent("evidence-scratch", isDirectory: true)
        for directory in [privateRoot, scratch] {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        }
        let parent = try NativeLocalWorkerPrivateCheckoutParent.open(root: privateRoot)
        let descriptor = Darwin.open(git.repo.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { Darwin.close(descriptor) }
        let taskID = UUID()
        let snapshot = try NativeLocalWorkerTaskSnapshot.create(
            taskID: taskID,
            sourceDescriptor: descriptor,
            privateParentDescriptor: parent.descriptor
        )
        let checkout = try NativeLocalWorkerPrivateCheckout.open(parent: parent, snapshot: snapshot)
        let sandbox = try NativeLocalWorkerGitSandbox.prepare(tool: tool, checkout: checkout, scratch: scratch)
        return .init(
            git: git, tool: tool, parent: parent, checkout: checkout,
            sandbox: sandbox, scratch: scratch,
            branch: NativeLocalWorkerTaskSnapshot.branchName(for: taskID)
        )
    }

    private init(
        git: GitSandboxFixture,
        tool: NativeGitToolLocator.Tool,
        parent: NativeLocalWorkerPrivateCheckoutParent,
        checkout: NativeLocalWorkerPrivateCheckout,
        sandbox: NativeLocalWorkerGitSandbox.Description,
        scratch: URL,
        branch: String
    ) {
        self.git = git
        self.tool = tool
        self.parent = parent
        self.checkout = checkout
        self.sandbox = sandbox
        self.scratch = scratch
        self.branch = branch
    }

    func removeIfSettled() { git.removeIfSettled() }
}

private extension NativeLocalWorkerGitEvidence.Outcome {
    var failure: NativeLocalWorkerGitEvidence.Failure? {
        switch self {
        case .captured: nil
        case .failed(let failure), .cleanupIncomplete(let failure): failure
        }
    }
}
