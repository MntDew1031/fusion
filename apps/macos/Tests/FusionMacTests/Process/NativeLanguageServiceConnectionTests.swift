import Darwin
import Foundation
import FusionCore
import FusionLanguageServiceProtocol
import XCTest
@testable import FusionMac

final class NativeLanguageServiceConnectionTests: XCTestCase {
    typealias Connection = NativeLanguageServiceConnection
    private let document = UUID()

    func testHealthyConnectionMatchesRequestsAndShutsDownCleanly() async throws {
        let fixture = try ConnectionFixture(); defer { fixture.finish() }
        let connection = try fixture.launch("normal")
        try await ready(connection)
        var previous: UInt64 = 1
        for _ in 0..<5 {
            let id = try connection.submit(diagnostics())
            XCTAssertGreaterThan(id, previous); previous = id
            let response = try await reply(id, connection)
            XCTAssertEqual(response.id, id)
            XCTAssertEqual(response.documentID, document)
            XCTAssertEqual(response.revision, 1)
            XCTAssertEqual(response.diagnostics, [])
        }
        XCTAssertEqual(connection.snapshot.retainedBytes, 0)
        connection.shutdown()
        try await settled(connection)
        XCTAssertNil(connection.snapshot.failure)
        XCTAssertEqual(connection.snapshot.transport.exitCode, 0)
    }

    func testInvalidCommandsDoNotPoisonHealthyConnection() async throws {
        let fixture = try ConnectionFixture(); defer { fixture.finish() }
        let connection = try fixture.launch("normal")
        try await ready(connection)
        for command in [Connection.Command(method: .initialize), .init(method: .cancel),
                        .init(method: .completion), .init(method: .open, documentID: document,
                        revision: 1, relativePath: "../Escape.swift", text: "x")] {
            XCTAssertThrowsError(try connection.submit(command)) {
                XCTAssertEqual($0 as? Connection.Failure, .invalidCommand)
            }
        }
        XCTAssertEqual(connection.snapshot.pendingRequests, 0)
        XCTAssertNil(connection.snapshot.failure)
        _ = try await reply(connection.submit(diagnostics()), connection)
        connection.shutdown(); try await settled(connection)
    }

    func testRetiredDelayedReplyDrainsWithoutRestartOrPublishing() async throws {
        let fixture = try ConnectionFixture(); defer { fixture.finish() }
        let connection = try fixture.launch("delayed")
        try await ready(connection)
        let identity = connection.snapshot.transport.admissionID
        let id = try connection.submit(completion())
        XCTAssertTrue(connection.retire(id))
        XCTAssertEqual(connection.snapshot.retiredRequests, 1)
        try await until { connection.snapshot.pendingRequests == 0 }
        XCTAssertNil(connection.takeResult(id))
        XCTAssertEqual(connection.snapshot.retainedBytes, 0)
        _ = try await reply(connection.submit(diagnostics()), connection)
        XCTAssertEqual(connection.snapshot.transport.admissionID, identity)
        XCTAssertEqual(connection.snapshot.phase, .ready)
        connection.shutdown(); try await settled(connection)
    }

    func testDuplicateAndWrongRevisionRepliesFailClosed() async throws {
        for mode in ["duplicate", "wrong-revision"] {
            let fixture = try ConnectionFixture(); defer { fixture.finish() }
            let connection = try fixture.launch(mode)
            try await ready(connection)
            let id = try connection.submit(completion())
            try await settled(connection)
            XCTAssertEqual(connection.snapshot.failure, .protocolViolation, mode)
            assertFailure(connection.takeResult(id), .protocolViolation)
            XCTAssertEqual(connection.snapshot.retainedBytes, 0)
        }
    }

    func testRetirementKeepsOriginalDeadlineAndEventuallyCancelsStalledPeer() async throws {
        let fixture = try ConnectionFixture(); defer { fixture.finish() }
        let connection = try fixture.launch("stalled", limits: .init(requestTimeout: .milliseconds(150)))
        try await ready(connection)
        let id = try connection.submit(completion())
        XCTAssertTrue(connection.retire(id))
        try await settled(connection)
        XCTAssertEqual(connection.snapshot.failure, .requestTimedOut)
        XCTAssertNil(connection.takeResult(id))
        XCTAssertEqual(connection.snapshot.transport.termination, .cancelled)
    }

    func testExitWithoutReplyFailsPendingRequest() async throws {
        let fixture = try ConnectionFixture(); defer { fixture.finish() }
        let connection = try fixture.launch("early-exit")
        try await ready(connection)
        let id = try connection.submit(completion())
        try await settled(connection)
        XCTAssertEqual(connection.snapshot.failure, .unexpectedExit)
        assertFailure(connection.takeResult(id), .unexpectedExit)
    }

    func testUnreadResultsOccupySlotsAndAreInvalidatedOnOverflow() async throws {
        let fixture = try ConnectionFixture(); defer { fixture.finish() }
        let connection = try fixture.launch("normal", limits: .init(slots: 2))
        try await ready(connection)
        let first = try connection.submit(diagnostics())
        try await until { connection.snapshot.bufferedResults == 1 }
        let second = try connection.submit(diagnostics())
        try await until { connection.snapshot.bufferedResults == 2 }
        XCTAssertThrowsError(try connection.submit(diagnostics())) {
            XCTAssertEqual($0 as? Connection.Failure, .backpressure)
        }
        try await settled(connection)
        assertFailure(connection.takeResult(first), .backpressure)
        assertFailure(connection.takeResult(second), .backpressure)
        XCTAssertEqual(connection.snapshot.retainedBytes, 0)
    }

    func testConsumingResultsReleasesAdmissionAndByteBudget() async throws {
        let fixture = try ConnectionFixture(); defer { fixture.finish() }
        let connection = try fixture.launch("normal", limits: .init(slots: 1, retainedBytes: 512))
        try await ready(connection)
        for _ in 0..<4 {
            let id = try connection.submit(completion())
            try await until { connection.snapshot.bufferedResults == 1 }
            XCTAssertGreaterThan(connection.snapshot.retainedBytes, 0)
            XCTAssertLessThanOrEqual(connection.snapshot.retainedBytes, 512)
            _ = try await reply(id, connection)
            XCTAssertEqual(connection.snapshot.retainedBytes, 0)
        }
        connection.shutdown(); try await settled(connection)
    }

    func testRequestAndResponseByteBudgetOverflowsAreOwnedFailures() async throws {
        for oversizedRequest in [true, false] {
            let fixture = try ConnectionFixture(); defer { fixture.finish() }
            // Initialization and a completion request fit; the larger reply does not.
            let connection = try fixture.launch("normal", limits: .init(retainedBytes: 256))
            try await ready(connection)
            if oversizedRequest {
                XCTAssertThrowsError(try connection.submit(.init(method: .open, documentID: document,
                    revision: 1, relativePath: "Main.swift", text: String(repeating: "x", count: 1024)))) {
                    XCTAssertEqual($0 as? Connection.Failure, .backpressure)
                }
            } else {
                let id = try connection.submit(completion())
                try await settled(connection)
                assertFailure(connection.takeResult(id), .backpressure)
            }
            try await settled(connection)
            XCTAssertEqual(connection.snapshot.failure, .backpressure)
            XCTAssertEqual(connection.snapshot.retainedBytes, 0)
        }
    }

    func testShutdownInvalidatesResultsFreezesAdmissionAndDrainsPendingReply() async throws {
        let fixture = try ConnectionFixture(); defer { fixture.finish() }
        let connection = try fixture.launch("delayed")
        try await ready(connection)
        let done = try connection.submit(diagnostics())
        try await until { connection.snapshot.bufferedResults == 1 }
        let pending = try connection.submit(completion())
        connection.shutdown()
        XCTAssertThrowsError(try connection.submit(diagnostics())) {
            XCTAssertEqual($0 as? Connection.Failure, .unavailable)
        }
        assertFailure(connection.takeResult(done), .closed)
        assertFailure(connection.takeResult(pending), .closed)
        try await settled(connection)
        XCTAssertNil(connection.snapshot.failure)
        XCTAssertNil(connection.takeResult(pending))
        XCTAssertEqual(connection.snapshot.retainedBytes, 0)
    }

    func testRepeatedShutdownDoesNotExtendDeadline() async throws {
        let fixture = try ConnectionFixture(); defer { fixture.finish() }
        let connection = try fixture.launch("stalled", limits: .init(shutdownTimeout: .milliseconds(150)))
        try await ready(connection)
        let id = try connection.submit(completion())
        connection.shutdown()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while connection.snapshot.phase != .settled, ContinuousClock.now < deadline {
            connection.shutdown()
            try await Task.sleep(for: .milliseconds(20))
        }
        try await settled(connection)
        XCTAssertEqual(connection.snapshot.failure, .requestTimedOut)
        assertFailure(connection.takeResult(id), .requestTimedOut)
    }

    func testDroppedCallerRetainsSupervisorUntilExactProcessSettles() async throws {
        let fixture = try ConnectionFixture(); defer { fixture.finish() }
        let admission = NativeOwnedDuplexProcess.Admission(deadline: .now.advanced(by: .seconds(5)))
        var connection: Connection? = try fixture.launch("normal", admission: admission)
        try await ready(connection!)
        XCTAssertTrue(connection!.retainsLifetime(fixture.lifetime))
        weak var retained = connection
        connection = nil
        XCTAssertNotNil(retained)
        admission.cancel()
        try await until { retained == nil }
        XCTAssertEqual(fixture.processes.last?.snapshot.cleanup, .settled)
    }

    func testInitializationHasIndependentDeadline() async throws {
        let fixture = try ConnectionFixture(); defer { fixture.finish() }
        let hooks = NativeOwnedDuplexProcess.TestHooks(writeBytes: { _, _, _ in errno = EAGAIN; return -1 })
        let connection = try fixture.launch("normal", limits: .init(initializationTimeout: .milliseconds(150)), hooks: hooks)
        try await settled(connection)
        XCTAssertEqual(connection.snapshot.failure, .requestTimedOut)
        XCTAssertEqual(connection.snapshot.pendingRequests, 0)
    }

    func testChildExitDoesNotRaceFinalAcknowledgementStillInPipe() async throws {
        let fixture = try ConnectionFixture(); defer { fixture.finish() }
        let gate = ConnectionReadGate()
        defer { gate.blocked = false }
        let hooks = NativeOwnedDuplexProcess.TestHooks(readBytes: { stream, fd, bytes, count in
            if stream == .stdout, gate.blocked { errno = EAGAIN; return -1 }
            return Darwin.read(fd, bytes, count)
        })
        let connection = try fixture.launch("normal", hooks: hooks)
        try await ready(connection)
        gate.blocked = true
        connection.shutdown()
        try await until { connection.snapshot.transport.termination == .exited }
        // Force the connection supervisor to observe exit before it can consume
        // the last acknowledgement. That is not an unexpected-exit failure.
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(connection.snapshot.phase, .stopping)
        XCTAssertNil(connection.snapshot.failure)
        XCTAssertFalse(connection.snapshot.transport.stdoutEOF)
        gate.blocked = false
        try await settled(connection)
        XCTAssertNil(connection.snapshot.failure)
        XCTAssertEqual(connection.snapshot.transport.exitCode, 0)
    }

    func testShutdownAcknowledgementDoesNotReleaseOwnerBeforePipeCloses() async throws {
        let fixture = try ConnectionFixture(); defer { fixture.finish() }
        let held = ConnectionHeldWriter(); defer { held.close() }
        let hooks = NativeOwnedDuplexProcess.TestHooks(observeWriterBeforeSpawn: { stream, fd in
            if stream == .stderr { try held.duplicate(fd) }
        })
        let connection = try fixture.launch("normal", hooks: hooks)
        try await ready(connection)
        connection.shutdown()
        try await until { connection.snapshot.transport.termination == .exited && connection.snapshot.transport.stdoutEOF }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(connection.snapshot.phase, .stopping)
        XCTAssertNil(connection.snapshot.failure)
        XCTAssertTrue(connection.retainsLifetime(fixture.lifetime))
        XCTAssertFalse(connection.snapshot.transport.readersClosed)
        held.close()
        try await settled(connection)
        XCTAssertNil(connection.snapshot.failure)
    }

    func testRealSandboxedSourceKitThroughNativeConnection() async throws {
        let fixture = try ConnectionFixture(retainArtifacts: true); defer { fixture.finish() }
        let original = "let greeting = \"👋\"; let impossible: Int = \"wrong\"\n"
        let source = fixture.root.appendingPathComponent("workspace/Main.swift")
        let connection = try fixture.launchSourceKit(original: original)
        try await ready(connection)
        _ = try await reply(connection.submit(.init(method: .open, documentID: document, revision: 1,
            relativePath: "Main.swift", text: original)), connection)
        let before = try await reply(connection.submit(diagnostics()), connection)
        XCTAssertTrue(try XCTUnwrap(before.diagnostics).contains { $0.severity == .error && $0.offset == 45 && $0.length == 7 })
        let fixed = "let greeting = \"👋\"; let impossible: Int = 42\n"
        _ = try await reply(connection.submit(.init(method: .change, documentID: document, revision: 2, text: fixed)), connection)
        let after = try await reply(connection.submit(.init(method: .diagnostics, documentID: document, revision: 2)), connection)
        XCTAssertEqual(after.diagnostics, [])
        XCTAssertEqual(after.truncated, false)
        _ = try await reply(connection.submit(.init(method: .change, documentID: document, revision: 3,
            text: "\"Hello 👋\".\n")), connection)
        let complete = try await reply(connection.submit(.init(method: .completion, documentID: document, revision: 3, offset: 13)), connection)
        XCTAssertTrue(try XCTUnwrap(complete.completions).contains { $0.label == "count" })
        let stale = try await reply(connection.submit(diagnostics()), connection)
        XCTAssertEqual(stale.status, .error)
        XCTAssertEqual(stale.error, .invalidState)
        _ = try await reply(connection.submit(.init(method: .close, documentID: document, revision: 3)), connection)
        connection.shutdown(); try await settled(connection)
        XCTAssertNil(connection.snapshot.failure)
        XCTAssertEqual(connection.snapshot.transport.exitCode, 0)
        XCTAssertEqual(connection.snapshot.transport.stderr, Data())
        XCTAssertEqual(try Data(contentsOf: source), Data(original.utf8))
        let evidence: [String: Any] = ["diagnosticsBefore": before.diagnostics!.count,
            "diagnosticsAfter": after.diagnostics!.count, "completionCount": complete.completions!.count,
            "diskUnchanged": true, "exitCode": connection.snapshot.transport.exitCode ?? -1,
            "stderrBytes": connection.snapshot.transport.stderr.count,
            "transportSettled": connection.snapshot.transport.cleanup == .settled]
        try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys])
            .write(to: fixture.root.appendingPathComponent("journey.json"))
        print("Native SourceKit connection artifacts: \(fixture.root.path)")
    }

    func testRealSourceKitLeaseOwnerRetainsAndRemovesItsGeneratedCache() async throws {
        let fixture = try ConnectionFixture(retainArtifacts: true); defer { fixture.finish() }
        let budget = ProjectResourceBudget(), document = UUID()
        let cache = try NativeLanguageServiceCache(budget: budget)
        let original = "let impossible: Int = \"wrong\"\n"
        let description = try fixture.prepareSourceKit(original: original, nativeCache: cache)
        let project = fixture.root.appendingPathComponent("workspace")
        let lease = try SourceKitCacheFixtureLease(root: project)
        let owner = NativeLanguageServiceLeaseProcess(lease: lease, launch: .init(
            executable: description.executable, arguments: try description.arguments(), environment: description.environment,
            retainedContext: fixture.lifetime, validate: { try description.revalidate() }, resource: cache))
        defer { owner.cancel() }
        owner.start()
        try await until { owner.snapshot.phase == .ready || owner.isSettled }
        guard owner.snapshot.phase == .ready else { throw ConnectionFixture.Failure.setup }
        _ = try await ownerReply(.init(method: .open, documentID: document, revision: 1, relativePath: "Main.swift", text: original), owner)
        let before = try await ownerReply(.init(method: .diagnostics, documentID: document, revision: 1), owner)
        XCTAssertTrue(try XCTUnwrap(before.diagnostics).contains { $0.severity == .error })
        _ = try await ownerReply(.init(method: .change, documentID: document, revision: 2, text: "let impossible: Int = 42\n"), owner)
        let after = try await ownerReply(.init(method: .diagnostics, documentID: document, revision: 2), owner)
        XCTAssertEqual(after.diagnostics, [])
        _ = try await ownerReply(.init(method: .change, documentID: document, revision: 3, text: "\"Hello 👋\".\n"), owner)
        let completions = try await ownerReply(.init(method: .completion, documentID: document, revision: 3, offset: 13), owner)
        XCTAssertTrue(try XCTUnwrap(completions.completions).contains { $0.label == "count" })
        let generated = try FileManager.default.contentsOfDirectory(atPath: cache.root.path)
        XCTAssertFalse(generated.isEmpty)
        XCTAssertTrue(owner.snapshot.ownsResource)
        _ = try await ownerReply(.init(method: .close, documentID: document, revision: 3), owner)
        owner.cancel()
        try await until { owner.isSettled }
        XCTAssertEqual(owner.snapshot.connection?.transport.cleanup, .settled)
        XCTAssertEqual(owner.snapshot.resourceDisposition, .removed)
        XCTAssertFalse(owner.snapshot.ownsResource || owner.snapshot.ownsLease)
        XCTAssertEqual(cache.descriptor, -1)
        XCTAssertEqual(budget.snapshot().count(.fileDescriptor), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.root.path))
        let source = project.appendingPathComponent("Main.swift")
        XCTAssertEqual(try Data(contentsOf: source), Data(original.utf8))
        let evidence: [String: Any] = ["diagnosticsBefore": before.diagnostics!.count,
            "diagnosticsAfter": after.diagnostics!.count, "completionCount": completions.completions!.count,
            "generatedCacheEntries": generated.count, "cacheRemoved": true, "cacheDescriptorClosed": cache.descriptor == -1,
            "cacheBudgetReleased": budget.snapshot().reservations == 0, "diskUnchanged": true,
            "transportSettled": owner.snapshot.connection?.transport.cleanup == .settled,
            "leaseClosed": await lease.isClosed]
        try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys])
            .write(to: fixture.root.appendingPathComponent("cache-owner-journey.json"))
        print("Native SourceKit cache-owner artifacts: \(fixture.root.path)")
    }
    @MainActor
    func testRealSourceKitTracksNativeUnsavedDocumentsAndMapsCompletionRanges() async throws {
        let fixture = try ConnectionFixture(retainArtifacts: true); defer { fixture.finish() }
        let budget = ProjectResourceBudget()
        let cache = try NativeLanguageServiceCache(budget: budget)
        let original = "let impossible: Int = \"wrong\"\n"
        let description = try fixture.prepareSourceKit(original: original, nativeCache: cache)
        let project = fixture.root.appendingPathComponent("workspace")
        let lease = try SourceKitCacheFixtureLease(root: project)
        let owner = NativeLanguageServiceLeaseProcess(lease: lease, launch: .init(
            executable: description.executable, arguments: try description.arguments(), environment: description.environment,
            retainedContext: fixture.lifetime, validate: { try description.revalidate() }, resource: cache))
        let editor = NativeEditorSession(document: EditorDocument(baseline: try EditorTextCodec.decode(Data(original.utf8))))
        let second = NativeEditorSession(document: EditorDocument(baseline: try EditorTextCodec.decode(Data("let companion = 1\n".utf8))))
        let documents = NativeLanguageServiceDocuments(session: owner, isCurrent: { owner.state == .ready })
        defer { documents.close(); owner.cancel(); editor.dispose(); second.dispose() }
        @MainActor func wait(_ predicate: @MainActor () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(45))
            while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            guard predicate() else { throw ConnectionFixture.Failure.timeout }
        }
        owner.start()
        do {
            try await wait { owner.state == .ready || owner.isSettled }
            guard owner.state == .ready else { throw ConnectionFixture.Failure.setup }
            let mainPath = try ProjectRelativePath(components: [ProjectRawName(bytes: Data("Main.swift".utf8))])
            let secondPath = try ProjectRelativePath(components: [ProjectRawName(bytes: Data("Companion.swift".utf8))])
            let mainID = try documents.attach(editor, relativePath: mainPath)
            let secondID = try documents.attach(second, relativePath: secondPath)
            try await wait { documents.diagnostics(mainID) != nil && documents.diagnostics(secondID) != nil }
            let before = try XCTUnwrap(documents.diagnostics(mainID))
            XCTAssertTrue(before.items.contains { $0.severity == .error })
            XCTAssertEqual(documents.diagnostics(secondID)?.items, [])

            let fixed = "let impossible: Int = 42\n"
            try editor.replaceText(fixed)
            XCTAssertNil(documents.diagnostics(mainID), "Old diagnostics are hidden before the pump runs")
            try await wait { documents.diagnostics(mainID)?.items.isEmpty == true }
            let completionText = "\"Hello 👋\".\n"
            try editor.replaceText(completionText)
            let cursor = completionText.utf16.count - 1
            try editor.select(range: NSRange(location: cursor, length: 0))
            let revision = editor.document.revision, undoBytes = editor.logicalUndoBytes
            XCTAssertTrue(documents.requestCompletion(mainID))
            try await wait { documents.completions(mainID) != nil }
            let complete = try XCTUnwrap(documents.completions(mainID))
            let countIndex = try XCTUnwrap(complete.items.firstIndex { $0.label == "count" })
            let count = complete.items[countIndex]
            XCTAssertEqual(count.range, NSRange(location: cursor, length: 0))
            XCTAssertEqual(editor.document.text, completionText)
            XCTAssertEqual(editor.document.revision, revision)
            XCTAssertEqual(editor.logicalUndoBytes, undoBytes)
            XCTAssertTrue(documents.applyCompletion(mainID, reportID: complete.id, itemIndex: countIndex))
            XCTAssertEqual(editor.document.text, "\"Hello 👋\".count\n")
            XCTAssertEqual(editor.document.revision, revision + 1)
            XCTAssertEqual(editor.selectedRange, NSRange(location: cursor + 5, length: 0))
            XCTAssertFalse(documents.applyCompletion(mainID, reportID: complete.id, itemIndex: countIndex))
            XCTAssertTrue(editor.undo()); XCTAssertEqual(editor.document.text, completionText)
            XCTAssertTrue(editor.redo()); XCTAssertEqual(editor.document.text, "\"Hello 👋\".count\n")
            XCTAssertTrue(editor.undo()); XCTAssertEqual(editor.document.text, completionText)
            XCTAssertTrue(editor.undo()); XCTAssertEqual(editor.document.text, fixed)
            XCTAssertNil(documents.completions(mainID))
            documents.close()
            try await wait { documents.isSettled }
            XCTAssertEqual(owner.state, .ready, "Closing documents acknowledges their close without restarting the helper")
            owner.cancel(); try await wait { owner.isSettled }
            XCTAssertEqual(cache.descriptor, -1)
            XCTAssertEqual(owner.snapshot.resourceDisposition, .removed)
            XCTAssertEqual(budget.snapshot().reservations, 0)
            XCTAssertEqual(try Data(contentsOf: project.appendingPathComponent("Main.swift")), Data(original.utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("Companion.swift").path))
            let evidence: [String: Any] = ["diagnosticsBefore": before.items.count, "diagnosticsAfter": 0,
                "completionCount": complete.items.count, "emojiCompletionUTF16Offset": count.range.location,
                "twoDocuments": true, "unsavedDraftCreatedOnDisk": false, "diskUnchanged": true,
                "nativeUndoPreserved": true, "documentCloseAcknowledged": true,
                "completionApplied": true, "completionReplayRejected": true, "completionUndoRedo": true,
                "cacheRemoved": !FileManager.default.fileExists(atPath: cache.root.path),
                "transportSettled": owner.snapshot.connection?.transport.cleanup == .settled]
            try JSONSerialization.data(withJSONObject: evidence, options: [.prettyPrinted, .sortedKeys])
                .write(to: fixture.root.appendingPathComponent("native-documents-journey.json"))
            print("Native SourceKit editor-document artifacts: \(fixture.root.path)")
        } catch {
            documents.close(); owner.cancel()
            try? await wait { documents.isSettled && owner.isSettled }
            throw error
        }
    }

    private func ownerReply(_ command: Connection.Command, _ owner: NativeLanguageServiceLeaseProcess) async throws -> FusionLanguageServiceResponse {
        let id = try await owner.submit(command)
        let end = ContinuousClock.now.advanced(by: .seconds(45))
        while ContinuousClock.now < end {
            if let result = try await owner.takeResult(id) {
                guard case .reply(let reply) = result else { throw ConnectionFixture.Failure.setup }
                return reply
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw ConnectionFixture.Failure.timeout
    }

    private func diagnostics() -> Connection.Command { .init(method: .diagnostics, documentID: document, revision: 1) }
    private func completion() -> Connection.Command { .init(method: .completion, documentID: document, revision: 1, offset: 0) }
    private func assertFailure(_ outcome: Connection.Outcome?, _ expected: Connection.Failure,
                               file: StaticString = #filePath, line: UInt = #line) {
        guard case .failed(let failure) = outcome else { XCTFail("Expected failure \(expected)", file: file, line: line); return }
        XCTAssertEqual(failure, expected, file: file, line: line)
    }
    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(45))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw ConnectionFixture.Failure.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    private func ready(_ connection: Connection) async throws {
        try await until { connection.snapshot.phase != .initializing }
        XCTAssertEqual(connection.snapshot.phase, .ready)
        guard connection.snapshot.phase == .ready else { throw ConnectionFixture.Failure.setup }
    }
    private func reply(_ id: UInt64, _ connection: Connection) async throws -> FusionLanguageServiceResponse {
        var outcome: Connection.Outcome?
        try await until { outcome = connection.takeResult(id); return outcome != nil || connection.snapshot.phase == .settled }
        guard case .reply(let reply) = outcome else { throw ConnectionFixture.Failure.missingReply(connection.snapshot.failure) }
        return reply
    }
    private func settled(_ connection: Connection) async throws {
        try await until { connection.snapshot.phase == .settled }
        XCTAssertEqual(connection.snapshot.transport.cleanup, .settled)
        XCTAssertEqual(connection.snapshot.transport.process, .confirmed)
        XCTAssertTrue(connection.snapshot.transport.stdinClosed && connection.snapshot.transport.readersClosed)
    }
}

private final class ConnectionLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptors: [Int32] = []
    func retainDescriptor(_ fd: Int32) { lock.withLock { descriptors.append(fd) } }
    deinit { descriptors.forEach { Darwin.close($0) } }
}
private final class ConnectionFixture {
    enum Failure: Error { case setup, timeout, missingReply(NativeLanguageServiceConnection.Failure?) }
    let root: URL
    let lifetime = ConnectionLifetime()
    let cwd: Int32
    let retainArtifacts: Bool
    var processes: [NativeOwnedDuplexProcess] = []
    private var package: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }
    init(retainArtifacts: Bool = false) throws {
        self.retainArtifacts = retainArtifacts
        root = URL(fileURLWithPath: "/private/tmp/fusion-native-connection-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        cwd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard cwd >= 0 else { throw Failure.setup }
    }
    deinit { Darwin.close(cwd) }
    func launch(_ mode: String, limits: NativeLanguageServiceConnection.Limits = .production,
                admission: NativeOwnedDuplexProcess.Admission? = nil,
                hooks: NativeOwnedDuplexProcess.TestHooks = .init()) throws -> NativeLanguageServiceConnection {
        let peer = package.appendingPathComponent("Tests/Fixtures/language_service_connection_peer.py")
        return try own(executable: "/usr/bin/python3", arguments: [peer.path, mode], limits: limits, admission: admission, hooks: hooks)
    }
    private func own(executable: String, arguments: [String], limits: NativeLanguageServiceConnection.Limits = .production,
                     admission: NativeOwnedDuplexProcess.Admission? = nil,
                     hooks: NativeOwnedDuplexProcess.TestHooks = .init(),
                     environment: [String: String]? = nil, workingDescriptor: Int32? = nil) throws -> NativeLanguageServiceConnection {
        let process = try NativeOwnedDuplexProcess.launchForTesting(executable: URL(fileURLWithPath: executable), arguments: arguments,
            cwdDescriptor: workingDescriptor ?? cwd, environment: environment ?? ["HOME": root.appendingPathComponent("home").path,
                "CFFIXED_USER_HOME": root.appendingPathComponent("home").path,
                "TMPDIR": root.appendingPathComponent("tmp").path, "PATH": "/usr/bin:/bin", "LANG": "C"],
            lifetime: lifetime, admission: admission ?? .init(deadline: .now.advanced(by: .seconds(5))), hooks: hooks)
        processes.append(process)
        return try NativeLanguageServiceConnection(process: process, limits: limits)
    }
    func launchSourceKit(original: String) throws -> NativeLanguageServiceConnection {
        let description = try prepareSourceKit(original: original)
        let fd = Darwin.open(root.appendingPathComponent("workspace").path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.setup }
        lifetime.retainDescriptor(fd)
        return try own(executable: description.executable.path, arguments: description.arguments(),
            environment: description.environment, workingDescriptor: fd)
    }
    func prepareSourceKit(original: String, nativeCache: NativeLanguageServiceCache? = nil) throws -> NativeLanguageServiceSandbox.Description {
        let toolchain = try NativeLanguageServiceToolchain.inspect(
            developerDirectory: URL(fileURLWithPath: "/Library/Developer/CommandLineTools"))
        // Exercise the real built helper after nested/outer signing and native
        // role validation. The disposable outer app is never launched and does
        // not authorize XCTest as the live production Fusion process.
        let bundle = root.appendingPathComponent("payload.noindex/Fusion.app")
        let helper = bundle.appendingPathComponent("Contents/Helpers/FusionLanguageServiceHelper")
        let outer = bundle.appendingPathComponent("Contents/MacOS/FusionMac")
        try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outer.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: package.appendingPathComponent(".build/debug/FusionLanguageServiceHelper"), to: helper)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: outer)
        let appID = "com.obsidian-raven.fusion.mac.app"
        let plist = ["CFBundlePackageType": "APPL", "CFBundleExecutable": "FusionMac", "CFBundleIdentifier": appID]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: bundle.appendingPathComponent("Contents/Info.plist"), options: .withoutOverwriting)
        for arguments in [
            ["--force", "--sign", "-", "--identifier", appID + ".language-service", helper.path],
            ["--force", "--sign", "-", "--identifier", appID, bundle.path]
        ] {
            let signing = Process()
            signing.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            signing.arguments = arguments
            signing.standardOutput = FileHandle.nullDevice; signing.standardError = FileHandle.nullDevice
            try signing.run(); signing.waitUntilExit()
            guard signing.terminationStatus == 0 else { throw Failure.setup }
        }
        guard try BundledLanguageServiceHelperLocator.locateInFixtureBundle(bundle) == helper else { throw Failure.setup }
        for name in ["workspace", "home", "tmp"] + (nativeCache == nil ? ["cache"] : []) {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }
        try Data(original.utf8).write(to: root.appendingPathComponent("workspace/Main.swift"))
        let project = root.appendingPathComponent("workspace"), cache = nativeCache?.root ?? root.appendingPathComponent("cache")
        let projectFD = Darwin.open(project.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard projectFD >= 0 else { throw Failure.setup }
        lifetime.retainDescriptor(projectFD)
        let cacheFD = nativeCache?.descriptor ?? Darwin.open(cache.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard cacheFD >= 0 else { throw Failure.setup }
        if nativeCache == nil { lifetime.retainDescriptor(cacheFD) }
        let description = try NativeLanguageServiceSandbox.prepare(toolchain: toolchain, helper: helper,
            project: project, projectDescriptor: projectFD, cache: cache, cacheDescriptor: cacheFD)
        try Data(NativeLanguageServiceSandbox.profile(imageCount: toolchain.executableLibraries.count).utf8)
            .write(to: root.appendingPathComponent("helper.sb"))
        _ = try description.arguments()
        guard try BundledLanguageServiceHelperLocator.locateInFixtureBundle(bundle) == helper else { throw Failure.setup }
        let toolchainEvidence: [String: Any] = [
            "sealedFixtureHelper": helper.path,
            "helperRoleValidated": true,
            "sharedParameterizedPolicy": true,
            "cacheDirectory": cache.path,
            "nativeCacheOwner": nativeCache != nil,
            "retainedProjectAndCacheDescriptors": true,
            "developerDirectory": toolchain.developerDirectory.path,
            "library": toolchain.library.path,
            "sdkDirectory": toolchain.sdkDirectory.path,
            "resourceDirectory": toolchain.resourceDirectory.path,
            "sandboxExecutable": toolchain.sandboxExecutable.path,
            "libraryCodeDirectoryHash": toolchain.libraryCodeDirectoryHash.map { String(format: "%02x", $0) }.joined(),
            "revalidatedBeforeFixtureLaunch": true
        ]
        try JSONSerialization.data(withJSONObject: toolchainEvidence, options: [.prettyPrinted, .sortedKeys])
            .write(to: root.appendingPathComponent("toolchain.json"), options: .withoutOverwriting)
        return description
    }
    func finish() {
        for process in processes where process.snapshot.cleanup != .settled { process.cancel() }
        // Failed/unsettled fixture roots remain for investigation. No deletion
        // can race the process or its still-open output descriptors.
        if !retainArtifacts, processes.allSatisfy({ $0.snapshot.cleanup == .settled }) {
            try? FileManager.default.removeItem(at: root)
        }
    }
}

private final class ConnectionReadGate: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var blocked: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}
private final class ConnectionHeldWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32 = -1
    func duplicate(_ original: Int32) throws {
        try lock.withLock {
            guard fd == -1 else { throw ConnectionFixture.Failure.setup }
            fd = fcntl(original, F_DUPFD_CLOEXEC, 3)
            guard fd >= 3 else { throw ConnectionFixture.Failure.setup }
        }
    }
    func close() { lock.withLock { if fd >= 0 { Darwin.close(fd); fd = -1 } } }
    deinit { close() }
}

private actor SourceKitCacheFixtureLease: ProjectLanguageServiceReadLease {
    nonisolated let selection: ProjectSelectionContext
    nonisolated let descriptor: Int32
    private var claimed = false, closed = false
    var isClosed: Bool { closed }
    init(root: URL) throws {
        descriptor = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw ConnectionFixture.Failure.setup }
        selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1,
            rootIdentity: try ProjectDescriptorIdentity.read(descriptor).fileIdentity,
            displayName: "Fixture", persistence: .sessionOnly)
    }
    func claim() throws { guard !claimed && !closed else { throw ConnectionFixture.Failure.setup }; claimed = true }
    func validate() throws {
        guard claimed && !closed, try ProjectDescriptorIdentity.read(descriptor).fileIdentity == selection.rootIdentity else {
            throw ConnectionFixture.Failure.setup
        }
    }
    func closeAfterDrain() { if !closed { Darwin.close(descriptor); closed = true } }
    deinit { if !closed { Darwin.close(descriptor) } }
}
