import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeGitSelectedReadOperationTests: XCTestCase {
    func testRealPartiallyStagedFileUsesDistinctFreshLeasesAndExactScopes() async throws {
        let f = try Fixture(); defer { f.remove() }
        try await f.initialize()
        try f.write("file.txt", "base\n"); try await f.commitAll()
        try f.write("file.txt", "staged\n"); try await f.command(["add", "--", "file.txt"])
        try f.write("file.txt", "working\n")
        let status = try await f.status()
        let index = try Data(contentsOf: f.url(".git/index")), config = try Data(contentsOf: f.url(".git/config"))
        for (scope, removed, added) in [(NativeGitPreviewScope.staged, "base", "staged"), (.workingTree, "staged", "working")] {
            let anchor = try f.anchor(status, path: "file.txt", scope: scope)
            let operation = try f.operation(anchor)
            let receipt = try await preview(operation)
            let text = try text(receipt.payload)
            XCTAssertTrue(text.rawBytes.range(of: Data("-\(removed)\n".utf8)) != nil)
            XCTAssertTrue(text.rawBytes.range(of: Data("+\(added)\n".utf8)) != nil)
            XCTAssertEqual(receipt.anchor, anchor); XCTAssertEqual(receipt.selection, f.selection)
            XCTAssertEqual(receipt.operationID, operation.operationID)
            XCTAssertEqual(receipt.generation, operation.generation)
            XCTAssertNotEqual(receipt.operationID, status.operationID)
            XCTAssertTrue(operation.isSettled)
        }
        XCTAssertEqual(try Data(contentsOf: f.url(".git/index")), index)
        XCTAssertEqual(try Data(contentsOf: f.url(".git/config")), config)
        XCTAssertEqual(try Data(contentsOf: f.url("file.txt")), Data("working\n".utf8))
        XCTAssertEqual(f.budget.snapshot().reservations, 0)
    }

    func testUnbornStagedAndLiteralTabNewlinePathDoNotCreateEmptyTree() async throws {
        let f = try Fixture(); defer { f.remove() }; try await f.initialize()
        let name = "-literal\tline\nfile.txt"
        try f.write(name, "new without newline"); try await f.command(["add", "--", name])
        let status = try await f.status(); XCTAssertEqual(status.status.head, .unborn)
        let anchor = try f.anchor(status, path: name, scope: .staged)
        let receipt = try await preview(f.operation(anchor))
        XCTAssertEqual(receipt.anchor.entry.path.bytes, Data(name.utf8))
        let raw = try text(receipt.payload).rawBytes
        XCTAssertNotNil(raw.range(of: Data("+new without newline\n".utf8)))
        XCTAssertNotNil(raw.range(of: Data("\\ No newline at end of file".utf8)))
        let description = try NativeGitReadSandbox.prepare(tool: XCTUnwrap(f.tool), repository: f.git.repo, scratch: f.git.home)
        for command in [NativeGitReadSandbox.Command.diffSummary(path: Data(name.utf8), staged: true), .diff(path: Data(name.utf8), staged: true)] {
            let argv = try description.arguments(for: command)
            XCTAssertEqual(argv[argv.count - 2], "--"); XCTAssertEqual(Data(try XCTUnwrap(argv.last).utf8), Data(name.utf8))
            XCTAssertTrue(argv.contains("--cached")); XCTAssertTrue(argv.contains("--no-relative"))
            XCTAssertTrue(argv.contains("--no-textconv")); XCTAssertTrue(argv.contains("--no-ext-diff"))
        }
    }

    func testUntrackedCompleteEmptyAndNonTextAreNativePreviewsWithoutDiffCommands() async throws {
        let f = try Fixture(); defer { f.remove() }; try await f.initialize()
        let files = [("empty", Data()), ("controls", Data("a\u{1b}[31m\u{202e}\tend\n".utf8)),
                     ("invalid", Data([255, 254])), ("nul", Data([65, 0, 66]))]
        for (name, bytes) in files { try bytes.write(to: f.url(name)) }
        let status = try await f.status()
        for (name, bytes) in files {
            let phases = Phases()
            let operation = try f.operation(f.anchor(status, path: name, scope: .untracked), hooks: .init(checkpoint: { phases.append($0) }))
            let receipt = try await preview(operation)
            if name == "invalid" || name == "nul" { XCTAssertEqual(receipt.payload, .nonText) }
            else {
                let value = try text(receipt.payload); XCTAssertEqual(value.rawBytes, bytes)
                if name == "controls" { XCTAssertEqual(value.displayText, "a\\u{1B}[31m\\u{202E} end\n") }
            }
            XCTAssertFalse(phases.values.contains(.summary)); XCTAssertFalse(phases.values.contains(.patch))
            XCTAssertTrue(phases.values.contains(.revalidatingStatus))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.url(".git/index").path))
    }

    func testTrackedDeletionWithMissingParentAndStagedDeletionRemainTextDiffs() async throws {
        let f = try Fixture(); defer { f.remove() }; try await f.initialize()
        try FileManager.default.createDirectory(at: f.url("nested"), withIntermediateDirectories: false)
        try f.write("nested/file", "deleted\n"); try await f.commitAll()
        try FileManager.default.removeItem(at: f.url("nested"))
        let working = try await f.status()
        let first = try await preview(f.operation(f.anchor(working, path: "nested/file", scope: .workingTree)))
        XCTAssertNotNil(try text(first.payload).rawBytes.range(of: Data("-deleted\n".utf8)))
        try await f.command(["add", "-u"])
        let staged = try await f.status()
        let second = try await preview(f.operation(f.anchor(staged, path: "nested/file", scope: .staged)))
        XCTAssertNotNil(try text(second.payload).rawBytes.range(of: Data("-deleted\n".utf8)))
    }

    func testBinaryAndModeOnlyChangesAreExplicitWithoutFakeEmptyText() async throws {
        let f = try Fixture(); defer { f.remove() }; try await f.initialize()
        try Data([0, 1, 2]).write(to: f.url("binary")); try f.write("mode", "same\n"); try await f.commitAll()
        try Data([0, 3, 4]).write(to: f.url("binary")); XCTAssertEqual(chmod(f.url("mode").path, 0o755), 0)
        var status = try await f.status()
        let binary = try await preview(f.operation(f.anchor(status, path: "binary", scope: .workingTree)))
        XCTAssertEqual(binary.payload, .binary)
        let mode = try await preview(f.operation(f.anchor(status, path: "mode", scope: .workingTree)))
        XCTAssertEqual(mode.payload, .metadataOnly)
        try await f.command(["add", "--", "mode"])
        status = try await f.status()
        let staged = try await preview(f.operation(f.anchor(status, path: "mode", scope: .staged)))
        XCTAssertEqual(staged.payload, .metadataOnly)
    }

    func testSettledPatchOutputOverflowDoesNotPublishPartialBytes() async throws {
        let f = try Fixture(); defer { f.remove() }; try await f.initialize()
        try Data(repeating: 65, count: 700_000).write(to: f.url("large")); try await f.commitAll()
        try Data(repeating: 66, count: 700_000).write(to: f.url("large"))
        let status = try await f.status(), phases = Phases()
        let operation = try f.operation(f.anchor(status, path: "large", scope: .workingTree), hooks: .init(checkpoint: { phases.append($0) }))
        let result = try await preview(operation)
        XCTAssertEqual(result.payload, .tooLarge)
        XCTAssertTrue(phases.values.contains(.revalidatingStatus)); XCTAssertTrue(operation.isSettled)
        XCTAssertEqual(f.budget.snapshot().reservations, 0)
    }

    func testLargeNativeReadAndGrowthAfterCaptureFailInsteadOfPublishingPreview() async throws {
        let f = try Fixture(); defer { f.remove() }; try await f.initialize()
        try Data(repeating: 65, count: NativeGitSelectedFileObservation.maximumBytes + 1).write(to: f.url("large"))
        let untracked = try await f.status()
        let tooLarge = try f.operation(f.anchor(untracked, path: "large", scope: .untracked))
        assertFailure(await tooLarge.result(), .tooLarge); XCTAssertTrue(tooLarge.isSettled)
        try f.write("file", "base\n"); try await f.command(["add", "--", "file"])
        try f.write("file", "edit\n")
        let status = try await f.status(), url = f.url("file")
        let operation = try f.operation(f.anchor(status, path: "file", scope: .workingTree), hooks: .init(checkpoint: { phase in
            if phase == .summary { try! Data(repeating: 66, count: NativeGitSelectedFileObservation.maximumBytes + 1).write(to: url) }
        }))
        assertFailure(await operation.result(), .tooLarge); XCTAssertTrue(operation.isSettled)
    }

    func testSameXYContentChangedDuringFinalStatusIsRejectedButFreshContentIsAllowed() async throws {
        let f = try Fixture(); defer { f.remove() }; try await f.initialize()
        try f.write("file", "base\n"); try await f.commitAll(); try f.write("file", "first\n")
        let status = try await f.status(), anchor = try f.anchor(status, path: "file", scope: .workingTree)
        // Status is a selection anchor, not a promise to reconstruct its old bytes.
        try f.write("file", "fresh\n")
        let fresh = try await preview(f.operation(anchor))
        XCTAssertNotNil(try text(fresh.payload).rawBytes.range(of: Data("+fresh\n".utf8)))
        let url = f.url("file")
        let raced = try f.operation(anchor, hooks: .init(checkpoint: { phase in
            if phase == .revalidatingStatus { try! Data("other\n".utf8).write(to: url) }
        }))
        assertFailure(await raced.result(), .repositoryChanged); XCTAssertTrue(raced.isSettled)
    }

    func testStaleEntryHeadAndForeignSelectionNeverAcquirePreviewAuthority() async throws {
        let f = try Fixture(); defer { f.remove() }; try await f.initialize()
        try f.write("file", "base\n"); try await f.commitAll()
        let oldHead = try Data(contentsOf: f.url(".git/refs/heads/main"))
        try f.write("file", "next\n"); try await f.commitAll(); try f.write("file", "work\n")
        let status = try await f.status(), anchor = try f.anchor(status, path: "file", scope: .workingTree)
        let ref = f.url(".git/refs/heads/main"), headFile = try Data(contentsOf: f.url(".git/HEAD"))
        let moved = try f.operation(anchor, hooks: .init(checkpoint: { phase in
            if phase == .revalidatingStatus { try! oldHead.write(to: ref) }
        }))
        assertFailure(await moved.result(), .repositoryChanged)
        XCTAssertEqual(try Data(contentsOf: f.url(".git/HEAD")), headFile, "A symbolic HEAD file alone cannot observe loose ref movement")
        try await f.command(["add", "--", "file"])
        let stale = try f.operation(anchor); assertFailure(await stale.result(), .repositoryChanged)
        let foreign = try Fixture(); defer { foreign.remove() }
        let phases = Phases()
        let wrong = try foreign.operation(anchor, hooks: .init(checkpoint: { phases.append($0) }))
        assertFailure(await wrong.result(), .accessRevoked)
        XCTAssertFalse(phases.values.contains(.locating)); XCTAssertTrue(wrong.isSettled)
    }

    func testRealSymlinkWrongScopeAndSyntheticNonUTF8SelectionsAreRefusedBeforeLaunch() async throws {
        let f = try Fixture(); defer { f.remove() }; try await f.initialize()
        try f.write("normal", "content\n")
        try FileManager.default.createSymbolicLink(atPath: f.url("link").path, withDestinationPath: "normal")
        try await f.command(["add", "--", "link"])
        let status = try await f.status()
        // This APFS volume refuses an invalid-UTF8 directory entry. Feed the
        // actual Core porcelain parser explicit raw bytes for the admission
        // negative, without claiming a real filesystem name was created.
        var wire = Data("# branch.oid (initial)\0# branch.head main\0? ".utf8)
        wire.append(255); wire.append(0)
        let parsed = try GitStatusParser.parse(wire)
        let nonUTF8 = NativeGitPreviewSelection(statusOperationID: status.operationID,
            statusGeneration: status.generation, sessionID: f.sessionID, paneID: f.paneID,
            project: f.selection, entry: try XCTUnwrap(parsed.entries.first),
            head: status.status.head, branch: status.status.branch, scope: .untracked)
        XCTAssertEqual(nonUTF8.entry.path.bytes, Data([255]))
        let anchors = [try f.anchor(status, path: "link", scope: .staged), nonUTF8,
                       try f.anchor(status, path: "normal", scope: .staged)]
        for anchor in anchors {
            let phases = Phases()
            let checked = try f.operation(anchor, hooks: .init(checkpoint: { phases.append($0) }))
            assertFailure(await checked.result(), .unsupportedRepository)
            XCTAssertFalse(phases.values.contains(.locating)); XCTAssertTrue(checked.isSettled)
        }
    }

    func testActualUnmergedEntryOnlyPermitsMarkerBearingWorkingFilePreview() async throws {
        let f = try Fixture(); defer { f.remove() }; try await f.initialize()
        try f.write("conflict", "base\n"); try await f.commitAll()
        try await f.command(["checkout", "--quiet", "-b", "other"])
        try f.write("conflict", "other\n"); try await f.commitAll()
        try await f.command(["checkout", "--quiet", "main"])
        try f.write("conflict", "main\n"); try await f.commitAll()
        try await f.command(["merge", "--no-commit", "other"], expectedExit: 1)
        let status = try await f.status()
        XCTAssertEqual(status.status.entries.first?.kind, .unmerged)
        let working = try await preview(f.operation(f.anchor(status, path: "conflict", scope: .workingTree)))
        let content = try text(working.payload)
        XCTAssertTrue(NativeGitConflictDocument.hasMarkers(String(decoding: content.rawBytes, as: UTF8.self)))
        XCTAssertEqual(working.mutationBinding?.file?.bytes, content.rawBytes)
        for scope in [NativeGitPreviewScope.staged, .untracked] {
            let operation = try f.operation(f.anchor(status, path: "conflict", scope: scope))
            assertFailure(await operation.result(), .unsupportedRepository)
        }
        let foreign = try Fixture(); defer { foreign.remove() }
        let wrong = try foreign.operation(f.anchor(status, path: "conflict", scope: .workingTree))
        assertFailure(await wrong.result(), .accessRevoked)
    }

    func testCancelAtPreviewBoundaryRetainsLeaseAndNoLateResultCanPublish() async throws {
        let f = try Fixture(); defer { f.remove() }; try await f.initialize()
        try f.write("file", "base\n"); try await f.command(["add", "--", "file"]); try f.write("file", "work\n")
        let status = try await f.status(), anchor = try f.anchor(status, path: "file", scope: .workingTree)
        let lease = try f.lease(), entered = expectation(description: "patch admission held")
        let gate = DispatchSemaphore(value: 0); defer { gate.signal() }
        let operation = f.operation(anchor, lease: lease, hooks: .init(checkpoint: { phase in
            if phase == .patch {
                entered.fulfill()
                if gate.wait(timeout: .now() + 5) != .success { XCTFail("Patch gate expired") }
            }
        }))
        let first = Task { await operation.result() }, second = Task { await operation.result() }
        await fulfillment(of: [entered], timeout: 5)
        operation.cancel(); XCTAssertFalse(operation.isSettled)
        let before = await lease.counts(); XCTAssertEqual(before.close, 0)
        gate.signal()
        assertFailure(await first.value, .cancelled); assertFailure(await second.value, .cancelled)
        XCTAssertTrue(operation.isSettled)
        let after = await lease.counts(); XCTAssertEqual(after.claim, 1); XCTAssertEqual(after.close, 1)
    }

    func testPrecancelledPreviewClaimsOnlyForClosingAndActualPatchReadErrorSettles() async throws {
        let f = try Fixture(); defer { f.remove() }; try await f.initialize()
        try f.write("file", "base\n"); try await f.command(["add", "--", "file"]); try f.write("file", "edit\n")
        let status = try await f.status(), anchor = try f.anchor(status, path: "file", scope: .workingTree)
        let phases = Phases(), lease = try f.lease()
        let cancelled = f.operation(anchor, lease: lease, hooks: .init(checkpoint: { phases.append($0) }))
        cancelled.cancel(); assertFailure(await cancelled.result(), .cancelled)
        XCTAssertFalse(phases.values.contains(.locating))
        let counts = await lease.counts(); XCTAssertEqual(counts.claim, 1); XCTAssertEqual(counts.validate, 0); XCTAssertEqual(counts.close, 1)
        let failing = try f.operation(anchor, hooks: .init(checkpoint: { phases.append($0) }, process: .init(readBytes: { stream, fd, buffer, count in
            if phases.values.last == .patch && stream == .stdout { errno = EIO; return -1 }
            return Darwin.read(fd, buffer, count)
        })))
        assertFailure(await failing.result(), .commandFailed); XCTAssertTrue(failing.isSettled)
    }

    func testCompletedPreviewCannotEscapeUnknownScratchCleanupOrReplayOnRetry() async throws {
        let f = try Fixture(); defer { f.remove() }; try await f.initialize(); try f.write("file", "untracked\n")
        let status = try await f.status(), anchor = try f.anchor(status, path: "file", scope: .untracked)
        let phases = Phases(), blocker = Blocker()
        let operation = try f.operation(anchor, hooks: .init(checkpoint: { phases.append($0) }, scratchCreated: { blocker.create($0) }))
        let resultStart = ContinuousClock.now
        let firstOutcome = await operation.result(), resultElapsed = resultStart.duration(to: .now)
        guard case .cleanupIncomplete(.cleanupFailed) = firstOutcome else {
            return XCTFail("Unknown scratch must retain the owner: outcome=\(firstOutcome), result elapsed=\(resultElapsed), phases=\(phases.values)")
        }
        XCTAssertFalse(operation.isSettled); XCTAssertEqual(try blocker.bytes(), Data("retained".utf8))
        let before = phases.values
        try blocker.remove(); let drainStart = ContinuousClock.now
        let drained = await operation.drain(), drainElapsed = drainStart.duration(to: .now)
        XCTAssertTrue(drained, "Drain elapsed=\(drainElapsed), phases=\(phases.values)")
        XCTAssertEqual(phases.values.filter { $0 != .cleaning }, before.filter { $0 != .cleaning })
        let retryStart = ContinuousClock.now
        let retryOutcome = await operation.result(), retryElapsed = retryStart.duration(to: .now)
        guard case .cleanupIncomplete = retryOutcome else {
            return XCTFail("Physical cleanup cannot replay or publish the old preview: outcome=\(retryOutcome), result elapsed=\(resultElapsed), drain elapsed=\(drainElapsed), retry elapsed=\(retryElapsed), phases=\(phases.values)")
        }
    }

    private func preview(_ operation: NativeGitReadOperation) async throws -> NativeGitReadOperation.PreviewReceipt {
        let outcome = await operation.result()
        guard case .previewReady(let value) = outcome else { XCTFail("Expected preview, got \(outcome)"); throw CocoaError(.fileReadUnknown) }
        XCTAssertTrue(operation.isSettled); return value
    }
    private func text(_ payload: NativeGitReadOperation.PreviewPayload) throws -> GitSelectedDiffText {
        guard case .text(let value) = payload else { XCTFail("Expected text, got \(payload)"); throw CocoaError(.fileReadUnknown) }
        return value
    }
    private func assertFailure(_ outcome: NativeGitReadOperation.Outcome, _ expected: NativeGitReadOperation.Failure,
                               file: StaticString = #filePath, line: UInt = #line) {
        guard case .failed(let value) = outcome else { return XCTFail("Expected failure \(expected), got \(outcome)", file: file, line: line) }
        XCTAssertEqual(value, expected, file: file, line: line)
    }

    private final class Fixture: @unchecked Sendable {
        let git: GitSandboxFixture
        let selection: ProjectSelectionContext
        let sessionID = UUID(), paneID = UUID(), budget = ProjectResourceBudget()
        var tool: NativeGitToolLocator.Tool?
        var operations: [NativeGitReadOperation] = []
        init() throws {
            git = try GitSandboxFixture()
            let fd = open(git.repo.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC); defer { Darwin.close(fd) }
            guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
            selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
                grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: try ProjectDescriptorIdentity.read(fd).fileIdentity,
                displayName: "Disposable selected diff", persistence: .sessionOnly)
        }
        func initialize() async throws { tool = try await git.locate(); try await command(["init", "--quiet", "-b", "main", git.repo.path]) }
        func url(_ name: String) -> URL { git.repo.appendingPathComponent(name) }
        func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: url(name)) }
        func command(_ arguments: [String], expectedExit: Int32 = 0) async throws {
            let capture = try await git.run(try XCTUnwrap(tool).executable,
                NativeGitReadSandbox.commonArguments(repository: git.repo) + ["-c", "user.name=Synthetic", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false"] + arguments)
            guard capture.exitCode == expectedExit, capture.snapshot.cleanup == .settled,
                  capture.snapshot.termination == .exited, capture.snapshot.stdoutEOF, capture.snapshot.stderrEOF,
                  capture.snapshot.readersClosed, capture.snapshot.process == .confirmed else {
                XCTFail("Fixture command failed: \(arguments) \(String(decoding: capture.stderr, as: UTF8.self))")
                throw CocoaError(.fileReadUnknown)
            }
        }
        func commitAll() async throws { try await command(["add", "-A"]); try await command(["commit", "--quiet", "-m", "Synthetic fixture"] ) }
        func lease() throws -> Lease { try Lease(root: git.repo, selection: selection) }
        func status() async throws -> NativeGitReadOperation.Receipt {
            let operation = NativeGitReadOperation(lease: try lease(), budget: budget)
            operations.append(operation)
            let outcome = await operation.result()
            guard case .ready(let value) = outcome else { XCTFail("Expected status, got \(outcome)"); throw CocoaError(.fileReadUnknown) }
            XCTAssertTrue(operation.isSettled); return value
        }
        func anchor(_ status: NativeGitReadOperation.Receipt, path: String, scope: NativeGitPreviewScope) throws -> NativeGitPreviewSelection {
            try anchor(status, bytes: Data(path.utf8), scope: scope)
        }
        func anchor(_ status: NativeGitReadOperation.Receipt, bytes: Data, scope: NativeGitPreviewScope) throws -> NativeGitPreviewSelection {
            .init(statusOperationID: status.operationID, statusGeneration: status.generation, sessionID: sessionID,
                paneID: paneID, project: status.selection, entry: try XCTUnwrap(status.status.entries.first { $0.path.bytes == bytes }),
                head: status.status.head, branch: status.status.branch, scope: scope)
        }
        func operation(_ anchor: NativeGitPreviewSelection, hooks: NativeGitReadOperation.TestHooks = .init()) throws -> NativeGitReadOperation {
            operation(anchor, lease: try lease(), hooks: hooks)
        }
        func operation(_ anchor: NativeGitPreviewSelection, lease: Lease, hooks: NativeGitReadOperation.TestHooks = .init()) -> NativeGitReadOperation {
            let value = NativeGitReadOperation(lease: lease, request: .selectedFile(anchor), budget: budget, hooksForTesting: hooks)
            operations.append(value); return value
        }
        func remove() {
            if operations.allSatisfy(\.isSettled) { git.removeIfSettled() }
            else { print("Retaining unsettled selected-preview fixture: \(git.root.path)") }
        }
    }
    private actor Lease: ProjectRepositoryReadLease {
        nonisolated let selection: ProjectSelectionContext
        nonisolated let descriptor: Int32
        private var claimed = false, closed = false
        private var claims = 0, validations = 0, closes = 0
        init(root: URL, selection: ProjectSelectionContext) throws {
            self.selection = selection
            descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
        }
        func claim() throws { claims += 1; guard !claimed, !closed else { throw ProjectAccessError.staleSelection }; claimed = true }
        func validate() throws { validations += 1; guard claimed, !closed else { throw ProjectAccessError.staleSelection } }
        func closeAfterDrain() async { if !closed { closed = true; Darwin.close(descriptor); closes += 1 } }
        func counts() -> (claim: Int, validate: Int, close: Int) { (claims, validations, closes) }
        deinit { if !closed { Darwin.close(descriptor) } }
    }
    private final class Phases: @unchecked Sendable {
        private let lock = NSLock(); private var storage: [NativeGitReadOperation.Phase] = []
        func append(_ value: NativeGitReadOperation.Phase) { lock.withLock { storage.append(value) } }
        var values: [NativeGitReadOperation.Phase] { lock.withLock { storage } }
    }
    private final class Blocker: @unchecked Sendable {
        private let lock = NSLock(); private var target: URL?
        func create(_ root: URL) { lock.withLock { target = root.appendingPathComponent("home/retained"); try! Data("retained".utf8).write(to: target!) } }
        func bytes() throws -> Data { try lock.withLock { try Data(contentsOf: XCTUnwrap(target)) } }
        func remove() throws { try lock.withLock { try FileManager.default.removeItem(at: XCTUnwrap(target)) } }
    }
}
