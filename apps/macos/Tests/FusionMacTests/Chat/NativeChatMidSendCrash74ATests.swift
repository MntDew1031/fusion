import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Offline process-crash evidence: only an owned XCTest child and synthetic
/// chat storage are used. This is not an installed-app or provider journey.
@MainActor
final class NativeChatMidSendCrash74ATests: XCTestCase {
    private static let prompt = "Synthetic crash-mid-send prompt"
    private static let partial = "Durable e\u{301} 👩🏽‍💻\nunfinished reply"
    private struct Seed: Codable { let owner: LocalProfileID }
    private struct Receipt: Codable { let threadID: UUID; let requestID: String }
    private enum FixtureError: Error { case timedOut, unsafeRoot, crashDidNotOccur }

    func testOwnedProcessCrashMidSendRestoresPartialWithoutRedispatchAndContinuesOnce() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-74a-mid-send-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        // Retain this wholly synthetic root as crash evidence; no user paths are opened.
        let seed = Seed(owner: LocalProfileID())
        try JSONEncoder().encode(seed).write(to: root.appendingPathComponent("seed.json"), options: .atomic)
        let status = try await runChild(root: root)
        // waitpid's low seven bits identify signal termination; a normal failing
        // child or the harness timeout must not count as reaching the crash point.
        XCTAssertEqual(status & 0x7f, SIGKILL)
        guard status & 0x7f == SIGKILL else { throw FixtureError.crashDidNotOccur }
        let receipt = try JSONDecoder().decode(Receipt.self,
            from: Data(contentsOf: root.appendingPathComponent("durable-partial.json")))

        let library = NativeChatLibraryService(ownerID: seed.owner,
            profile: ChatCleanupTestProfile(seed.owner),
            storage: NativeChatFolderThreadStorage(rootURL: root, owner: seed.owner))
        await library.load()
        try await library.hydrateFolderThread(receipt.threadID)
        let recovered = try XCTUnwrap(library.thread(id: receipt.threadID))
        XCTAssertEqual(recovered.messages.map(\.content), [Self.prompt])
        XCTAssertEqual(recovered.executions.map(\.executionID), [receipt.requestID])
        XCTAssertEqual(recovered.executions.map(\.status), [.interrupted])
        XCTAssertEqual(recovered.executions.last?.failureCode, .appRestart)
        XCTAssertEqual(recovered.responseStates.count, 1)
        XCTAssertEqual(Data(try XCTUnwrap(recovered.responseStates.last?.content).utf8), Data(Self.partial.utf8))

        let runtime = MidSendCrash74ARuntime()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime,
            provider: .developerDefault, library: library)
        pane.select(threadID: receipt.threadID)
        try await settle { pane.canContinueInterruptedResponse }
        let automaticRequests = await runtime.recordedRequests()
        XCTAssertTrue(automaticRequests.isEmpty, "Loading and selecting an interrupted chat must not dispatch")
        XCTAssertFalse(pane.isRunning)
        XCTAssertEqual(library.thread(id: receipt.threadID), recovered)

        XCTAssertTrue(pane.continueInterruptedResponse())
        XCTAssertFalse(pane.continueInterruptedResponse(), "Two Continue gestures must admit only one fresh run")
        let fresh = try await runtime.nextRequest()
        XCTAssertNotEqual(fresh.requestID, receipt.requestID)
        XCTAssertEqual(fresh.prompt, "Continue")
        await runtime.complete("Explicit continuation answer", id: fresh.requestID)
        try await settle { !pane.isRunning }
        await pane.drain().value
        try await settle { await library.drain(threadID: receipt.threadID) }
        let continued = try XCTUnwrap(library.thread(id: receipt.threadID))
        XCTAssertEqual(continued.executions.map(\.executionID), [receipt.requestID, fresh.requestID])
        XCTAssertEqual(continued.executions.map(\.status), [.interrupted, .complete])
        XCTAssertEqual(continued.messages.map(\.content), [Self.prompt, "Continue", "Explicit continuation answer"])
        XCTAssertEqual(continued.responseStates.first { $0.executionID == receipt.requestID }?.content, Self.partial)
        let explicitRequests = await runtime.recordedRequests()
        XCTAssertEqual(explicitRequests.count, 1)
        let disk = try await NativeChatFolderStore(rootURL: root, ownerID: seed.owner).snapshot(threadID: receipt.threadID)
        let persisted = try NativeChatFolderThreadStorage.project(disk.metadata, disk.page.records)
        XCTAssertEqual(persisted.messages, continued.messages)
        XCTAssertEqual(persisted.executions, continued.executions)
        await pane.retire().value
    }

    func testOwnedMidSendCrashWorker() async throws {
        guard let path = ProcessInfo.processInfo.environment["FUSION_74A_MID_SEND_ROOT"] else { return }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        guard root.deletingLastPathComponent().path == "/private/tmp",
              root.lastPathComponent.hasPrefix("fusion-74a-mid-send-") else { throw FixtureError.unsafeRoot }
        let seed = try JSONDecoder().decode(Seed.self, from: Data(contentsOf: root.appendingPathComponent("seed.json")))
        let library = NativeChatLibraryService(ownerID: seed.owner,
            profile: ChatCleanupTestProfile(seed.owner),
            storage: NativeChatFolderThreadStorage(rootURL: root, owner: seed.owner))
        await library.load()
        let thread = try await library.createThread()
        let runtime = MidSendCrash74ARuntime()
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: runtime,
            provider: .developerDefault, library: library)
        pane.select(threadID: thread.id)
        pane.draft = Self.prompt
        try await settle { pane.canSend }
        guard pane.send() else { throw FixtureError.crashDidNotOccur }
        let request = try await runtime.nextRequest()
        await runtime.emitPartial(Self.partial, id: request.requestID)
        try await settle { pane.streamingResponse == Self.partial }
        // Observe the durable checkpoint through a separate store before killing
        // the writer; no graceful stop/retire/terminalization is allowed here.
        try await settle {
            guard let snapshot = try? await NativeChatFolderStore(rootURL: root, ownerID: seed.owner)
                .snapshot(threadID: thread.id),
                  let saved = try? NativeChatFolderThreadStorage.project(snapshot.metadata, snapshot.page.records)
            else { return false }
            return saved.responseStates.last?.content == Self.partial && saved.executions.last?.status == .running
        }
        guard pane.isRunning, await runtime.recordedRequests().count == 1 else { throw FixtureError.crashDidNotOccur }
        let receipt = Receipt(threadID: thread.id, requestID: request.requestID)
        try JSONEncoder().encode(receipt).write(to: root.appendingPathComponent("durable-partial.json"), options: .atomic)
        _ = Darwin.kill(Darwin.getpid(), SIGKILL)
        Darwin._exit(2)
    }

    private func settle(_ predicate: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await predicate()) {
            guard ContinuousClock.now < deadline else { throw FixtureError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func runChild(root: URL) async throws -> Int32 {
        let output = root.appendingPathComponent("child.log")
        XCTAssertTrue(FileManager.default.createFile(atPath: output.path, contents: nil))
        let log = try FileHandle(forWritingTo: output)
        defer { try? log.close() }
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var executable = [CChar](repeating: 0, count: Int(size) + 1)
        guard _NSGetExecutablePath(&executable, &size) == 0 else { throw POSIXError(.ENOENT) }
        let path = executable.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        return try await runArchiveEvidenceChild(executable: path,
            arguments: ["-XCTest", "NativeChatMidSendCrash74ATests/testOwnedMidSendCrashWorker",
                        Bundle(for: Self.self).bundleURL.path],
            environment: ["PATH": "/usr/bin:/bin", "FUSION_74A_MID_SEND_ROOT": root.path],
            log: log, timeout: 25)
    }
}

private actor MidSendCrash74ARuntime: LegacyPreparedTestRuntime {
    private var requests: [NativeRuntimeGenerateRequest] = []
    private var streams: [String: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation] = [:]
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in Task { await self.register(request, continuation: continuation) } }
    }
    private func register(_ request: NativeRuntimeGenerateRequest,
        continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        requests.append(request)
        streams[request.requestID] = continuation
        continuation.yield(.accepted)
    }
    func recordedRequests() -> [NativeRuntimeGenerateRequest] { requests }
    func nextRequest() async throws -> NativeRuntimeGenerateRequest {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while requests.isEmpty {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
        return requests[0]
    }
    func emitPartial(_ text: String, id: String) { streams[id]?.yield(.delta(text)) }
    func complete(_ text: String, id: String) {
        streams[id]?.yield(.completed(text: text, finishReason: "stop", usage: nil))
        streams.removeValue(forKey: id)?.finish()
    }
    func cancel(requestID: String) { streams.removeValue(forKey: requestID)?.finish(throwing: NativeRuntimeError.cancelled) }
}
