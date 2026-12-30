import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeMacPeerRecoveryStoreTests: XCTestCase {
    func testReopenFinishesTheExactTransactionAfterEachDurableWrite() throws {
        for stop in 1...3 {
            let fixture = try makeFixture()
            let writer = try fixture.create()
            let previous = try XCTUnwrap(fixture.profile.load())
            fixture.faults.arm(.stopAfter(stop))
            assertUnavailable { try self.stage(writer, "pending") }

            XCTAssertEqual(try fixture.profile.load() == previous, stop == 1)
            XCTAssertEqual(try fixture.hasPreparedWitness(), stop < 3)
            fixture.faults.arm(nil)
            let reopened = try fixture.open().load(binding: fixture.binding)
            XCTAssertEqual(reopened.revision, 2)
            XCTAssertEqual(reopened.pending?.body, try payload("pending"))
            XCTAssertEqual(reopened.paired, fixture.material)
            XCTAssertFalse(try fixture.hasPreparedWitness())

            let again = try fixture.open().load(binding: fixture.binding)
            XCTAssertEqual(again.pending?.body, reopened.pending?.body)
            XCTAssertEqual(again.revision, reopened.revision)

            try fixture.profile.save(previous)
            XCTAssertThrowsError(try fixture.open().load(binding: fixture.binding)) {
                XCTAssertEqual($0 as? NativeMacPeerRecoveryFailure, .olderState)
            }
        }
    }

    func testFullDiskAtEachWriteKeepsARecoverableWitness() throws {
        for failure in 1...3 {
            let fixture = try makeFixture()
            let writer = try fixture.create()
            let previous = try XCTUnwrap(fixture.profile.load())
            fixture.faults.arm(.fullBefore(failure))
            assertUnavailable { try self.stage(writer, "queued") }

            XCTAssertEqual(try fixture.profile.load() == previous, failure < 3)
            XCTAssertEqual(try fixture.hasPreparedWitness(), failure > 1)
            if failure == 1 {
                XCTAssertEqual(try fixture.open().load(binding: fixture.binding).revision, 1)
            } else {
                assertUnavailable { _ = try fixture.open().load(binding: fixture.binding) }
                XCTAssertTrue(try fixture.hasPreparedWitness(), "Leave the transaction intact while the disk is full")
            }

            fixture.faults.arm(nil)
            let recovered = try fixture.open().load(binding: fixture.binding)
            XCTAssertEqual(recovered.revision, failure == 1 ? 1 : 2)
            let queued = try payload("queued")
            XCTAssertEqual(recovered.pending?.body, failure == 1 ? nil : queued)
            XCTAssertFalse(try fixture.hasPreparedWitness())
        }
    }

    func testReopenFinishesTheFirstSaveEvenBeforeThereIsAProfileFile() throws {
        let fixture = try makeFixture()
        fixture.faults.arm(.stopAfter(1))
        assertUnavailable { _ = try fixture.create() }
        XCTAssertNil(try fixture.profile.load())
        XCTAssertTrue(try fixture.hasPreparedWitness())

        fixture.faults.arm(nil)
        let reopened = try fixture.open().load(binding: fixture.binding)
        XCTAssertEqual(reopened.revision, 1)
        XCTAssertEqual(reopened.paired, fixture.material)
        XCTAssertFalse(try fixture.hasPreparedWitness())
    }

    func testPreparedWitnessRefusesAnyOtherProfileAndForeignAccount() throws {
        let fixture = try makeFixture()
        let writer = try fixture.create()
        let older = try XCTUnwrap(fixture.profile.load())
        try stage(writer, "prior")
        let previous = try XCTUnwrap(fixture.profile.load())
        fixture.faults.arm(.stopAfter(1))
        assertUnavailable { try self.stage(writer, "next") }
        fixture.faults.arm(nil)
        let prepared = try XCTUnwrap(fixture.witness.load())

        for (snapshot, expected) in [(older, NativeMacPeerRecoveryFailure.olderState),
                                     (Data("damaged".utf8), .damaged),
                                     (previous + Data([0x20]), .damaged)] {
            try fixture.profile.save(snapshot)
            XCTAssertThrowsError(try fixture.open().load(binding: fixture.binding)) {
                XCTAssertEqual($0 as? NativeMacPeerRecoveryFailure, expected)
            }
            XCTAssertEqual(try fixture.witness.load(), prepared)
            XCTAssertEqual(try fixture.profile.load(), snapshot)
        }

        try fixture.profile.save(previous)
        let foreign = NativeDeviceLinkBinding(issuer: fixture.binding.issuer, sessionID: fixture.binding.sessionID,
                                              accountBinding: "different-account")
        XCTAssertThrowsError(try fixture.open().load(binding: foreign)) {
            XCTAssertEqual($0 as? NativeMacPeerRecoveryFailure, .differentAccount)
        }
        XCTAssertEqual(try fixture.profile.load(), previous)
        XCTAssertEqual(try fixture.witness.load(), prepared)

        let reopened = try fixture.open().load(binding: fixture.binding)
        XCTAssertEqual(reopened.pending?.body, try payload("next"))
        XCTAssertFalse(try fixture.hasPreparedWitness())
    }

    func testUnpairFinishesAfterInterruptAndRefusesRestoredCopy() throws {
        for stop in 1...3 {
            let fixture = try makeFixture()
            let writer = try fixture.create()
            try stage(writer, "unsettled")
            let earlier = try XCTUnwrap(fixture.profile.load())
            fixture.faults.arm(.stopAfter(stop))
            assertUnavailable { try writer.revokeSavedPair() }
            fixture.faults.arm(nil)

            let reopened = fixture.open()
            XCTAssertThrowsError(try reopened.load(binding: fixture.binding)) {
                XCTAssertEqual($0 as? NativeMacPeerRecoveryFailure, .revoked)
            }
            XCTAssertFalse(try fixture.hasPreparedWitness())
            XCTAssertEqual(reopened.record?.pending?.body, try payload("unsettled"))
            try reopened.revokeSavedPair()
            XCTAssertThrowsError(try reopened.change { $0.revoked = false }) {
                XCTAssertEqual($0 as? NativeMacPeerRecoveryFailure, .revoked)
            }

            try fixture.profile.save(earlier)
            XCTAssertThrowsError(try fixture.open().load(binding: fixture.binding)) {
                XCTAssertEqual($0 as? NativeMacPeerRecoveryFailure, .olderState)
            }
        }
    }

    func testRegisteredUnpairSurvivesInterruptedWriteAndAnotherSignInOnlyRetriesTheTombstone() throws {
        for stop in 1...3 {
            let fixture = try makeFixture()
            let writer = try fixture.create(role: .host)
            try writer.change { $0.webEnrollment = .active }
            try stage(writer, "keep-uncertain")
            let replacement = NativeDeviceLinkBinding(issuer: fixture.binding.issuer, sessionID: UUID(),
                                                       accountBinding: fixture.binding.accountBinding)
            XCTAssertThrowsError(try fixture.open().loadWebRevocation(binding: replacement)) {
                XCTAssertEqual($0 as? NativeMacPeerRecoveryFailure, .differentAccount)
            }
            fixture.faults.arm(.stopAfter(stop))
            assertUnavailable { try writer.revokeSavedPair() }
            fixture.faults.arm(nil)

            let other = NativeDeviceLinkBinding(issuer: fixture.binding.issuer, sessionID: replacement.sessionID,
                                                accountBinding: "other-account")
            XCTAssertThrowsError(try fixture.open().loadWebRevocation(binding: other)) {
                XCTAssertEqual($0 as? NativeMacPeerRecoveryFailure, .differentAccount)
            }
            let copied = NativeMacPeerRecoveryStore(installation: UUID(), profile: fixture.profile,
                                                    witness: fixture.witness)
            XCTAssertThrowsError(try copied.loadWebRevocation(binding: replacement)) {
                XCTAssertEqual($0 as? NativeMacPeerRecoveryFailure, .copied)
            }

            let reopened = fixture.open()
            XCTAssertThrowsError(try reopened.load(binding: replacement)) {
                XCTAssertEqual($0 as? NativeMacPeerRecoveryFailure, .differentAccount)
            }
            XCTAssertEqual(try reopened.loadWebRevocation(binding: replacement), fixture.material.linkId)
            XCTAssertNil(reopened.record, "Only the original link identifier may leave the revoke-only scope")
            assertUnavailable { try reopened.change { $0.pending = nil } }
            assertUnavailable { try reopened.completeWebRevocation(linkID: "different-link") }
            try reopened.completeWebRevocation(linkID: fixture.material.linkId)

            XCTAssertNil(try fixture.open().loadWebRevocation(binding: replacement))
            let original = fixture.open()
            XCTAssertThrowsError(try original.load(binding: fixture.binding)) {
                XCTAssertEqual($0 as? NativeMacPeerRecoveryFailure, .revoked)
            }
            XCTAssertNil(original.record?.webRevocationPending)
            XCTAssertEqual(original.record?.pairRole, .host)
            XCTAssertEqual(original.record?.pending?.body, try payload("keep-uncertain"))
            XCTAssertFalse(try fixture.hasPreparedWitness())
        }
    }

    func testRestartDistinguishesUncertainDispatchFromConfirmedReceiptAndExpiresConfirmation() throws {
        let fixture = try makeFixture()
        let writer = try fixture.create(role: .guest)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let first = Data(repeating: 7, count: 32)
        let second = Data(repeating: 8, count: 32)
        let outbound = NativeMacPeerRecoveryStore.SendAttempt(
            digest: Data(repeating: 9, count: 32),
            from: .init(generation: 1, challenge: NativeDeviceLinkCrypto.base64url(first)),
            to: .init(generation: 2, challenge: NativeDeviceLinkCrypto.base64url(second)),
            firstAttemptAt: now)
        let body = try payload("outbound")
        try writer.change { $0.pending = .init(body: body, mayHaveBeenSent: true, attempt: outbound) }
        XCTAssertTrue(try writer.beginReceiving(digest: first, now: now))
        XCTAssertTrue(try writer.beginReceiving(digest: second, now: now))
        fixture.faults.arm(.stopAfter(1))
        assertUnavailable { try writer.confirmReceived(digest: second) }
        fixture.faults.arm(nil)

        let reopened = fixture.open()
        let saved = try reopened.load(binding: fixture.binding)
        XCTAssertEqual(saved.pairRole, .guest)
        XCTAssertEqual(saved.pending?.attempt, outbound)
        XCTAssertEqual(saved.pending?.mayHaveBeenSent, true)
        XCTAssertEqual(reopened.receivedDelivery(digest: first, now: now), .started)
        XCTAssertEqual(reopened.receivedDelivery(digest: second, now: now), .delivered)
        XCTAssertFalse(try reopened.beginReceiving(digest: first, now: now))
        XCTAssertFalse(try reopened.beginReceiving(digest: second, now: now))
        let end = now.addingTimeInterval(24 * 60 * 60)
        XCTAssertTrue(outbound.isWithinReceiptWindow(at: end.addingTimeInterval(-1)))
        XCTAssertFalse(outbound.isWithinReceiptWindow(at: end))
        XCTAssertFalse(outbound.isWithinReceiptWindow(at: now.addingTimeInterval(-1)))
        XCTAssertNil(reopened.receivedDelivery(digest: second, now: end))
        XCTAssertEqual(reopened.record?.pending?.body, body)
    }

    #if DEBUG && !FUSION_RELEASE_BUILD
    func testPauseIntentAndUncertainFrameSurviveAnInterruptedProtectedWrite() throws {
        let fixture = try makeFixture()
        let writer = try fixture.create(role: .host)
        let body = try payload("uncertain-before-pause")
        try writer.change {
            $0.webEnrollment = .active
            $0.fusionWebAllowed = true
            $0.pending = .init(body: body, mayHaveBeenSent: true)
        }
        let choice = UUID()
        fixture.faults.arm(.stopAfter(1))
        assertUnavailable {
            try writer.change {
                $0.fusionWebAllowed = false
                $0.webPauseIntent = .init(generation: choice, paused: true, attemptedRevision: nil)
            }
        }
        fixture.faults.arm(nil)
        let reopened = try fixture.open().load(binding: fixture.binding)
        XCTAssertEqual(reopened.fusionWebAllowed, false)
        XCTAssertEqual(reopened.webPauseIntent?.generation, choice)
        XCTAssertEqual(reopened.webPauseIntent?.paused, true)
        XCTAssertNil(reopened.webPauseIntent?.attemptedRevision)
        XCTAssertEqual(reopened.pending?.body, body)
        XCTAssertEqual(reopened.pending?.mayHaveBeenSent, true)
    }

    func testControllerReceiptAndAppliedRunRecoverAcrossEveryDurableWrite() throws {
        for interruption in 1...3 {
            let fixture = try makeFixture()
            let owner = LocalProfileID()
            let writer = try fixture.create()
            let digest = Data(repeating: 4, count: 32)
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let runID = UUID().uuidString.lowercased()
            let body = NativeDeviceLinkBody.reply(runId: runID, text: "One reply")

            fixture.faults.arm(.stopAfter(interruption))
            assertUnavailable { _ = try writer.retainControllerEvent(body, digest: digest, owner: owner, now: now) }
            fixture.faults.arm(nil)
            let pending = fixture.open()
            _ = try pending.load(binding: fixture.binding)
            XCTAssertEqual(pending.receivedDelivery(digest: digest, now: now), .delivered)
            let event = try XCTUnwrap(pending.controllerInbox(owner: owner).events.first)
            XCTAssertEqual(try event.decode(), body)
            XCTAssertFalse(try pending.retainControllerEvent(body, digest: digest, owner: owner, now: now))
            XCTAssertEqual(try pending.controllerInbox(owner: owner).events.count, 1)
            XCTAssertThrowsError(try pending.controllerInbox(owner: LocalProfileID())) {
                XCTAssertEqual($0 as? NativeMacPeerRecoveryFailure, .differentAccount)
            }

            var run = NativeMacLinkedChatClient.Run(id: runID, threadID: nil, projectID: nil,
                linkedChatID: UUID().uuidString.lowercased(), prompt: "One question", modelID: nil)
            run.started = true
            run.reply = "One reply"
            fixture.faults.arm(.stopAfter(interruption))
            assertUnavailable {
                try pending.saveControllerCheckpoint(.init(activeRun: run), owner: owner, consumed: digest)
            }
            fixture.faults.arm(nil)
            let applied = fixture.open()
            _ = try applied.load(binding: fixture.binding)
            let inbox = try applied.controllerInbox(owner: owner)
            XCTAssertEqual(inbox.checkpoint.activeRun?.reply, "One reply")
            XCTAssertTrue(inbox.events.isEmpty)
            XCTAssertEqual(applied.receivedDelivery(digest: digest, now: now), .delivered)
            XCTAssertFalse(try applied.retainControllerEvent(body, digest: digest, owner: owner, now: now))
            try applied.revokeSavedPair()
            XCTAssertNil(applied.record?.controller)
        }
    }
    #endif

    private func payload(_ request: String) throws -> String {
        try NativeDeviceLinkBody.listProjects(requestId: request).json()
    }

    private func stage(_ writer: NativeMacPeerRecoveryStore, _ request: String) throws {
        let body = try payload(request)
        try writer.change { $0.pending = .init(body: body, mayHaveBeenSent: false) }
    }

    private func assertUnavailable(_ operation: () throws -> Void, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try operation(), file: file, line: line) {
            XCTAssertEqual($0 as? NativeMacPeerRecoveryFailure, .unavailable, file: file, line: line)
        }
    }

    private func makeFixture() throws -> RecoveryTransactionFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fusion-peer-journal-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return try RecoveryTransactionFixture(root: root)
    }
}

@MainActor private struct RecoveryTransactionFixture {
    let installation = UUID()
    let faults = RecoveryWriteFaults()
    let profile: RecoveryFixtureFile
    let witness: RecoveryFixtureFile
    let binding: NativeDeviceLinkBinding
    let material: NativeDeviceLinkMaterial

    init(root: URL) throws {
        let privateProfile = root.appendingPathComponent("profile")
        let privateWitness = root.appendingPathComponent("protected-witness")
        for directory in [privateProfile, privateWitness] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        profile = RecoveryFixtureFile(url: privateProfile.appendingPathComponent("peer"), faults: faults)
        witness = RecoveryFixtureFile(url: privateWitness.appendingPathComponent("anchor"), faults: faults)
        let issuer = try NativeIssuer("https://mac-recovery.example.test")
        let account = NativeDeviceLinkCrypto.accountBinding(issuer: issuer.rawValue, ownerID: "synthetic-owner")
        binding = .init(issuer: issuer, sessionID: UUID(), accountBinding: account)
        material = .init(origin: issuer.rawValue, accountBinding: account, linkId: String(repeating: "c", count: 32),
                         localPublicKey: NativeDeviceLinkCrypto.base64url(Data(repeating: 1, count: 32)),
                         peerPublicKey: NativeDeviceLinkCrypto.base64url(Data(repeating: 2, count: 32)),
                         sendKey: Data(repeating: 3, count: 32), receiveKey: Data(repeating: 4, count: 32))
    }

    func open() -> NativeMacPeerRecoveryStore {
        .init(installation: installation, profile: profile, witness: witness)
    }

    func create(role: NativeMacPeerWebFallbackRole? = nil) throws -> NativeMacPeerRecoveryStore {
        let opened = open()
        try opened.create(material: material, binding: binding, role: role)
        return opened
    }

    func hasPreparedWitness() throws -> Bool {
        let bytes = try XCTUnwrap(witness.load())
        let contents = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        return contents["prepared"] != nil
    }
}

private final class RecoveryWriteFaults: @unchecked Sendable {
    enum Fault { case stopAfter(Int), fullBefore(Int) }
    private struct SimulatedStop: Error {}
    private let lock = NSLock()
    private var fault: Fault?
    private var writes = 0

    func arm(_ fault: Fault?) {
        lock.withLock {
            self.fault = fault
            writes = 0
        }
    }

    func write(_ operation: () throws -> Void) throws {
        try lock.withLock {
            writes += 1
            if case .fullBefore(let position) = fault, writes >= position { throw CocoaError(.fileWriteOutOfSpace) }
            try operation()
            if case .stopAfter(let position) = fault, writes == position { throw SimulatedStop() }
        }
    }
}

private struct RecoveryFixtureFile: NativeDeviceLinkSecretStorage {
    let url: URL
    let faults: RecoveryWriteFaults

    func load() throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }
    func save(_ data: Data) throws { try faults.write { try data.write(to: url, options: .atomic) } }
    func delete() throws { try FileManager.default.removeItem(at: url) }
}
