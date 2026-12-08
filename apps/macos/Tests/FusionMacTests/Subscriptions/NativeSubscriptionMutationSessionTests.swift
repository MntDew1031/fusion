import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeSubscriptionMutationSessionTests: XCTestCase {
    func testReviewedMutationPersistsNativeHistoryAcrossRestartForBothAccounts() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let history = try ProjectDirectoryFixture()
            var settled = false
            defer {
                if settled && (testRun?.failureCount ?? 1) == 0 { try? history.remove() }
                else { print("SUBSCRIPTION-MUTATION-HISTORY fixture retained: \(history.root.path)") }
            }
            let profile = NativeDeviceProfileStore(rootURL: history.root)
            let ownerID = try await profile.bootstrap()
            let storage = NativeChatFolderThreadStorage(rootURL: history.root, owner: ownerID)
            let library = NativeChatLibraryService(ownerID: ownerID, profile: profile, storage: storage)
            await library.load()
            let thread = try await library.createThread()
            let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id,
                selectionGeneration: 1, requestID: "mutation-\(UUID().uuidString.lowercased())")
            try library.reserveRun(owner)
            _ = try await library.beginExecution(prompt: "Create one reviewed fixture file",
                userMessageID: UUID(), assistantMessageID: UUID(),
                provider: .init(kind: provider == .codex ? .codex : .claude,
                    providerId: provider == .codex ? "codex" : "claude", modelId: "fixture", baseUrl: ""), owner: owner)
            let h = try await MutationSessionHarness(provider: provider,
                history: (library: library, owner: owner, profile: ownerID))
            defer { h.close() }
            let run = h.start(try h.call("createFile", ["path": "durable.txt", "text": "durable fixture\n"]))
            let review = try await h.waitForReview()
            h.store.resolveReview(id: review.id, approved: true)
            try await run.wait()
            XCTAssertNil(run.error)
            let record = try XCTUnwrap(library.thread(id: thread.id)?.toolHistory?.records.first)
            XCTAssertEqual(record.toolName, "createFile")
            XCTAssertEqual(record.review?.disposition, .acceptedForThisAttempt)
            XCTAssertEqual(record.outcome?.status, .completed)
            XCTAssertEqual(record.delivery, .delivered)
            XCTAssertEqual(record.outcome?.output,
                NativeChatToolOutput(observedUTF8: String(decoding: try h.nativeReceipt(0), as: UTF8.self)))
            _ = try await library.completeExecution(text: "Fixture file created", finishReason: "stop", usage: nil, owner: owner)
            library.releaseRun(owner)
            let drained = await library.drain()
            XCTAssertTrue(drained)
            let historyFile = history.root.appendingPathComponent("chats-v2/\(thread.id.uuidString)/messages.jsonl")
            let before = try Data(contentsOf: historyFile)
            let reopened = NativeChatLibraryService(ownerID: ownerID, profile: profile, storage: storage)
            await reopened.load()
            XCTAssertEqual(reopened.thread(id: thread.id)?.toolHistory?.records, [record])
            XCTAssertEqual(reopened.thread(id: thread.id)?.toolHistory?.records.first?.review?.disposition,
                .acceptedForThisAttempt)
            XCTAssertEqual(try Data(contentsOf: historyFile), before)
            settled = await reopened.drain()
            XCTAssertTrue(settled)
        }
    }

    func testFiveReviewedNativeMutationsPublishVerifiedResultsThroughSession() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let h = try await MutationSessionHarness(provider: provider); defer { h.close() }
            let before = "original 🌱\n", after = "replacement 🌱\n"
            let operations: [(String, [String: Any], String?)] = [
                ("createFile", ["path": "a", "text": before], before),
                ("replaceFile", ["path": "a", "text": after, "expectedHash": digest(before)], after),
                ("editFile", ["path": "a", "oldText": "replacement", "newText": "edited", "expectedHash": digest(after)], "edited 🌱\n"),
                ("createDirectory", ["path": "folder"], nil),
                ("movePath", ["path": "a", "destination": "folder/b"], "edited 🌱\n")
            ]
            for (index, operation) in operations.enumerated() {
                let (name, arguments, text) = operation
                let result = h.start(try h.call(name, arguments, index: index))
                let review = try await h.waitForReview()
                XCTAssertEqual(review.toolName, name)
                XCTAssertEqual(h.writes.count, index)
                h.store.resolveReview(id: review.id, approved: true)
                try await result.wait()
                XCTAssertNil(result.error)
                let receiptData = try h.nativeReceipt(index)
                let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: receiptData) as? [String: Any])
                let path = arguments["destination"] as? String ?? arguments["path"] as! String
                if let text {
                    XCTAssertEqual(try Data(contentsOf: h.root.appendingPathComponent(path)), Data(text.utf8))
                    XCTAssertEqual(receipt["sha256"] as? String, digest(text))
                    XCTAssertEqual(receipt["byteCount"] as? Int, text.utf8.count)
                } else { XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: h.root.appendingPathComponent(path).path), []) }
                XCTAssertEqual(h.writes.count, index + 1)
                XCTAssertFalse(h.store.isApplying); XCTAssertNil(h.store.pendingReview)
            }
            let ledger = await h.session.ledger
            XCTAssertEqual(ledger.calls, 5); XCTAssertEqual(ledger.readBytes, 0)
            XCTAssertEqual(h.releases, 5)
            try await h.session.finishVendorTurn()
        }
    }

    func testApproveForMePublishesNativeFileEditsForBothProvidersWithoutApproval() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let h = try await MutationSessionHarness(provider: provider, mode: .approveForMe)
            defer { h.close() }
            let original = "fixture before"
            let updated = "fixture after"
            let create = try h.call("createFile", ["path": "fixture.txt", "text": original])
            let replace = try h.call("replaceFile", ["path": "fixture.txt", "text": updated,
                "expectedHash": digest(original)], index: 1)
            for (index, call) in [create, replace].enumerated() {
                let run = h.start(call)
                try await run.wait()
                XCTAssertNil(run.error)
                XCTAssertNil(h.store.pendingReview)
                XCTAssertEqual(h.writes.count, index + 1)
                guard h.writes.count == index + 1 else { return XCTFail("Missing verified mutation receipt") }
                XCTAssertTrue(try h.nativeSuccess(index))
            }
            XCTAssertEqual(try String(contentsOf: h.root.appendingPathComponent("fixture.txt"), encoding: .utf8), updated)
            XCTAssertEqual(h.releases, 2)
            try await h.session.finishVendorTurn()
        }
    }

    func testNativeDeclinePublishesFailureAndCancelledReviewPublishesNothing() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let cases: [(String, [String: Any])] = [
                ("createFile", ["path": "declined", "text": "must not write"]),
                ("replaceFile", ["path": "source", "text": "must not write", "expectedHash": digest("source bytes")]),
                ("editFile", ["path": "source", "oldText": "source", "newText": "changed", "expectedHash": digest("source bytes")]),
                ("createDirectory", ["path": "declined"]),
                ("movePath", ["path": "source", "destination": "declined"])
            ]
            for (name, arguments) in cases { for cancel in [false, true] {
                let h = try await MutationSessionHarness(provider: provider); defer { h.close() }
                try Data("source bytes".utf8).write(to: h.root.appendingPathComponent("source"))
                let run = h.start(try h.call(name, arguments))
                let review = try await h.waitForReview()
                if cancel {
                    h.session.cancelAdmission()
                    XCTAssertFalse(h.binding.publicationFence.authorize(grantID: h.binding.configuration.grantId))
                    run.task?.cancel()
                } else { h.store.resolveReview(id: review.id, approved: false) }
                try await run.wait()
                XCTAssertFalse(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("declined").path))
                XCTAssertEqual(try Data(contentsOf: h.root.appendingPathComponent("source")), Data("source bytes".utf8))
                XCTAssertNil(h.store.pendingReview); XCTAssertFalse(h.store.isApplying); XCTAssertEqual(h.releases, 0)
                if cancel { XCTAssertNotNil(run.error); XCTAssertTrue(h.writes.values.isEmpty) }
                else {
                    XCTAssertNil(run.error)
                    XCTAssertEqual(h.writes.count, 1)
                    XCTAssertFalse(try h.nativeSuccess(0))
                    XCTAssertTrue(String(decoding: try h.nativeReceipt(0), as: UTF8.self).contains("declined"))
                }
            } }
        }
    }

    func testCancellationAfterRealCommitPreservesDiskEvidenceButRefusesPublication() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let gate = MutationReplyGate()
            let h = try await MutationSessionHarness(provider: provider, prepareGate: gate); defer { h.close() }
            let run = h.start(try h.call("createFile", ["path": "committed", "text": "committed native bytes\n"]))
            defer { Task { await gate.release() } }
            let review = try await h.waitForReview()
            h.store.resolveReview(id: review.id, approved: true)
            try await waitUntil { await gate.entered }
            XCTAssertEqual(try String(contentsOf: h.root.appendingPathComponent("committed"), encoding: .utf8), "committed native bytes\n")
            XCTAssertEqual(h.store.mutationStatus, "Saved and verified: committed")
            XCTAssertEqual(h.releases, 1)
            let capturedReceipt = await gate.receipt
            let projected = try XCTUnwrap(capturedReceipt)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: projected) as? [String: Any])
            XCTAssertEqual(object["sha256"] as? String, digest("committed native bytes\n"))
            let recovery = try XCTUnwrap(object["recoveryPath"] as? String)
            XCTAssertTrue(FileManager.default.fileExists(atPath: h.root.appendingPathComponent(recovery + "/verified.json").path))
            h.session.cancelAdmission()
            XCTAssertFalse(h.binding.publicationFence.authorize(grantID: h.binding.configuration.grantId))
            run.task?.cancel()
            // The exact native result is held at prepare, before physical publication.
            XCTAssertFalse(run.finished); XCTAssertTrue(h.writes.values.isEmpty)
            await gate.release()
            try await run.wait()
            XCTAssertNotNil(run.error); XCTAssertTrue(h.writes.values.isEmpty)
            XCTAssertEqual(try String(contentsOf: h.root.appendingPathComponent("committed"), encoding: .utf8), "committed native bytes\n")
            XCTAssertEqual(h.store.mutationStatus, "Saved and verified: committed")
        }
    }

    func testNativeCommitCheckpointRevocationDistinguishesNoWriteFromUncertainWrite() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            for afterCommit in [false, true] {
                let checkpoint = MutationFenceCheckpoint(afterCommit: afterCommit)
                let h = try await MutationSessionHarness(provider: provider, checkpoint: checkpoint); defer { h.close() }
                let run = h.start(try h.call("createFile", ["path": "boundary", "text": "native boundary bytes\n"]))
                let review = try await h.waitForReview()
                h.store.resolveReview(id: review.id, approved: true)
                try await run.wait()
                XCTAssertTrue(checkpoint.reached)
                XCTAssertNotNil(run.error); XCTAssertTrue(h.writes.values.isEmpty)
                XCTAssertFalse(h.binding.publicationFence.authorize(grantID: h.binding.configuration.grantId))
                XCTAssertEqual(h.releases, 1); XCTAssertFalse(h.store.isApplying)
                let target = h.root.appendingPathComponent("boundary")
                if afterCommit {
                    XCTAssertEqual(try Data(contentsOf: target), Data("native boundary bytes\n".utf8))
                    XCTAssertTrue(h.store.mutationStatus?.contains("may have changed") == true)
                    XCTAssertTrue(h.store.mutationStatus?.contains("Do not retry automatically") == true)
                } else {
                    XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
                    XCTAssertTrue(h.store.mutationStatus?.contains("No destination file was written") == true)
                }
                let journals = try FileManager.default.contentsOfDirectory(atPath: h.root.path)
                    .filter { $0.hasPrefix(".fusion-agent-recovery-") && $0 != ".fusion-agent-recovery-lock" && $0 != ".fusion-agent-recovery-archive" }
                XCTAssertEqual(journals.count, 1)
                let journal = h.root.appendingPathComponent(try XCTUnwrap(journals.first))
                XCTAssertTrue(FileManager.default.fileExists(atPath: journal.appendingPathComponent("intent.json").path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: journal.appendingPathComponent("verified.json").path))
            }
        }
    }

    func testClaudeFullAccessReviewsContentWritesButNotFolderCreationOrMoves() async throws {
        let h = try await MutationSessionHarness(provider: .claude, mode: .fullAccess)
        defer { h.close() }
        let operations: [(String, [String: Any])] = [
            ("createFile", ["path": "a", "text": "first"]),
            ("replaceFile", ["path": "a", "text": "second", "expectedHash": digest("first")]),
            ("editFile", ["path": "a", "oldText": "second", "newText": "third", "expectedHash": digest("second")]),
            ("createDirectory", ["path": "folder"]),
            ("movePath", ["path": "a", "destination": "folder/b"])
        ]
        for (index, operation) in operations.enumerated() {
            let run = h.start(try h.call(operation.0, operation.1, index: index))
            try await run.wait()
            XCTAssertNil(run.error)
            XCTAssertNil(h.store.pendingReview)
            XCTAssertTrue(try h.nativeSuccess(index))
            _ = try h.nativeReceipt(index)
        }
        XCTAssertEqual(try Data(contentsOf: h.root.appendingPathComponent("folder/b")), Data("third".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("a").path))
        XCTAssertEqual(h.releases, 5)
        try await h.session.finishVendorTurn()
    }

    // These exercise real native stores/writers under two scoped tool sessions.
    // The publisher is a fixture: this does not prove shared vendor transport or
    // physical process cleanup. Identical call IDs are deliberately reused.
    func testSameAccountProjectSessionsProgressIndependentlyThroughReviewedFiles() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let account = UUID()
            let a = try await MutationSessionHarness(provider: provider, accountID: account, threadID: "alpha")
            let b = try await MutationSessionHarness(provider: provider, accountID: account, threadID: "beta")
            defer { a.close(); b.close() }
            let aRun = a.start(try a.call("createFile", ["path": "same.txt", "text": "alpha"] ))
            let aReview = try await a.waitForReview()
            let bRun = b.start(try b.call("createFile", ["path": "same.txt", "text": "beta"] ))
            let bReview = try await b.waitForReview()
            XCTAssertNotEqual(aReview.id, bReview.id)
            XCTAssertNotEqual(a.binding.configuration.grantId, b.binding.configuration.grantId)
            XCTAssertFalse(aRun.finished); XCTAssertFalse(bRun.finished)
            b.store.resolveReview(id: bReview.id, approved: true)
            try await bRun.wait()
            XCTAssertNil(bRun.error)
            XCTAssertFalse(aRun.finished, "B must finish while A's real native review is still pending")
            XCTAssertEqual(a.store.pendingReview?.id, aReview.id)
            XCTAssertFalse(FileManager.default.fileExists(atPath: a.root.appendingPathComponent("same.txt").path))
            XCTAssertEqual(try Data(contentsOf: b.root.appendingPathComponent("same.txt")), Data("beta".utf8))
            XCTAssertEqual(a.writes.count, 0); XCTAssertEqual(b.writes.count, 1)
            a.store.resolveReview(id: aReview.id, approved: true)
            try await aRun.wait()
            XCTAssertNil(aRun.error)
            for (h, text) in [(a, "alpha"), (b, "beta")] {
                let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: h.nativeReceipt(0)) as? [String: Any])
                XCTAssertEqual(receipt["sha256"] as? String, digest(text))
                XCTAssertEqual(try Data(contentsOf: h.root.appendingPathComponent("same.txt")), Data(text.utf8))
                XCTAssertEqual(h.releases, 1)
                try await h.session.finishVendorTurn()
            }
        }
    }

    func testCancelledCommittedProjectDoesNotStopSiblingReadEditAndMove() async throws {
        for provider in [NativeSubscriptionReadCapability.Provider.codex, .claude] {
            let account = UUID(), gate = MutationReplyGate()
            let a = try await MutationSessionHarness(provider: provider, mode: .fullAccess,
                prepareGate: gate, accountID: account, threadID: "alpha")
            let b = try await MutationSessionHarness(provider: provider, mode: .fullAccess,
                accountID: account, threadID: "beta")
            defer { a.close(); b.close(); Task { await gate.release() } }
            let aRun = a.start(try a.call("createFile", ["path": "same.txt", "text": "alpha committed"] ))
            try await waitUntil { await gate.entered }
            XCTAssertNil(a.store.pendingReview)
            XCTAssertEqual(try Data(contentsOf: a.root.appendingPathComponent("same.txt")), Data("alpha committed".utf8))
            a.session.cancelAdmission(); aRun.task?.cancel()
            XCTAssertFalse(a.binding.publicationFence.authorize(grantID: a.binding.configuration.grantId))
            XCTAssertTrue(b.binding.publicationFence.authorize(grantID: b.binding.configuration.grantId))
            let operations: [(String, [String: Any])] = [
                ("createFile", ["path": "same.txt", "text": "beta"]),
                ("replaceFile", ["path": "same.txt", "text": "beta replacement", "expectedHash": digest("beta")]),
                ("editFile", ["path": "same.txt", "oldText": "replacement", "newText": "edited", "expectedHash": digest("beta replacement")]),
                ("createDirectory", ["path": "folder"]),
                ("movePath", ["path": "same.txt", "destination": "folder/same.txt"]),
                ("readFile", ["path": "folder/same.txt"])
            ]
            for (index, operation) in operations.enumerated() {
                let run = b.start(try b.call(operation.0, operation.1, index: index))
                try await run.wait()
                XCTAssertNil(run.error); XCTAssertTrue(try b.nativeSuccess(index))
                XCTAssertNil(b.store.pendingReview)
                XCTAssertFalse(aRun.finished, "A's held publication root must remain owned throughout B's work")
            }
            XCTAssertEqual(b.writes.count, 6); XCTAssertEqual(b.releases, 5)
            let readResult = try b.resultObject(5)
            let readBlocks = try XCTUnwrap(readResult[provider == .claude ? "content" : "contentItems"] as? [[String: Any]])
            let readText = try XCTUnwrap(readBlocks.last?["text"] as? String)
            if provider == .claude {
                XCTAssertEqual(readText, "beta edited")
            } else {
                let readReceipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(readText.utf8)) as? [String: Any])
                XCTAssertEqual(readReceipt["text"] as? String, "beta edited")
            }
            XCTAssertEqual(try Data(contentsOf: b.root.appendingPathComponent("folder/same.txt")), Data("beta edited".utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: b.root.appendingPathComponent("same.txt").path))
            XCTAssertEqual(try Data(contentsOf: a.root.appendingPathComponent("same.txt")), Data("alpha committed".utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: a.root.appendingPathComponent("folder").path))
            XCTAssertTrue(a.writes.values.isEmpty)
            try await b.session.finishVendorTurn()
            XCTAssertFalse(aRun.finished)
            await gate.release()
            try await aRun.wait()
            XCTAssertNotNil(aRun.error); XCTAssertTrue(a.writes.values.isEmpty)
            let settlement = await a.session.cancelAndDrain()
            XCTAssertEqual(settlement, .settled)
            XCTAssertEqual(a.releases, 1); XCTAssertFalse(a.store.isApplying)
        }
    }

    func testSiblingScopeCannotBorrowAnotherProjectWriter() async throws {
        // Codex identifies runs by exact thread/turn within the shared account.
        let account = UUID()
        let a = try await MutationSessionHarness(mode: .fullAccess, accountID: account, threadID: "alpha")
        let b = try await MutationSessionHarness(mode: .fullAccess, accountID: account, threadID: "beta")
        defer { a.close(); b.close() }
        let foreign = try b.call("createFile", ["path": "same.txt", "text": "must not cross"])
        let refused = a.start(foreign)
        try await refused.wait()
        XCTAssertEqual(refused.error as? NativeSubscriptionToolError, .invalidIdentity)
        XCTAssertEqual(a.releases, 0); XCTAssertTrue(a.writes.values.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.root.appendingPathComponent("same.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.root.appendingPathComponent("same.txt").path))
        XCTAssertTrue(b.binding.publicationFence.authorize(grantID: b.binding.configuration.grantId))
        let own = b.start(foreign)
        try await own.wait()
        XCTAssertNil(own.error)
        XCTAssertNil(b.store.pendingReview)
        XCTAssertEqual(try Data(contentsOf: b.root.appendingPathComponent("same.txt")), Data("must not cross".utf8))
        XCTAssertEqual(b.writes.count, 1); XCTAssertEqual(b.releases, 1)
        try await b.session.finishVendorTurn()
    }

    private func waitUntil(_ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await predicate()) {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    private func digest(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
}

@MainActor
private final class MutationSessionRun {
    var task: Task<Void, Never>?
    var finished = false
    var error: Error?
    func wait() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !finished {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private final class MutationSessionWrites: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [Data] = []
    var values: [Data] { lock.withLock { bytes } }
    var count: Int { lock.withLock { bytes.count } }
    func append(_ value: Data) { lock.withLock { bytes.append(value) } }
}

private actor MutationReplyGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var open = false
    var entered = false
    var receipt: Data?
    func hold(_ projection: NativeSubscriptionToolProjection) async {
        receipt = projection.sourceReceiptUTF8; entered = true
        if !open { await withCheckedContinuation { continuation = $0 } }
    }
    func release() { open = true; continuation?.resume(); continuation = nil }
}

private final class MutationFenceCheckpoint: @unchecked Sendable {
    private let lock = NSLock()
    private var fence: NativeWorkspacePublicationFence?
    private var didReach = false
    let afterCommit: Bool
    init(afterCommit: Bool) { self.afterCommit = afterCommit }
    var reached: Bool { lock.withLock { didReach } }
    func install(_ fence: NativeWorkspacePublicationFence) { lock.withLock { self.fence = fence } }
    func hit(_ boundary: NativeAgentMutationBoundary) throws {
        let target: Bool
        switch boundary {
        case .beforeCommit: target = !afterCommit
        case .afterCommit: target = afterCommit
        case .recoveryReady: target = false
        }
        guard target else { return }
        let original = lock.withLock { didReach = true; return fence }
        original?.revoke()
        if afterCommit { throw NativeRuntimeError.cancelled }
    }
}

@MainActor
private final class MutationSessionHarness {
    let root: URL
    let store: NativeAgentWorkspaceAccessStore
    let provider: NativeSubscriptionReadCapability.Provider
    let writes = MutationSessionWrites()
    let scope: NativeSubscriptionVendorScope
    var binding: NativeWorkspaceRunBinding!
    var session: NativeSubscriptionToolSession!
    var releases = 0
    private var runs: [MutationSessionRun] = []

    init(provider: NativeSubscriptionReadCapability.Provider = .codex,
         mode: NativeAgentApprovalMode = .reviewChanges,
         prepareGate: MutationReplyGate? = nil, checkpoint: MutationFenceCheckpoint? = nil,
         accountID: UUID = UUID(), threadID: String = "thread",
         history: (library: NativeChatLibraryService, owner: NativeChatRunOwner, profile: LocalProfileID)? = nil) async throws {
        self.provider = provider
        let settings = NativeAgentApprovalSettings()
        settings.setMode(mode)
        store = NativeAgentWorkspaceAccessStore(approvalSettings: settings)
        root = URL(fileURLWithPath: "/private/tmp/fusion-mutation-session-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        scope = provider == .claude ? .claude(session: UUID()) : .codex(session: accountID, thread: try .init(threadID), turn: try .init("turn"))
        let host = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true, mutationCheckpoint: { try checkpoint?.hit($0) })
        let selection = ProjectSelectionContext(requestID: UUID(), windowID: UUID(), profileID: history?.profile ?? LocalProfileID(), grantID: ProjectGrantID(),
            grantRevision: 1, rootIdentity: host.rootIdentity, displayName: host.displayName, persistence: .sessionOnly)
        store.acquireMutationLease = { [weak self] _, _ in NativeAgentEditorMutationLease { self?.releases += 1 } }
        await store.replaceHost(host, selection: selection)
        if mode == .reviewChanges { store.requireApprovalForSession() }
        binding = try XCTUnwrap(store.binding(selection: selection, isCurrent: { true }))
        if let history {
            binding = binding.withChatHistoryBridge(NativeChatToolHistoryCapture.bridge(
                library: history.library, owner: history.owner, tracksPublication: true))
        }
        checkpoint?.install(binding.publicationFence)
        let writes = writes
        let publisher = NativeSubscriptionToolPublisher(prepare: { identity, projection in
            await prepareGate?.hold(projection)
            return try .encode(identity: identity, projection: projection)
        }, publish: { reply, admission in try admission.perform { writes.append(reply.bytes) } }, cancelAndDrain: { true })
        let capability = try NativeSubscriptionReadCapability(provider: provider, verifiedVersion: provider == .claude ? "2.1.133" : NativeCodexProtocol.supportedVersion,
            transfer: .init(frameBytes: 4194304, replyBytesPerTurn: 16777216, maximumProjectedTextUTF16Units: provider == .claude ? 500000 : 2097152), workspaceCapability: .reviewedMutations)
        session = try NativeSubscriptionToolSession(binding: .init(requestID: history?.owner.requestID ?? UUID().uuidString.lowercased(), subscriptionConnectionID: accountID.uuidString,
            workspace: binding, isCurrent: { true }), scope: scope, capability: capability, publisher: publisher,
            budget: NativeSubscriptionRunBudget(remaining: .seconds(30)))
    }
    func call(_ name: String, _ arguments: [String: Any], index: Int = 0) throws -> NativeSubscriptionVendorCall {
        .init(identity: .init(scope: scope, rpc: .integer(Int64(index)), call: try .init("call-" + String(index)), message: provider == .claude ? try .init("message-" + String(index)) : nil,
              outerControl: provider == .claude ? try .init("outer-" + String(index)) : nil),
              nativeToolName: name, argumentsJSON: try JSONSerialization.data(withJSONObject: arguments))
    }
    func start(_ call: NativeSubscriptionVendorCall) -> MutationSessionRun {
        let run = MutationSessionRun(); runs.append(run)
        let session = session!
        run.task = Task {
            do { try await session.submit(call) } catch { run.error = error }
            run.finished = true
        }
        return run
    }
    func waitForReview() async throws -> NativeAgentMutationReview {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while store.pendingReview == nil {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
        return try XCTUnwrap(store.pendingReview)
    }
    func resultObject(_ index: Int) throws -> [String: Any] {
        let outer = try XCTUnwrap(JSONSerialization.jsonObject(with: writes.values[index]) as? [String: Any])
        if provider == .codex { return try XCTUnwrap(outer["result"] as? [String: Any]) }
        let response = try XCTUnwrap(outer["response"] as? [String: Any])
        let payload = try XCTUnwrap(response["response"] as? [String: Any])
        let mcp = try XCTUnwrap(payload["mcp_response"] as? [String: Any])
        return try XCTUnwrap(mcp["result"] as? [String: Any])
    }
    func nativeSuccess(_ index: Int) throws -> Bool {
        let result = try resultObject(index)
        if provider == .codex { return try XCTUnwrap(result["success"] as? Bool) }
        return !(try XCTUnwrap(result["isError"] as? Bool))
    }
    func nativeReceipt(_ index: Int) throws -> Data {
        let result = try resultObject(index)
        let content = try XCTUnwrap(result[provider == .claude ? "content" : "contentItems"] as? [[String: Any]])
        XCTAssertEqual(content.count, 1, "Mutation results must preserve one native receipt block")
        return Data(try XCTUnwrap(content.first?["text"] as? String).utf8)
    }
    func close() {
        session?.cancelAdmission()
        runs.forEach { $0.task?.cancel() }
        store.disconnect()
        // Do not remove evidence beneath an incomplete native handler.
        if runs.allSatisfy({ $0.finished }) { try? FileManager.default.removeItem(at: root) }
    }
}
