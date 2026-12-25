import AppKit
import CryptoKit
import Foundation
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class NativeDeviceLinkReconnectTests: XCTestCase {
    private let now: Int64 = 1_760_000_000_000

    func testBackoffScheduleRampsWithBoundedJitterCapsUnderLeaseAndResets() {
        var low = NativeDeviceLinkReconnectBackoff(unitRandom: { 0.0 })
        XCTAssertEqual((0..<6).map { _ in low.nextDelay() }, [
            .milliseconds(500),
            .milliseconds(1_000),
            .milliseconds(2_000),
            .milliseconds(4_000),
            .milliseconds(4_000),
            .milliseconds(4_000),
        ])
        XCTAssertEqual(low.cleanRolloverDelay(), .milliseconds(100))
        low.reset()
        XCTAssertEqual(low.attempt, 0)
        XCTAssertEqual(low.nextDelay(), .milliseconds(500))

        var mid = NativeDeviceLinkReconnectBackoff(unitRandom: { 0.5 })
        XCTAssertEqual((0..<5).map { _ in mid.nextDelay() }, [
            .milliseconds(750),
            .milliseconds(1_250),
            .milliseconds(2_300),
            .milliseconds(4_500),
            .milliseconds(4_500),
        ])
        XCTAssertEqual(mid.cleanRolloverDelay(), .milliseconds(175))

        var high = NativeDeviceLinkReconnectBackoff(unitRandom: { 1.0 })
        XCTAssertEqual((0..<5).map { _ in high.nextDelay() }, [
            .milliseconds(1_000),
            .milliseconds(1_500),
            .milliseconds(2_600),
            .milliseconds(5_000),
            .milliseconds(5_000),
        ])
        XCTAssertEqual(high.cleanRolloverDelay(), .milliseconds(250))

        // Out-of-bounds and non-finite samples stay strictly clamped inside the schedule window.
        var clampedNeg = NativeDeviceLinkReconnectBackoff(unitRandom: { -9.0 })
        XCTAssertEqual(clampedNeg.nextDelay(), .milliseconds(500))
        var clampedBig = NativeDeviceLinkReconnectBackoff(unitRandom: { 42.0 })
        XCTAssertEqual(clampedBig.nextDelay(), .milliseconds(1_000))
        var clampedNaN = NativeDeviceLinkReconnectBackoff(unitRandom: { .nan })
        XCTAssertEqual(clampedNaN.nextDelay(), .milliseconds(750))
    }

    func testHostResetsBackoffOnFirstSuccessfulResponseAndResumesInterruptedReply() async throws {
        let binding = try makeBinding()
        let relay = ReconnectMockRelay(binding: binding)
        let storage = ReconnectMemoryStorage()
        let recorder = SleepRecorder()
        let engine = ReconnectStubEngine()

        let host = NativeDeviceLinkHost(
            storage: storage,
            now: { self.now },
            sleep: { duration in try await recorder.record(duration) },
            unitRandom: { 0.5 }
        )
        defer { host.disconnectFixture() }

        try host.useFixture(relay: relay, projects: {
            [.init(id: "project-1", name: "Reconnect Project", isAllowed: true)]
        }, start: { request, valid in
            try engine.prepare(request, valid: valid)
        })
        await host.refreshProjects()
        host.setProjectAllowed("project-1", allowed: true)
        relay.emit(.ready)

        let (linkID, phoneMaterial) = try await pairQR(host: host, relay: relay, binding: binding)
        relay.listedLinks = [linkID]

        // Start a synthetic run and wait for Started + first streamed reply chunk before dropping the stream.
        let runID = "run-restart-1"
        let startWire = try NativeDeviceLinkEnvelope.seal(
            .start(runId: runID, chatId: "chat-1", projectId: "project-1", mode: .askForApproval, prompt: "hello"),
            counter: 1, timestamp: now, material: phoneMaterial
        )
        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: linkID, frame: startWire))
        try await waitUntil("run started") { engine.events != nil }
        engine.events?.yield(.reply("First part "))
        try await waitUntil("started + first chunk delivered") { relay.sentFrames(for: linkID).count >= 2 }

        let beforeRestart = try relay.sentFrames(for: linkID).map {
            try NativeDeviceLinkEnvelope.open($0.1, expectedCounter: $0.0, now: now, material: phoneMaterial)
        }
        XCTAssertEqual(beforeRestart, [
            .message(.started(runId: runID)),
            .message(.reply(runId: runID, text: "First part ")),
        ])

        // Hold readiness and reply coalescing so only reconciliation can flush this active run.
        recorder.clearReconnectSleeps()
        recorder.holdReplyTimer = true
        relay.queuedStreamOutcomes = [
            .throwError(NativeDeviceLinkRelayError.transportUnavailable),
            .throwError(NativeDeviceLinkRelayError.http(status: 409, code: .streamActive)),
        ]
        relay.dropActiveStream(with: NativeDeviceLinkRelayError.streamInterrupted)
        try await waitUntil("the reconnect is waiting for readiness") { recorder.reconnectSleeps.count == 3 }

        let previousReplyTimers = recorder.replyTimers
        engine.events?.yield(.reply("and resumed tail."))
        try await waitUntil("the active run buffered the tail") { recorder.replyTimers == previousReplyTimers + 1 }
        XCTAssertEqual(relay.sentFrames(for: linkID).count, 2)
        relay.emit(.ready)
        try await waitUntil("reconciliation flushed the still-active reply") { relay.sentFrames(for: linkID).count == 3 }

        let replayID = UUID().uuidString.lowercased()
        relay.emit(.frame(id: replayID, linkID: linkID, frame: startWire))
        try await waitUntil("duplicate Start was acknowledged") { relay.didAcknowledge(replayID) }
        XCTAssertEqual(engine.beginCount, 1)

        engine.events?.yield(.finished(.complete))
        engine.events?.finish()

        try await waitUntil("interrupted reply finishes after reconnect") {
            relay.sentFrames(for: linkID).count == 4
        }

        // Three failed stream episodes -> exact midpoint ramp [750 ms, 1250 ms, 2300 ms].
        XCTAssertEqual(recorder.reconnectSleeps, [
            .milliseconds(750),
            .milliseconds(1_250),
            .milliseconds(2_300),
        ])

        let allOpened = try relay.sentFrames(for: linkID).map {
            try NativeDeviceLinkEnvelope.open($0.1, expectedCounter: $0.0, now: now, material: phoneMaterial)
        }
        XCTAssertEqual(allOpened, [
            .message(.started(runId: runID)),
            .message(.reply(runId: runID, text: "First part ")),
            .message(.reply(runId: runID, text: "and resumed tail.")),
            .message(.finished(runId: runID, reason: .complete)),
        ])

        // Drop the stream again immediately (without waiting 60s for clean EOF):
        // because reconcile succeeded on .ready, backoff was already reset to attempt 0 (750 ms).
        recorder.clearReconnectSleeps()
        relay.queuedStreamOutcomes = [.openAndReady]
        relay.dropActiveStream(with: NativeDeviceLinkRelayError.streamInterrupted)
        try await waitUntil("second drop reconnected") { recorder.reconnectSleeps.count == 1 && host.phones.first?.connectionStatus == .online }
        XCTAssertEqual(recorder.reconnectSleeps, [.milliseconds(750)])
    }

    func testFailedReconcileAfterReadyAdvancesBackoffAndCleanRolloverPreservesAttemptZero() async throws {
        let binding = try makeBinding()
        let relay = ReconnectMockRelay(binding: binding)
        let recorder = SleepRecorder()
        let host = NativeDeviceLinkHost(
            storage: ReconnectMemoryStorage(),
            now: { self.now },
            sleep: { duration in try await recorder.record(duration) },
            unitRandom: { 0.5 }
        )
        defer { host.disconnectFixture() }

        // First two streams emit .ready, but links() fails transiently (503), so reconcile fails;
        // third stream reconciles cleanly, then closes cleanly (60s rollover), then next open fails once.
        relay.failLinksRemaining = 2
        relay.queuedStreamOutcomes = [.openAndReady, .openAndReady, .openReadyAndCloseCleanly, .throwError(NativeDeviceLinkRelayError.transportUnavailable), .openAndReady]

        try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in throw NativePhoneRunAdmissionError(.deviceOff) })
        try await waitUntil("five stream cycles settle") { recorder.reconnectSleeps.count == 4 }

        // Cycle 1 & 2 failed during reconcile -> 750 ms, 1250 ms (not prematurely reset on .ready!).
        // Cycle 3 reconciled & closed cleanly -> 175 ms clean rollover.
        // Cycle 4 failed -> 750 ms (attempt 0 preserved across clean rollover!).
        XCTAssertEqual(recorder.reconnectSleeps, [
            .milliseconds(750),
            .milliseconds(1_250),
            .milliseconds(175),
            .milliseconds(750),
        ])
    }

    func testPresenceKeepsTwoLinksSeparateAndClearsOnDisconnectAndUnlink() async throws {
        let binding = try makeBinding()
        let relay = ReconnectMockRelay(binding: binding)
        let recorder = SleepRecorder()
        let host = NativeDeviceLinkHost(storage: ReconnectMemoryStorage(), now: { self.now },
                                        sleep: { duration in try await recorder.record(duration) })
        defer { host.disconnectFixture() }
        try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in
            throw NativePhoneRunAdmissionError(.deviceOff)
        })
        relay.emit(.ready)
        let (first, _) = try await pairQR(host: host, relay: relay, binding: binding)
        let (second, _) = try await pairQR(host: host, relay: relay, binding: binding, offerByte: 0x38)
        relay.listedLinks = [first, second]
        let unknownLink = String(repeating: "A", count: 32)
        XCTAssertEqual(host.peerPresence(for: first), .unknown)
        XCTAssertEqual(host.peerPresence(for: second), .unknown)

        let oldHandler = try XCTUnwrap(relay.currentEventHandler)
        let acknowledged = relay.acknowledgementCount, confirmations = relay.confirmCalls
        relay.emit(.presence(linkID: unknownLink, connected: false))
        relay.emit(.presence(linkID: first, connected: true))
        relay.emit(.presence(linkID: second, connected: false))
        try await waitUntil("presence for both links") {
            host.peerPresence(for: first) == .online && host.peerPresence(for: second) == .offline
        }
        XCTAssertEqual(host.peerPresence(for: unknownLink), .unknown)
        XCTAssertEqual(relay.acknowledgementCount, acknowledged)
        XCTAssertEqual(relay.confirmCalls, confirmations)

        relay.dropActiveStream(with: NativeDeviceLinkRelayError.streamInterrupted)
        try await waitUntil("disconnect clears both observations") {
            host.peerPresence(for: first) == .unknown && host.peerPresence(for: second) == .unknown
        }
        relay.emit(.ready)
        try await waitUntil("both links are verified on the replacement stream") {
            host.phones.count == 2 && host.phones.allSatisfy { $0.connectionStatus == .online }
        }
        try await oldHandler(.presence(linkID: first, connected: false))
        XCTAssertEqual(host.peerPresence(for: first), .unknown)
        XCTAssertEqual(host.peerPresence(for: second), .unknown)

        relay.emit(.presence(linkID: first, connected: true))
        try await waitUntil("first link reports fresh presence") { host.peerPresence(for: first) == .online }
        host.unlink(first)
        XCTAssertEqual(host.peerPresence(for: first), .unknown)

        relay.emit(.presence(linkID: first, connected: false))
        relay.emit(.presence(linkID: second, connected: true))
        try await waitUntil("second link still receives presence") { host.peerPresence(for: second) == .online }
        XCTAssertEqual(host.peerPresence(for: first), .unknown)
    }

    func testSharedStreamReopenClearsPresenceBeforeTheNewReadyEvent() async throws {
        let binding = try makeBinding()
        let relay = ReconnectMockRelay(binding: binding)
        let multiplexer = NativeDeviceLinkStreamMultiplexer(upstream: relay)
        let host = NativeDeviceLinkHost(storage: ReconnectMemoryStorage(), now: { self.now })
        defer { host.disconnectFixture() }
        try host.useFixture(relay: multiplexer.makeClient(), projects: { [] }, start: { _, _ in
            throw NativePhoneRunAdmissionError(.deviceOff)
        })
        relay.emit(.ready)
        let (linked, _) = try await pairQR(host: host, relay: relay, binding: binding)
        relay.emit(.presence(linkID: linked, connected: true))
        try await waitUntil("initial presence") { host.peerPresence(for: linked) == .online }

        let lateSubscriber = Task {
            try await multiplexer.makeClient().receive { _ in }
        }
        defer { lateSubscriber.cancel() }
        try await waitUntil("shared stream clears presence before the new ready") {
            host.peerPresence(for: linked) == .unknown
        }
        relay.emit(.ready)
        relay.emit(.presence(linkID: linked, connected: false))
        try await waitUntil("replacement stream reports offline") { host.peerPresence(for: linked) == .offline }
    }

    func testSavedShareCanBeRemovedWhileUnavailableAndStaysOffWhenItReturns() async throws {
        let owner = LocalProfileID()
        let grantID = UUID().uuidString.lowercased()
        let available = NativeDeviceLinkHost.ProjectChoice(id: grantID, name: "Shared", isAllowed: false)
        let unavailable = NativeDeviceLinkHost.ProjectChoice(id: grantID, name: "Shared", isAllowed: false,
                                                             isEligible: false)
        var choices = [available]
        var readFails = false
        let relay = ReconnectMockRelay(binding: try makeBinding())
        let storage = ReconnectMemoryStorage()
        let host = NativeDeviceLinkHost(storage: storage, now: { self.now })
        defer { host.disconnectFixture() }
        try host.useFixture(relay: relay, sharingOwner: owner, projects: {
            if readFails { throw ProjectError.metadataCorrupt }
            return choices
        }, start: { _, _ in throw NativePhoneRunAdmissionError(.deviceOff) })
        await host.refreshProjects()
        XCTAssertEqual(host.availableProjects.first?.isAllowed, false)
        host.setProjectAllowed(grantID, allowed: true)

        choices = [unavailable]
        await host.refreshProjects()
        XCTAssertTrue(host.availableProjects.isEmpty)
        XCTAssertEqual(host.unavailableSharedProjects.map(\.id), [grantID])
        readFails = true
        await host.refreshProjects()
        XCTAssertTrue(host.unavailableSharedProjects.isEmpty)
        XCTAssertEqual(host.projectSharingSnapshot()?.savedIDs, Set([grantID]))
        readFails = false
        choices = []
        await host.refreshProjects()
        XCTAssertTrue(host.unavailableSharedProjects.isEmpty, "An absent grant supplies no current label")
        let saved = try XCTUnwrap(host.projectSharingSnapshot())
        XCTAssertEqual(saved.savedIDs, [grantID])
        let priorWrites = storage.writeCount
        var ended: [String] = []
        host.endChatAccess = { if case .project(let id) = $0 { ended.append(id) } }
        XCTAssertEqual(try host.revokeSavedProjectShares([grantID], matching: saved), [grantID])
        XCTAssertEqual(storage.writeCount, priorWrites + 1)
        XCTAssertEqual(ended, [grantID])
        XCTAssertThrowsError(try host.revokeSavedProjectShares([grantID], matching: saved))

        choices = [available]
        await host.refreshProjects()
        XCTAssertEqual(host.availableProjects.first?.isAllowed, false)
        XCTAssertTrue(host.unavailableSharedProjects.isEmpty)
        choices = [unavailable]
        await host.refreshProjects()
        host.setProjectAllowed(grantID, allowed: true)
        XCTAssertEqual(host.projectSharingSnapshot()?.savedIDs, Set<String>())
    }

    func testFolderOffClearsConfirmedSameFolderGrantsInOneWrite() async throws {
        let access = RecoveryAccessStub(gates: RecoveryTestGates())
        let owner = access.profile
        let services = NativeProjectServices(profileID: owner, access: access)
        let folder = try shareReference("one")
        let sameName = try shareReference("two")
        let first = try shareGrant(owner: owner)
        let second = try shareGrant(owner: owner)
        let other = try shareGrant(owner: owner)
        let unresolved = try shareGrant(owner: owner)
        let records = [first, second, other, unresolved]
        await access.setRecords(records)
        let storage = ReconnectMemoryStorage()
        let host = NativeDeviceLinkHost(storage: storage, now: { self.now })
        defer { host.disconnectFixture() }
        try host.useFixture(relay: ReconnectMockRelay(binding: makeBinding()), sharingOwner: owner, projects: {
            try await NativeSettingsWorkspaceRouter.phoneProjects(profileID: owner, projectServices: services)
        }, start: { _, _ in throw NativePhoneRunAdmissionError(.deviceOff) })
        await host.refreshProjects()
        for grant in records { host.setProjectAllowed(shareID(grant), allowed: true) }
        let ineligible = try shareGrant(owner: owner, id: second.id, eligible: false)
        let foreign = try shareGrant(owner: LocalProfileID(), id: first.id)
        await access.setRecords([first, ineligible, other, unresolved, foreign])
        await host.refreshProjects()
        XCTAssertEqual(host.unavailableSharedProjects.map(\.id), [shareID(second)])
        let references = [first.id: folder, second.id: folder, other.id: sameName]
        let router = NativeSettingsWorkspaceRouter(resolvePhoneProjectReference: { grant in
            guard let reference = references[grant.id] else { throw ProjectError.rootContinuityUnproven }
            return reference
        })
        let wanted: Set<String> = [shareID(first), shareID(second)]
        let snapshot = try await router.savedFolderShares(for: folder, profileID: owner,
                                                          projectServices: services, host: host, isCurrent: { true })
        XCTAssertEqual(snapshot.confirmedIDs, wanted)
        XCTAssertTrue(snapshot.isShared)
        XCTAssertTrue(snapshot.hasUnresolvedSavedIDs)

        var ended: Set<String> = []
        host.endChatAccess = { if case .project(let id) = $0 { ended.insert(id) } }
        let priorWrites = storage.writeCount
        let removed = try await router.revokeFolderShares(for: folder, profileID: owner,
                                                           projectServices: services, host: host, isCurrent: { true })
        XCTAssertEqual(removed.removedIDs, wanted)
        XCTAssertTrue(removed.hasUnresolvedSavedIDs)
        XCTAssertEqual(ended, wanted)
        XCTAssertEqual(storage.writeCount, priorWrites + 1)
        XCTAssertEqual(host.projectSharingSnapshot()?.savedIDs, Set([shareID(other), shareID(unresolved)]))
        XCTAssertTrue(host.unavailableSharedProjects.isEmpty)
    }

    func testFolderOffRejectsAContextThatChangesDuringResolution() async throws {
        let access = RecoveryAccessStub(gates: RecoveryTestGates())
        let owner = access.profile
        let services = NativeProjectServices(profileID: owner, access: access)
        let grant = try shareGrant(owner: owner)
        await access.setRecords([grant])
        let storage = ReconnectMemoryStorage()
        let host = NativeDeviceLinkHost(storage: storage, now: { self.now })
        defer { host.disconnectFixture() }
        try host.useFixture(relay: ReconnectMockRelay(binding: makeBinding()), sharingOwner: owner, projects: {
            try await NativeSettingsWorkspaceRouter.phoneProjects(profileID: owner, projectServices: services)
        }, start: { _, _ in throw NativePhoneRunAdmissionError(.deviceOff) })
        await host.refreshProjects()
        host.setProjectAllowed(shareID(grant), allowed: true)
        let folder = try shareReference("proof")
        var contextIsCurrent = true
        let router = NativeSettingsWorkspaceRouter(resolvePhoneProjectReference: { _ in
            contextIsCurrent = false
            return folder
        })
        let writes = storage.writeCount
        do {
            try await router.revokeFolderShares(for: folder, profileID: owner, projectServices: services,
                                                host: host, isCurrent: { contextIsCurrent })
            XCTFail("A stale folder action was accepted.")
        } catch let error as NativePhoneRunAdmissionError {
            XCTAssertEqual(error.reason, .projectUnavailable)
        }
        XCTAssertEqual(storage.writeCount, writes)
        XCTAssertEqual(host.projectSharingSnapshot()?.savedIDs, Set([shareID(grant)]))

        let changedGrant = try shareGrant(owner: owner, id: grant.id, eligible: false)
        let changingRecords = NativeSettingsWorkspaceRouter(resolvePhoneProjectReference: { _ in
            await access.setRecords([changedGrant])
            return folder
        })
        do {
            try await changingRecords.revokeFolderShares(for: folder, profileID: owner, projectServices: services,
                                                         host: host, isCurrent: { true })
            XCTFail("A changed grant was accepted.")
        } catch let error as NativePhoneRunAdmissionError {
            XCTAssertEqual(error.reason, .projectUnavailable)
        }
        XCTAssertEqual(storage.writeCount, writes)
        XCTAssertEqual(host.projectSharingSnapshot()?.savedIDs, Set([shareID(grant)]))
    }

    func testFailedShareRemovalPreservesSavedStateAndFailsClosed() async throws {
        let owner = LocalProfileID()
        let id = UUID().uuidString.lowercased()
        let binding = try makeBinding()
        let storage = ReconnectMemoryStorage()
        let host = NativeDeviceLinkHost(storage: storage, now: { self.now })
        defer { host.disconnectFixture() }
        try host.useFixture(relay: ReconnectMockRelay(binding: binding), sharingOwner: owner, projects: {
            [.init(id: id, name: "Shared", isAllowed: false)]
        }, start: { _, _ in throw NativePhoneRunAdmissionError(.deviceOff) })
        await host.refreshProjects()
        host.setProjectAllowed(id, allowed: true)
        let snapshot = try XCTUnwrap(host.projectSharingSnapshot())
        let before = try storage.load()
        storage.failWrites = true
        var endedAll = false
        host.endChatAccess = { if case .all = $0 { endedAll = true } }
        XCTAssertThrowsError(try host.revokeSavedProjectShares([id], matching: snapshot))
        XCTAssertEqual(try storage.load(), before)
        XCTAssertNil(host.projectSharingSnapshot())
        XCTAssertFalse(host.isEnabled)
        XCTAssertTrue(endedAll)
        XCTAssertEqual(host.statusMessage, "Secure storage could not be updated. Restart Fusion to reconnect.")
    }

    func testExplicitOffStopsTheLinkedRunAndEndsProjectAccess() async throws {
        let owner = LocalProfileID()
        let id = UUID().uuidString.lowercased()
        let binding = try makeBinding()
        let relay = ReconnectMockRelay(binding: binding)
        let storage = ReconnectMemoryStorage()
        let engine = ReconnectStubEngine()
        let host = NativeDeviceLinkHost(storage: storage, now: { self.now })
        defer { host.disconnectFixture() }
        try host.useFixture(relay: relay, sharingOwner: owner, projects: {
            [.init(id: id, name: "Shared", isAllowed: false)]
        }, start: { request, valid in try engine.prepare(request, valid: valid) })
        await host.refreshProjects()
        host.setProjectAllowed(id, allowed: true)
        relay.emit(.ready)
        let (linkID, material) = try await pairQR(host: host, relay: relay, binding: binding)
        let wire = try NativeDeviceLinkEnvelope.seal(
            .start(runId: "sharing-test", chatId: "chat", projectId: id, mode: .askForApproval, prompt: "Synthetic"),
            counter: 1, timestamp: now, material: material
        )
        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: linkID, frame: wire))
        try await waitUntil("linked run started") { engine.beginCount == 1 }
        XCTAssertEqual(host.visibleRuns.count, 1)
        var ended: [String] = []
        host.endChatAccess = { if case .project(let projectID) = $0 { ended.append(projectID) } }

        let saved = try XCTUnwrap(host.projectSharingSnapshot())
        try host.revokeSavedProjectShares([id], matching: saved)
        XCTAssertTrue(host.visibleRuns.isEmpty)
        XCTAssertEqual(ended, [id])
        try await waitUntil("phone receives the stopped terminal frame") {
            relay.sentFrames(for: linkID).contains { counter, frame in
                (try? NativeDeviceLinkEnvelope.open(frame, expectedCounter: counter, now: self.now,
                                                    material: material)) ==
                    .message(.finished(runId: "sharing-test", reason: .stopped))
            }
        }
    }

    func testSidebarSharingTracksSettingsAndKeepsSameNameFoldersSeparate() async throws {
        let access = RecoveryAccessStub(gates: RecoveryTestGates())
        let owner = access.profile
        let first = try shareGrant(owner: owner)
        let second = try shareGrant(owner: owner)
        let ineligible = try shareGrant(owner: owner, eligible: false)
        let firstFolder = try shareReference("first")
        let secondFolder = try shareReference("second")
        let ineligibleFolder = try shareReference("browse-only")
        let (host, services, storage) = try await sharingMenuFixture(access: access, grants: [first, second, ineligible])
        defer { host.disconnectFixture() }
        let references = [first.id: firstFolder, second.id: secondFolder, ineligible.id: ineligibleFolder]
        let router = NativeSettingsWorkspaceRouter(resolvePhoneProjectReference: { grant in
            try XCTUnwrap(references[grant.id])
        })

        let initial = try await router.projectSharingMenuLookup(profileID: owner, projectServices: services,
                                                               host: host, isCurrent: { true })
        XCTAssertEqual(initial.state(for: firstFolder.key).isChecked, false)
        XCTAssertEqual(initial.grantIDToShare(for: firstFolder.key), shareID(first))
        XCTAssertEqual(initial.grantIDToShare(for: secondFolder.key), shareID(second))
        XCTAssertEqual(initial.state(for: ineligibleFolder.key).explanation, .needsRememberedAccess)
        XCTAssertNil(initial.grantIDToShare(for: ineligibleFolder.key))
        try await router.enableSidebarProjectShare(for: firstFolder, grantID: shareID(first), profileID: owner,
                                                   projectServices: services, host: host, isCurrent: { true })
        XCTAssertEqual(host.availableProjects.filter(\.isAllowed).map(\.id), [shareID(first)])

        host.setProjectAllowed(shareID(second), allowed: true)
        let fromSettings = try await router.projectSharingMenuLookup(profileID: owner, projectServices: services,
                                                                    host: host, isCurrent: { true })
        XCTAssertEqual(fromSettings.state(for: firstFolder.key).action, .unshare)
        XCTAssertEqual(fromSettings.state(for: secondFolder.key).isChecked, true)
        let removed = try await router.revokeFolderShares(for: firstFolder, profileID: owner,
                                                           projectServices: services, host: host, isCurrent: { true })
        XCTAssertEqual(removed.removedIDs, [shareID(first)])
        XCTAssertEqual(host.availableProjects.filter(\.isAllowed).map(\.id), [shareID(second)])

        let replacement = try shareGrant(owner: owner)
        await access.setRecords([replacement, second])
        await host.refreshProjects()
        let newRoute = NativeSettingsWorkspaceRouter(resolvePhoneProjectReference: { grant in
            if grant.id == replacement.id { return firstFolder }
            return try XCTUnwrap(references[grant.id])
        })
        let writes = storage.writeCount
        do {
            try await newRoute.enableSidebarProjectShare(for: firstFolder, grantID: shareID(first), profileID: owner,
                                                         projectServices: services, host: host, isCurrent: { true })
            XCTFail("A different eligible grant replaced the presented grant.")
        } catch let error as NativePhoneRunAdmissionError {
            XCTAssertEqual(error.reason, .projectUnavailable)
        }
        XCTAssertEqual(storage.writeCount, writes)
        XCTAssertEqual(host.availableProjects.filter(\.isAllowed).map(\.id), [shareID(second)])
    }

    func testSidebarSharingKeepsAmbiguousAndUnresolvedSharesExplicit() async throws {
        let access = RecoveryAccessStub(gates: RecoveryTestGates())
        let owner = access.profile
        let first = try shareGrant(owner: owner)
        let second = try shareGrant(owner: owner)
        let orphan = try shareGrant(owner: owner)
        let folder = try shareReference("same-folder")
        let otherFolder = try shareReference("other-folder")
        let (host, services, storage) = try await sharingMenuFixture(access: access, grants: [first, second, orphan])
        defer { host.disconnectFixture() }
        var driveIsConnected = true
        let router = NativeSettingsWorkspaceRouter(resolvePhoneProjectReference: { grant in
            guard grant.id == orphan.id else { return folder }
            guard driveIsConnected else { throw ProjectError.rootContinuityUnproven }
            return otherFolder
        })

        let initial = try await router.projectSharingMenuLookup(profileID: owner, projectServices: services,
                                                               host: host, isCurrent: { true })
        XCTAssertEqual(initial.state(for: folder.key).explanation, .ambiguousAccess)
        XCTAssertNil(initial.grantIDToShare(for: folder.key))
        let writes = storage.writeCount
        do {
            try await router.enableSidebarProjectShare(for: folder, grantID: shareID(first), profileID: owner,
                                                       projectServices: services, host: host, isCurrent: { true })
            XCTFail("An ambiguous folder was enabled.")
        } catch let error as NativePhoneRunAdmissionError {
            XCTAssertEqual(error.reason, .projectUnavailable)
        }
        XCTAssertEqual(storage.writeCount, writes)
        host.setProjectAllowed(shareID(first), allowed: true)
        host.setProjectAllowed(shareID(orphan), allowed: true)
        driveIsConnected = false

        let unresolved = try await router.projectSharingMenuLookup(profileID: owner, projectServices: services,
                                                                  host: host, isCurrent: { true })
        let shared = unresolved.state(for: folder.key)
        XCTAssertEqual(shared.isChecked, true)
        XCTAssertEqual(shared.action, .unshare)
        XCTAssertEqual(shared.explanation, .unresolvedShares)
        let unknown = unresolved.state(for: otherFolder.key)
        XCTAssertNil(unknown.isChecked)
        XCTAssertEqual(unknown.explanation, .unresolvedShares)
        let result = try await router.revokeFolderShares(for: folder, profileID: owner, projectServices: services,
                                                          host: host, isCurrent: { true })
        XCTAssertTrue(result.hasUnresolvedSavedIDs)
        let after = try await router.projectSharingMenuLookup(profileID: owner, projectServices: services,
                                                             host: host, isCurrent: { true })
        XCTAssertNil(after.state(for: folder.key).isChecked)
        XCTAssertEqual(host.projectSharingSnapshot()?.savedIDs, Set([shareID(orphan)]))
    }

    func testAForgottenFolderDoesNotBlockSharingAndIsRemovedByTheNextChange() async throws {
        for sharesAnother in [true, false] {
            let gates = RecoveryTestGates()
            let access = RecoveryAccessStub(gates: gates)
            let owner = access.profile
            let first = try shareGrant(owner: owner), second = try shareGrant(owner: owner)
            let forgotten = try shareGrant(owner: owner)
            let folders = [first.id: try shareReference("first"), second.id: try shareReference("second"),
                           forgotten.id: try shareReference("forgotten")]
            let firstFolder = try XCTUnwrap(folders[first.id]), secondFolder = try XCTUnwrap(folders[second.id])
            await access.setRecords([first, second, forgotten])
            let services = NativeProjectServices(profileID: owner, access: access)
            let binding = try makeBinding(), relay = ReconnectMockRelay(binding: binding)
            let host = NativeDeviceLinkHost(storage: ReconnectMemoryStorage(), now: { self.now })
            defer { host.disconnectFixture() }
            var started = 0
            try host.useFixture(relay: relay, sharingOwner: owner, projects: {
                try await NativeSettingsWorkspaceRouter.phoneProjects(profileID: owner, projectServices: services)
            }, start: { _, _ in started += 1; throw NativePhoneRunAdmissionError(.deviceOff) })
            await host.refreshProjects()
            relay.emit(.ready)
            let (linkID, material) = try await pairQR(host: host, relay: relay, binding: binding)
            var phoneCounter: UInt64 = 1
            func phoneSends(_ body: NativeDeviceLinkBody) throws {
                let frame = try NativeDeviceLinkEnvelope.seal(body, counter: phoneCounter, timestamp: now, material: material)
                phoneCounter += 1
                relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: linkID, frame: frame))
            }
            func macSent() throws -> [NativeDeviceLinkBody] {
                try relay.sentFrames(for: linkID).compactMap {
                    guard case .message(let body) = try NativeDeviceLinkEnvelope.open(
                        $0.1, expectedCounter: $0.0, now: now, material: material) else { return nil }
                    return body
                }
            }
            func offered(_ request: String) async throws -> Set<String> {
                try phoneSends(.listProjects(requestId: request))
                var ids: Set<String>?
                try await waitUntil("the phone gets the projects") {
                    for case .projects(request, let projects, _) in try macSent() { ids = Set(projects.map(\.id)) }
                    return ids != nil
                }
                return try XCTUnwrap(ids)
            }
            let router = NativeSettingsWorkspaceRouter(resolvePhoneProjectReference: { try XCTUnwrap(folders[$0.id]) })
            func lookup() async throws -> NativeSettingsWorkspaceRouter.ProjectSharingMenuLookup {
                try await router.projectSharingMenuLookup(profileID: owner, projectServices: services,
                                                          host: host, isCurrent: { true })
            }

            host.setProjectAllowed(shareID(first), allowed: true)
            host.setProjectAllowed(shareID(forgotten), allowed: true)
            let before = try await offered("before")
            XCTAssertEqual(before, [shareID(first), shareID(forgotten)])

            await access.setRecords([first, second])
            await host.refreshProjects()
            // A folder list that cannot be read says nothing about what was forgotten.
            await gates.failNext("recents", .metadataCorrupt)
            do {
                _ = try await lookup()
                XCTFail("An unreadable list was used")
            } catch {}
            XCTAssertEqual(host.projectSharingSnapshot()?.savedIDs, [shareID(first), shareID(forgotten)])

            let menu = try await lookup()
            XCTAssertEqual(menu.state(for: firstFolder.key), .init(isChecked: true, action: .unshare, explanation: nil))
            XCTAssertEqual(menu.state(for: secondFolder.key), .init(isChecked: false, action: .share, explanation: nil))
            XCTAssertEqual(host.projectSharingSnapshot()?.savedIDs, [shareID(first), shareID(forgotten)],
                           "Looking changes nothing")
            if sharesAnother {
                try await router.enableSidebarProjectShare(for: secondFolder, grantID: shareID(second), profileID: owner,
                                                           projectServices: services, host: host, isCurrent: { true })
            } else {
                let result = try await router.revokeFolderShares(for: firstFolder, profileID: owner,
                                                                 projectServices: services, host: host, isCurrent: { true })
                XCTAssertEqual(result.removedIDs, [shareID(first)])
                XCTAssertFalse(result.hasUnresolvedSavedIDs)
            }
            let expected: Set<String> = sharesAnother ? [shareID(first), shareID(second)] : []
            XCTAssertEqual(host.projectSharingSnapshot()?.savedIDs, expected)

            // Even if the old entry came back, linked devices would neither see nor use it.
            await access.setRecords([first, second, forgotten])
            await host.refreshProjects()
            let after = try await offered("after")
            XCTAssertEqual(after, expected)
            try phoneSends(.start(runId: "old", chatId: "chat-old", projectId: shareID(forgotten),
                                  mode: .askForApproval, prompt: "Go"))
            try await waitUntil("the phone is refused") {
                try macSent().contains { if case .error("old", _) = $0 { true } else { false } }
            }
            XCTAssertEqual(started, 0)
        }
    }

    func testAForgottenFolderDoesNotUseUpTheLimit() async throws {
        let access = RecoveryAccessStub(gates: RecoveryTestGates())
        let owner = access.profile
        let grants = try (0..<49).map { _ in try shareGrant(owner: owner) }
        let references = try Dictionary(uniqueKeysWithValues: grants.enumerated().map {
            ($0.element.id, try shareReference("forgotten-limit-\($0.offset)"))
        })
        let last = try XCTUnwrap(grants.last), folder = try XCTUnwrap(references[last.id])
        let (host, services, _) = try await sharingMenuFixture(access: access, grants: grants)
        defer { host.disconnectFixture() }
        for grant in grants.dropLast() { host.setProjectAllowed(shareID(grant), allowed: true) }
        await access.setRecords(Array(grants.dropFirst()))
        await host.refreshProjects()
        let router = NativeSettingsWorkspaceRouter(resolvePhoneProjectReference: { try XCTUnwrap(references[$0.id]) })
        try await router.enableSidebarProjectShare(for: folder, grantID: shareID(last), profileID: owner,
                                                   projectServices: services, host: host, isCurrent: { true })
        XCTAssertEqual(host.projectSharingSnapshot()?.savedIDs, Set(grants.dropFirst().map(shareID)))
    }

    func testSidebarSharingHonorsTheSettingsLimitAndReportsAFailedWrite() async throws {
        let access = RecoveryAccessStub(gates: RecoveryTestGates())
        let owner = access.profile
        let grants = try (0..<49).map { _ in try shareGrant(owner: owner) }
        let references = try Dictionary(uniqueKeysWithValues: grants.enumerated().map {
            ($0.element.id, try shareReference("limit-\($0.offset)"))
        })
        let last = try XCTUnwrap(grants.last)
        let folder = try XCTUnwrap(references[last.id])
        let (host, services, storage) = try await sharingMenuFixture(access: access, grants: grants)
        defer { host.disconnectFixture() }
        let router = NativeSettingsWorkspaceRouter(resolvePhoneProjectReference: { grant in
            try XCTUnwrap(references[grant.id])
        })
        for grant in grants.dropLast() { host.setProjectAllowed(shareID(grant), allowed: true) }

        let full = try await router.projectSharingMenuLookup(profileID: owner, projectServices: services,
                                                            host: host, isCurrent: { true })
        XCTAssertEqual(full.state(for: folder.key).explanation, .shareLimit)
        XCTAssertNil(full.grantIDToShare(for: folder.key))
        host.setProjectAllowed(shareID(grants[0]), allowed: false)
        let room = try await router.projectSharingMenuLookup(profileID: owner, projectServices: services,
                                                            host: host, isCurrent: { true })
        XCTAssertEqual(room.grantIDToShare(for: folder.key), shareID(last))
        let prior = try storage.load()
        storage.failWrites = true
        do {
            try await router.enableSidebarProjectShare(for: folder, grantID: shareID(last), profileID: owner,
                                                       projectServices: services, host: host, isCurrent: { true })
            XCTFail("A failed write was reported as success.")
        } catch let error as NativePhoneRunAdmissionError {
            XCTAssertEqual(error.reason, .projectUnavailable)
        }
        XCTAssertEqual(try storage.load(), prior)
        XCTAssertNil(host.projectSharingSnapshot())
        XCTAssertFalse(host.isEnabled)
    }

    /// Presses the item of the real AppKit menu that the sidebar's view produces. No click is simulated.
    func testTheMenuItemSharesAndUnsharesOnlyItsOwnFolderAndShowsTheCheckMark() async throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("NSHostingMenu needs macOS 14.4") }
        let access = RecoveryAccessStub(gates: RecoveryTestGates())
        let owner = access.profile
        let first = try shareGrant(owner: owner), second = try shareGrant(owner: owner)
        let firstFolder = try shareReference("menu-first"), secondFolder = try shareReference("menu-second")
        let (host, services, _) = try await sharingMenuFixture(access: access, grants: [first, second])
        defer { host.disconnectFixture() }
        let router = NativeSettingsWorkspaceRouter(resolvePhoneProjectReference: { grant in
            grant.id == first.id ? firstFolder : secondFolder
        })
        host.setProjectAllowed(shareID(first), allowed: true)

        @MainActor func check(_ folder: NativeChatProjectReference, _ grant: ProjectGrantRecord, checked: Bool,
                              press: Bool = false) async throws {
            let lookup = try await router.projectSharingMenuLookup(profileID: owner, projectServices: services,
                                                                   host: host, isCurrent: { true })
            var change: Task<Void, any Error>?
            let menu = NSHostingMenu(rootView: SidebarProjectSharingMenu(
                state: lookup.state(for: folder.key), busy: false, setSharing: { wanted in
                    change = Task { @MainActor in
                        if wanted {
                            let grantID = try XCTUnwrap(lookup.grantIDToShare(for: folder.key))
                            try await router.enableSidebarProjectShare(for: folder, grantID: grantID, profileID: owner,
                                projectServices: services, host: host, isCurrent: { true })
                        } else {
                            try await router.revokeFolderShares(for: folder, profileID: owner,
                                projectServices: services, host: host, isCurrent: { true })
                        }
                    }
                }, openSettings: {}))
            menu.update()
            XCTAssertEqual(menu.items.map(\.title), ["Share with linked devices"])
            let item = try XCTUnwrap(menu.items.first)
            XCTAssertEqual(item.state, checked ? .on : .off)
            XCTAssertTrue(item.isEnabled)
            guard press else { return }
            menu.performActionForItem(at: 0)
            try await waitUntil("the menu item acts") { change != nil }
            try await change?.value
            XCTAssertEqual(host.projectSharingSnapshot()?.savedIDs.contains(shareID(grant)), !checked)
        }

        try await check(firstFolder, first, checked: true)
        try await check(secondFolder, second, checked: false, press: true)
        XCTAssertEqual(host.projectSharingSnapshot()?.savedIDs, [shareID(first), shareID(second)])
        try await check(secondFolder, second, checked: true)
        try await check(firstFolder, first, checked: true, press: true)
        XCTAssertEqual(host.projectSharingSnapshot()?.savedIDs, [shareID(second)])
        try await check(firstFolder, first, checked: false)
        try await check(secondFolder, second, checked: true)
    }

    /// Shows the menu for a moment and saves a picture of it. Runs only when a folder for it is given.
    func testCapturesTheProjectSharingMenu() async throws {
        guard let path = ProcessInfo.processInfo.environment["FUSION_SHARING_MENU_PICTURE"] else {
            throw XCTSkip("Set FUSION_SHARING_MENU_PICTURE")
        }
        guard #available(macOS 14.4, *) else { throw XCTSkip("NSHostingMenu needs macOS 14.4") }
        NSApplication.shared.setActivationPolicy(.accessory)
        for (name, state) in [
            ("shared", NativeSettingsWorkspaceRouter.ProjectSharingMenuState(isChecked: true, action: .unshare, explanation: nil)),
            ("not-shared", .init(isChecked: false, action: .share, explanation: nil)),
            ("needs-settings", .init(isChecked: false, action: nil, explanation: .needsRememberedAccess)),
        ] {
            let menu = NSHostingMenu(rootView: SidebarProjectSharingMenu(state: state, busy: false, setSharing: { _ in },
                                                                        openSettings: {}))
            menu.update()
            var picture: Data?
            let timer = Timer(timeInterval: 0.6, repeats: false) { _ in
                MainActor.assumeIsolated {
                    for window in NSApp.windows where window.isVisible && String(describing: type(of: window)).contains("Menu") {
                        guard let view = window.contentView,
                              let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                        view.cacheDisplay(in: view.bounds, to: image)
                        picture = image.representation(using: .png, properties: [:])
                    }
                    menu.cancelTrackingWithoutAnimation()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            menu.popUp(positioning: nil, at: NSPoint(x: 300, y: 600), in: nil)
            try XCTUnwrap(picture, "No picture of \(name)")
                .write(to: URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("menu-\(name).png"))
        }
    }

    func testReplyTextThatIsStillWaitingIsDroppedWhenItsProjectIsUnshared() async throws {
        for alreadyEnded in [false, true] {
            let f = try await makeReplies(chats: ["a"])
            defer { f.host.disconnectFixture() }
            f.clock.presenceStaysUnreported = true
            f.relay.emit(.presence(linkID: f.linkID, connected: false))
            try await waitUntil("the phone is away") { f.host.peerPresence(for: f.linkID) == .offline }
            f.runs.reply("a", "secret")
            if alreadyEnded {
                f.runs.finish("a")
                try await waitUntil("the run ends") { f.host.visibleRuns.isEmpty }
            } else { try await Task.sleep(for: .milliseconds(40)) }
            f.host.setProjectAllowed("project-1", allowed: false)
            f.relay.emit(.presence(linkID: f.linkID, connected: true))
            try await waitUntil("the phone learns the end") { f.ends()["a"] != nil }
            XCTAssertEqual(f.ends(), ["a": .stopped], "An incomplete reply is never called complete")
            XCTAssertEqual(f.text("a"), "")
        }
    }

    /// 507 could save up to 64 sealed messages. They name no project, and leave after the update.
    func testAQueueSavedByAnOlderVersionLosesItsTextWhenAProjectIsUnshared() async throws {
        let storage = ReconnectMemoryStorage()
        let (f, received) = try await prepareSavedQueueFixture(storage: storage)
        let bodies: [NativeDeviceLinkBody] = (0..<62).map { .reply(runId: "old", text: "secret \($0)") } + [
            .approval(runId: "old", approvalId: UUID().uuidString.lowercased(), summary: "secret command", deadline: now + 60_000),
            .finished(runId: "old", reason: .complete),
        ]
        XCTAssertEqual(try saveQueue(bodies, in: storage, linkID: f.linkID), received + 1)

        let relay = ReconnectMockRelay(binding: try makeBinding()), runs = ReplyRuns(), clock = ReplyClock(now: now)
        relay.listedLinks = [f.linkID]
        let host = NativeDeviceLinkHost(storage: storage, now: { clock.now }, sleep: { try await clock.sleep($0) },
                                        unitRandom: { 0.5 })
        defer { host.disconnectFixture() }
        try startReplies(host, relay: relay, runs: runs)
        await host.refreshProjects()
        host.setProjectAllowed("project-1", allowed: false)
        relay.emit(.ready)
        func read() throws -> [NativeDeviceLinkBody] {
            try relay.sentFrames(for: f.linkID).map {
                guard case .message(let body) = try NativeDeviceLinkEnvelope.open(
                    $0.1, expectedCounter: received + $0.0, now: now, material: f.material) else {
                    throw NativeDeviceLinkWireError.invalidEnvelope
                }
                return body
            }
        }
        try await waitUntil("the queue leaves") { relay.sentFrames(for: f.linkID).count >= bodies.count }
        let phone = try read()
        XCTAssertEqual(phone.first, bodies.first, "The first may have been sent before. It cannot be changed")
        for body in phone.dropFirst() { XCTAssertFalse("\(body)".contains("secret"), "\(body)") }
        XCTAssertEqual(phone.last, .finished(runId: "old", reason: .stopped))

        // The numbers are intact, so the link still works.
        host.setProjectAllowed("project-1", allowed: true)
        let wire = try NativeDeviceLinkEnvelope.seal(
            .start(runId: "b", chatId: "chat-b", projectId: "project-1", mode: .askForApproval, prompt: "Go"),
            counter: 2, timestamp: now, material: f.material)
        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: f.linkID, frame: wire))
        try await waitUntil("a new chat starts") { try read().last == .started(runId: "b") }
    }

    private func prepareSavedQueueFixture(storage: ReconnectMemoryStorage) async throws -> (Replies, UInt64) {
        let fixture = try await makeReplies(chats: ["a"], storage: storage)
        let terminal = NativeDeviceLinkBody.finished(runId: "a", reason: .complete)
        fixture.runs.finish("a")
        try await waitUntil("the priming run completes and drains while connected") {
            guard fixture.host.visibleRuns.isEmpty, try fixture.opened().last == terminal else { return false }
            return try persistedReplyOutbox(storage, linkID: fixture.linkID).isEmpty
        }
        let messages = try fixture.opened()
        XCTAssertEqual(messages, [.started(runId: "a"), terminal])
        let received = UInt64(messages.count)
        fixture.host.disconnectFixture()
        XCTAssertTrue(try persistedReplyOutbox(storage, linkID: fixture.linkID).isEmpty,
                      "Disconnecting an idle fixture must leave the saved queue empty")
        return (fixture, received)
    }

    /// Saves waiting messages the way every version does. Returns the number of the first.
    private func saveQueue(_ bodies: [NativeDeviceLinkBody], in storage: ReconnectMemoryStorage, linkID: String,
                           damaged: Bool = false) throws -> UInt64 {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(try storage.load())) as? [String: Any])
        var links = try XCTUnwrap(root["links"] as? [String: Any])
        var link = try XCTUnwrap(links[linkID] as? [String: Any])
        let material = try JSONDecoder().decode(NativeDeviceLinkMaterial.self,
            from: JSONSerialization.data(withJSONObject: XCTUnwrap(link["material"])))
        XCTAssertEqual((link["outbox"] as? [String])?.count, 0)
        let first = try XCTUnwrap(link["sendCounter"] as? NSNumber).uint64Value
        var frames = try bodies.enumerated().map {
            try NativeDeviceLinkEnvelope.seal($1, counter: first + UInt64($0), timestamp: now, material: material)
        }
        if damaged { frames.swapAt(frames.count - 1, frames.count - 2) }
        link["outbox"] = frames
        link["sendCounter"] = first + UInt64(bodies.count)
        links[linkID] = link
        root["links"] = links
        try storage.save(JSONSerialization.data(withJSONObject: root))
        return first
    }

    private func restart(_ f: Replies, storage: ReconnectMemoryStorage) async throws -> (NativeDeviceLinkHost, ReconnectMockRelay) {
        f.host.disconnectFixture()
        let relay = ReconnectMockRelay(binding: try makeBinding())
        relay.listedLinks = [f.linkID]
        let host = NativeDeviceLinkHost(storage: storage, now: { f.clock.now }, sleep: { try await f.clock.sleep($0) },
                                        unitRandom: { 0.5 })
        try startReplies(host, relay: relay, runs: ReplyRuns())
        await host.refreshProjects()
        return (host, relay)
    }

    /// The number also makes the key stream, so two texts under one number would show what both say.
    func testANumberNeverLeavesTheMacInTwoForms() async throws {
        for step in ["answer lost", "while sending", "twice", "restart", "restart after a lost answer"] {
            let storage = ReconnectMemoryStorage()
            let f = try await makeReplies(chats: ["a"], storage: storage)
            var host = f.host, relays = [f.relay]
            defer { relays.forEach { $0.holdSends = false }; host.disconnectFixture() }
            f.relay.holdSends = true
            for index in 1...5 { f.runs.events["a"]?.yield(.approval(UUID(), "Step \(index)")) }
            try await waitUntil("five messages wait") { try self.persistedReplyOutbox(storage, linkID: f.linkID).count == 5 }
            try await waitUntil("the first is leaving") { f.relay.waitingSends == 1 }
            let first = f.relay.attempts.count
            if step == "answer lost" || step == "twice" || step == "restart after a lost answer" {
                f.relay.loseNextAnswers(step == "answer lost" ? 2 : 1)
                try await waitUntil("it is sent again") { f.relay.attempts.count == first + 1 && f.relay.waitingSends == 1 }
            }
            if step.hasPrefix("restart") {
                let next = try await restart(f, storage: storage)
                host = next.0
                relays.append(next.1)
            }
            host.setProjectAllowed("project-1", allowed: false)
            if step == "twice" {
                host.setProjectAllowed("project-1", allowed: true)
                host.setProjectAllowed("project-1", allowed: false)
            }
            if step == "answer lost" {
                f.relay.holdSends = false
                try await waitUntil("it is sent again after unsharing") {
                    f.relay.attempts.count == first + 2 && f.relay.waitingSends == 1
                }
            }
            if step.hasPrefix("restart") { relays[1].emit(.ready) } else { f.relay.holdSends = false }
            try await waitUntil("all messages leave") { try self.persistedReplyOutbox(storage, linkID: f.linkID).isEmpty }

            var forms: [UInt64: Set<String>] = [:], texts: [NativeDeviceLinkBody] = []
            for frame in relays.flatMap(\.attempts) {
                let number = try XCTUnwrap((1...200).first {
                    (try? NativeDeviceLinkEnvelope.open(frame, expectedCounter: $0, now: f.clock.now, material: f.material)) != nil
                }, step)
                if forms[number] == nil {
                    XCTAssertEqual(number, UInt64(forms.count + 1), "\(step): order")
                    if case .message(let body) = try NativeDeviceLinkEnvelope.open(
                        frame, expectedCounter: number, now: f.clock.now, material: f.material) { texts.append(body) }
                }
                forms[number, default: []].insert(frame)
            }
            XCTAssertEqual(forms.values.filter { $0.count != 1 }.count, 0, step)
            XCTAssertEqual(texts.count, forms.count, step)
            let steps = texts.compactMap { if case .approval(_, _, let summary, _) = $0 { summary } else { nil } }
            XCTAssertEqual(steps, ["Step 1"] + Array(repeating: "No longer shared", count: 4), step)
        }
    }

    func testAWaitingMessageThatCannotBeReadStopsTheLinkInsteadOfLeaving() async throws {
        let storage = ReconnectMemoryStorage()
        let (f, received) = try await prepareSavedQueueFixture(storage: storage)
        let bodies: [NativeDeviceLinkBody] = (1...4).map { .reply(runId: "old", text: "secret \($0)") }
        XCTAssertEqual(try saveQueue(bodies, in: storage, linkID: f.linkID, damaged: true), received + 1)
        var (host, relay) = try await restart(f, storage: storage)
        defer { host.disconnectFixture() }
        host.setProjectAllowed("project-1", allowed: false)
        for _ in 1...2 {
            relay.emit(.ready)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(relay.attempts.count, 0, "Nothing leaves, also after a restart")
            XCTAssertEqual(host.phones.map(\.id), [f.linkID], "The link is not removed")
            let state = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(try storage.load())) as? [String: Any])
            let link = try XCTUnwrap((state["links"] as? [String: Any])?[f.linkID] as? [String: Any])
            XCTAssertEqual(link["quarantined"] as? Bool, true)
            XCTAssertEqual(link["quarantineReason"] as? String, "outboundFailure")
            XCTAssertEqual(state["projects"] as? [String], [])
            host.disconnectFixture()
            (host, relay) = try await restart(f, storage: storage)
        }
    }

    func testUnsharingLeavesTheWaitingMessagesOfOtherProjectsAlone() async throws {
        let storage = ReconnectMemoryStorage()
        let f = try await makeReplies(chats: ["a"], storage: storage)
        defer { f.relay.holdSends = false; f.host.disconnectFixture() }
        f.relay.holdSends = true
        for index in 1...5 { f.runs.events["a"]?.yield(.approval(UUID(), "Step \(index)")) }
        try await waitUntil("five messages wait") { try self.persistedReplyOutbox(storage, linkID: f.linkID).count == 5 }
        let waiting = try persistedReplyOutbox(storage, linkID: f.linkID)
        f.host.setProjectAllowed("project-2", allowed: true)
        f.host.setProjectAllowed("project-2", allowed: false)
        XCTAssertEqual(try persistedReplyOutbox(storage, linkID: f.linkID), waiting)
        f.host.setProjectAllowed("project-1", allowed: false)
        f.relay.holdSends = false
        try await waitUntil("the run is stopped") { f.ends() == ["a": .stopped] }
        let steps = try f.opened().compactMap { if case .approval(_, _, let summary, _) = $0 { summary } else { nil } }
        XCTAssertEqual(steps, ["Step 1"] + Array(repeating: "No longer shared", count: 4))
    }

    func testSettingsAlsoRemovesSharesOfForgottenFolders() async throws {
        for allowed in [true, false] {
            let access = RecoveryAccessStub(gates: RecoveryTestGates())
            let owner = access.profile
            let first = try shareGrant(owner: owner), second = try shareGrant(owner: owner)
            let forgotten = try shareGrant(owner: owner)
            let (host, _, _) = try await sharingMenuFixture(access: access, grants: [first, second, forgotten])
            defer { host.disconnectFixture() }
            host.setProjectAllowed(shareID(first), allowed: true)
            host.setProjectAllowed(shareID(forgotten), allowed: true)
            await access.setRecords([first, second])
            await access.gates.failNext("recents", .metadataCorrupt)
            await host.refreshProjects()
            host.setProjectAllowed(shareID(second), allowed: true)
            XCTAssertEqual(host.projectSharingSnapshot()?.savedIDs, [shareID(first), shareID(forgotten)],
                           "A failed read changes nothing")
            await host.refreshProjects()
            if allowed { host.setProjectAllowed(shareID(second), allowed: true) }
            else { host.setProjectAllowed(shareID(first), allowed: false) }
            XCTAssertEqual(host.projectSharingSnapshot()?.savedIDs, allowed ? [shareID(first), shareID(second)] : [])
        }
    }

    // MARK: - Helpers

    private func sharingMenuFixture(access: RecoveryAccessStub, grants: [ProjectGrantRecord]) async throws
        -> (NativeDeviceLinkHost, NativeProjectServices, ReconnectMemoryStorage) {
        let owner = access.profile
        await access.setRecords(grants)
        let services = NativeProjectServices(profileID: owner, access: access)
        let storage = ReconnectMemoryStorage()
        let host = NativeDeviceLinkHost(storage: storage, now: { self.now })
        try host.useFixture(relay: ReconnectMockRelay(binding: makeBinding()), sharingOwner: owner, projects: {
            try await NativeSettingsWorkspaceRouter.phoneProjects(profileID: owner, projectServices: services)
        }, start: { _, _ in throw NativePhoneRunAdmissionError(.deviceOff) })
        await host.refreshProjects()
        return (host, services, storage)
    }

    private func shareGrant(owner: LocalProfileID, id: ProjectGrantID = ProjectGrantID(),
                            eligible: Bool = true) throws -> ProjectGrantRecord {
        try .init(id: id, ownerID: owner, revision: eligible ? 1 : 2, mode: .readWrite,
                  bookmark: Data([1]), displayName: "Same name", allowsAgentReading: eligible,
                  createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1))
    }

    private func shareReference(_ folder: String) throws -> NativeChatProjectReference {
        try XCTUnwrap(.forFolder(URL(fileURLWithPath: "/synthetic/" + folder, isDirectory: true),
                                 displayName: "Same name"))
    }

    private func shareID(_ grant: ProjectGrantRecord) -> String {
        grant.id.rawValue.uuidString.lowercased()
    }

    private func makeBinding() throws -> NativeDeviceLinkBinding {
        let account = try NativeAccount(ownerId: "fixture-owner", displayName: "Fixture", email: "fixture@example.test")
        let session = try NativeSession(
            issuer: NativeIssuer("https://fusion.example"),
            sessionId: XCTUnwrap(UUID(uuidString: "12345678-9ABC-4DEF-8123-123456789ABC")),
            account: account,
            expiresAt: Date(timeIntervalSince1970: 1_900_000_000),
            capabilities: NativeCapability.allCases,
            consentScopes: [.deviceLink]
        )
        return .init(issuer: session.issuer, sessionID: session.sessionId,
                     accountBinding: NativeDeviceLinkRelay.accountBinding(for: session))
    }

    private func pairQR(host: NativeDeviceLinkHost, relay: ReconnectMockRelay,
                        binding: NativeDeviceLinkBinding,
                        offerByte: UInt8 = 0x37) async throws -> (String, NativeDeviceLinkMaterial) {
        let offerID = NativeDeviceLinkCrypto.base64url(Data(repeating: offerByte, count: 24))
        let confirmations = relay.confirmCalls
        relay.nextOffer = .init(
            linkID: offerID,
            accountBinding: binding.accountBinding,
            expiresAt: Date(timeIntervalSince1970: Double(now + 180_000) / 1_000)
        )
        host.beginPairing()
        try await waitUntil("QR offer ready") { host.pairing?.id == offerID }
        let qrPayload = try XCTUnwrap(host.pairing?.qrPayload)
        let qr = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(qrPayload.utf8)) as? [String: Any])

        let phoneKey = Curve25519.KeyAgreement.PrivateKey()
        let deviceKey = try NativeDeviceLinkCrypto.decodeBase64url(try XCTUnwrap(qr["devicePublicKey"] as? String), expectedLength: 32)
        let secret = try NativeDeviceLinkCrypto.decodeBase64url(try XCTUnwrap(qr["secret"] as? String), expectedLength: 16)
        let transcript = NativeDeviceLinkCrypto.transcript(
            mode: "qr", origin: binding.issuer.description, accountBinding: binding.accountBinding,
            offerId: offerID, deviceKey: deviceKey, phoneKey: phoneKey.publicKey.rawRepresentation
        )
        let root = try NativeDeviceLinkCrypto.root(identity: phoneKey, phoneKey: deviceKey, transcript: transcript, qrSecret: secret)
        let proof = NativeDeviceLinkCrypto.proof(root: root, transcript: transcript, role: "qr-phone-confirmation")
        let proofJSON: [String: Any] = [
            "type": "qr-phone-proof", "offerId": offerID,
            "phonePublicKey": NativeDeviceLinkCrypto.base64url(phoneKey.publicKey.rawRepresentation),
            "mac": NativeDeviceLinkCrypto.base64url(proof),
        ]
        let proofFrame = NativeDeviceLinkCrypto.base64url(try JSONSerialization.data(withJSONObject: proofJSON))
        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: offerID, frame: proofFrame))
        try await waitUntil("Mac confirmed pairing") { relay.confirmCalls > confirmations }
        relay.listedLinks.append(offerID)
        let delivery = UUID().uuidString.lowercased()
        relay.emit(.linked(id: delivery, linkID: offerID))
        try await waitUntil("Phone online and link delivery acknowledged") {
            host.phones.contains { $0.id == offerID && $0.connectionStatus == .online } &&
                relay.didAcknowledge(delivery)
        }

        func key(_ role: String) -> Data {
            NativeDeviceLinkCrypto.key(root: root, transcript: transcript, role: role).withUnsafeBytes { Data($0) }
        }
        let material = NativeDeviceLinkMaterial(
            origin: binding.issuer.description,
            accountBinding: binding.accountBinding,
            linkId: offerID,
            localPublicKey: NativeDeviceLinkCrypto.base64url(phoneKey.publicKey.rawRepresentation),
            peerPublicKey: try XCTUnwrap(qr["devicePublicKey"] as? String),
            sendKey: key("phone-to-device"),
            receiveKey: key("device-to-phone")
        )
        relay.clearPairingFrames()
        return (offerID, material)
    }

    // MARK: - Reply pacing

    func testASlowRelayGetsOnePieceAtATimeAndAnApprovalGoesAhead() async throws {
        let f = try await makeReplies(chats: ["a", "b"])
        defer { f.relay.holdSends = false; f.host.disconnectFixture() }
        f.relay.holdSends = true
        f.runs.reply("a", "0 ")
        try await waitUntil("the first piece is leaving") { f.relay.waitingSends == 1 }
        let words = (1...40).map { "\($0) " }
        for word in words {
            f.runs.reply("a", word)
            try await Task.sleep(for: .milliseconds(1))
        }
        f.runs.events["b"]?.yield(.approval(UUID(), "Review"))
        // Several reply waits pass, and still nothing else is sealed behind the slow piece.
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(f.relay.waitingSends, 1)
        f.relay.holdSends = false
        try await waitUntil("everything left") { (try? f.opened().count) == 5 }

        let sent = try f.opened()
        XCTAssertEqual(sent[2], .reply(runId: "a", text: "0 "))
        guard case .approval("b", _, "Review", _) = sent[3] else { return XCTFail("The approval waited for chat a") }
        XCTAssertEqual(sent[4], .reply(runId: "a", text: words.joined()), "All waiting text is one larger piece")
    }

    func testARefusingRelayIsAskedMoreRarelyLosesNothingAndRecovers() async throws {
        let storage = ReconnectMemoryStorage()
        var sleeps: [Duration] = []
        let f = try await makeReplies(chats: ["a"], storage: storage, observeSleep: { sleeps.append($0) })
        defer { f.host.disconnectFixture() }

        // The QR preparation, displayed offer, and phone confirmation each request a deadline.
        let pairingSleeps: [Duration] = [.seconds(15), .seconds(180), .seconds(190)]
        try await waitUntil("all pairing deadlines are recorded") { sleeps.count >= pairingSleeps.count }
        XCTAssertEqual(sleeps.sorted(), pairingSleeps)
        var sleepCheckpoint = sleeps.count

        var phone = ReplyReceiver()
        try phone.readNewFrames(from: f)
        XCTAssertEqual(phone.messages, [.started(runId: "a")])
        XCTAssertEqual(phone.frameCount, 1)
        try await waitUntil("the host records the start delivery") {
            try persistedReplyOutbox(storage, linkID: f.linkID).isEmpty
        }
        print("RECONNECT refusal pairing: received \(phone.frameCount)")

        @MainActor func receive(_ expected: NativeDeviceLinkBody, waits: [Duration], phase: String) async throws {
            let framesBefore = phone.frameCount
            let messagesBefore = phone.messages.count
            try await waitUntil(phase) {
                try phone.readNewFrames(from: f)
                guard phone.frameCount > framesBefore else { return false }
                // The host updates its cooldown after persisting the successful send.
                return try persistedReplyOutbox(storage, linkID: f.linkID).isEmpty
            }
            XCTAssertEqual(phone.frameCount - framesBefore, 1, phase)
            XCTAssertEqual(Array(phone.messages.dropFirst(messagesBefore)), [expected], phase)
            XCTAssertTrue(phone.expiredCounters.isEmpty, phase)
            let measured = Array(sleeps.dropFirst(sleepCheckpoint))
            XCTAssertEqual(measured, waits, phase)
            sleepCheckpoint = sleeps.count
            print("RECONNECT refusal \(phase): received \(phone.frameCount - framesBefore), "
                  + "total \(phone.frameCount), sleeps \(measured)")
        }

        let limit = NativeDeviceLinkRelayError.http(status: 429, code: .backendUnavailable)
        f.relay.refuseNextSends(Array(repeating: limit, count: 4))
        f.runs.reply("a", "first ")
        let firstPieceWaits: [Duration] = [
            .milliseconds(1_600), .milliseconds(3_200), .milliseconds(6_400), .seconds(10), .seconds(10),
        ]
        try await receive(.reply(runId: "a", text: "first "), waits: firstPieceWaits, phase: "first piece and four retries")
        // Later pieces stay slow, and get faster step by step after a minute without a refusal.
        for (index, wait) in [Duration.seconds(10), .seconds(10), .milliseconds(6_400), .milliseconds(3_200)].enumerated() {
            f.runs.reply("a", "\(index) ")
            try await receive(.reply(runId: "a", text: "\(index) "), waits: [wait], phase: "piece \(index)")
            f.clock.now += 60_000
        }
        f.runs.reply("a", "end")
        try await receive(.reply(runId: "a", text: "end"), waits: [.milliseconds(1_600)], phase: "normal interval restored")
        f.runs.finish("a")
        try await receive(.finished(runId: "a", reason: .complete), waits: [], phase: "run ends")
        try phone.readNewFrames(from: f)
        let text = phone.messages.reduce(into: "") {
            if case .reply("a", let piece) = $1 { $0 += piece }
        }
        XCTAssertEqual(text, "first 0 1 2 3 end")
        XCTAssertTrue(phone.expiredCounters.isEmpty)
        XCTAssertEqual(phone.frameCount, 8)
        XCTAssertEqual(phone.frameCount, f.relay.sentFrames(for: f.linkID).count)
    }

    func testALongEndSurvivesAVanishingRelayInOrderAndOnce() async throws {
        let f = try await makeReplies(chats: ["a", "b"])
        defer { f.host.disconnectFixture() }
        let first = String(repeating: "Grüße 👋🏽 ", count: 900), second = String(repeating: "zwei ", count: 2_000)
        f.relay.refuseNextSends([NativeDeviceLinkRelayError.transportUnavailable])
        f.relay.queuedStreamOutcomes = [.throwError(NativeDeviceLinkRelayError.transportUnavailable)]
        f.runs.reply("a", first); f.runs.finish("a")
        f.runs.reply("b", second); f.runs.finish("b")
        try await waitUntil("the first piece arrives") { f.text("a").count + f.text("b").count > 0 }
        f.relay.dropActiveStream(with: NativeDeviceLinkRelayError.streamInterrupted)
        try await waitUntil("the host connects again") { f.relay.queuedStreamOutcomes.isEmpty }
        f.relay.emit(.ready)
        try await waitUntil("both runs end") { (try? f.opened().filter {
            if case .finished = $0 { return true }; return false
        }.count) == 2 }

        XCTAssertEqual(f.text("a"), first)
        XCTAssertEqual(f.text("b"), second)
        var order: [String] = []
        for body in try f.opened().dropFirst(2) {
            switch body {
            case .reply(let id, let text):
                XCTAssertLessThanOrEqual(text.utf8.count, 4_096)
                XCTAssertFalse(order.contains("end " + id), "Text after the end of its run")
                order.append(id)
            case .finished(let id, let reason):
                XCTAssertEqual(reason, .complete)
                order.append("end " + id)
            default: XCTFail("Unexpected \(body)")
            }
        }
        let start = order.prefix(4)
        XCTAssertTrue(zip(start, start.dropFirst()).allSatisfy { $0 != $1 }, "Chats take turns: \(order)")
    }

    func testAStopIsNotDelayedByAnotherLongChat() async throws {
        let f = try await makeReplies(chats: ["a", "b"])
        defer { f.relay.holdSends = false; f.host.disconnectFixture() }
        f.relay.holdSends = true
        f.runs.reply("a", String(repeating: "long ", count: 8_000))
        try await waitUntil("a piece of the long chat is leaving") { f.relay.waitingSends == 1 }
        f.runs.reply("b", "short")
        f.sendPhone(.stop(runId: "b"))
        try await waitUntil("the short chat stopped on the Mac") { f.host.visibleRuns.count == 1 }
        f.relay.holdSends = false
        try await waitUntil("the phone sees the stop") {
            (try? f.opened().contains(.finished(runId: "b", reason: .stopped))) == true
        }
        let sent = try f.opened()
        let end = try XCTUnwrap(sent.firstIndex(of: .finished(runId: "b", reason: .stopped)))
        XCTAssertEqual(sent[end - 1], .reply(runId: "b", text: "short"))
        XCTAssertEqual(end, 4, "Only the piece that was already leaving goes first")
    }

    func testStopPreservesTheTextAndOriginalTerminalOfAFinishingRun() async throws {
        let storage = ReconnectMemoryStorage()
        let f = try await makeReplies(chats: ["a"], storage: storage)
        defer { f.host.disconnectFixture() }
        f.clock.presenceStaysUnreported = true
        f.relay.emit(.presence(linkID: f.linkID, connected: false))
        try await waitUntil("the phone is away") { f.host.peerPresence(for: f.linkID) == .offline }
        f.runs.reply("a", "tail")
        f.runs.finish("a")
        try await waitUntil("the local run has finished") { f.host.visibleRuns.isEmpty }
        XCTAssertEqual(try persistedReplyOutbox(storage, linkID: f.linkID), [])

        _ = try await sendStop("a", from: f, to: f.relay, counter: 2)
        XCTAssertEqual(try f.opened(), [.started(runId: "a")])
        XCTAssertEqual(try persistedReplyOutbox(storage, linkID: f.linkID), [])

        f.relay.emit(.presence(linkID: f.linkID, connected: true))
        let terminal = NativeDeviceLinkBody.finished(runId: "a", reason: .complete)
        try await waitUntil("the original terminal reaches the phone") { try f.opened().contains(terminal) }
        XCTAssertEqual(try f.opened(), [.started(runId: "a"), .reply(runId: "a", text: "tail"), terminal])
    }

    func testStopPreservesAnExistingTerminalInTheSavedOutbox() async throws {
        let terminals: [NativeDeviceLinkBody] = [
            .finished(runId: "a", reason: .complete), .error(runId: "a", code: .deviceOff),
        ]
        for terminal in terminals {
            let storage = ReconnectMemoryStorage()
            let (f, received) = try await prepareSavedQueueFixture(storage: storage)
            XCTAssertEqual(try saveQueue([terminal], in: storage, linkID: f.linkID), received + 1)
            let original = try persistedReplyOutbox(storage, linkID: f.linkID)
            if case .finished = terminal { f.clock.now += 121_000 }
            let (host, relay) = try await restart(f, storage: storage)
            defer { host.disconnectFixture() }
            relay.holdSends = true
            relay.emit(.ready)
            try await waitUntil("the existing terminal is in flight") { relay.waitingSends == 1 }

            _ = try await sendStop("a", from: f, to: relay, counter: 2)
            XCTAssertEqual(try persistedReplyOutbox(storage, linkID: f.linkID), original)
            relay.holdSends = false
            try await waitUntil("the saved queue drains") { try persistedReplyOutbox(storage, linkID: f.linkID).isEmpty }
            XCTAssertEqual(relay.sentFrames(for: f.linkID).map { $0.1 }, original)
            XCTAssertEqual(relay.attempts, original)
        }
    }

    func testStopOfAnAbsentAdmittedRunAfterRestartQueuesOneStoppedTerminal() async throws {
        let storage = ReconnectMemoryStorage()
        let (f, received) = try await prepareSavedQueueFixture(storage: storage)
        XCTAssertEqual(try saveQueue([.finished(runId: "other", reason: .complete)], in: storage, linkID: f.linkID),
                       received + 1)
        let previous = try persistedReplyOutbox(storage, linkID: f.linkID)
        let (host, relay) = try await restart(f, storage: storage)
        defer { host.disconnectFixture() }
        relay.holdSends = true
        relay.emit(.ready)
        try await waitUntil("the restarted host is online with the saved message in flight") {
            host.phones.first?.connectionStatus == .online && relay.waitingSends == 1
        }
        XCTAssertTrue(host.visibleRuns.isEmpty)
        XCTAssertEqual(relay.attempts, previous)

        let firstStop = try await sendStop("a", from: f, to: relay, counter: 2)
        let queued = try persistedReplyOutbox(storage, linkID: f.linkID)
        XCTAssertEqual(Array(queued.prefix(previous.count)), previous)
        let frame = try XCTUnwrap(queued.dropFirst(previous.count).first)
        XCTAssertEqual(queued.count, previous.count + 1)
        XCTAssertEqual(try NativeDeviceLinkEnvelope.open(frame, expectedCounter: received + 2,
                                                         now: f.clock.now, material: f.material),
                       .message(.finished(runId: "a", reason: .stopped)))
        let secondStop = try await sendStop("a", from: f, to: relay, counter: 3)
        XCTAssertEqual(try persistedReplyOutbox(storage, linkID: f.linkID), queued)

        relay.holdSends = false
        try await waitUntil("the single stopped terminal drains") { try persistedReplyOutbox(storage, linkID: f.linkID).isEmpty }
        for duplicate in [firstStop, secondStop] {
            let replay = emitPhoneFrame(duplicate, linkID: f.linkID, through: relay)
            try await waitUntil("the duplicate Stop frame is acknowledged") { relay.didAcknowledge(replay) }
        }
        XCTAssertEqual(relay.sentFrames(for: f.linkID).map { $0.1 }, queued)
        XCTAssertEqual(relay.attempts, queued)
        XCTAssertTrue(host.visibleRuns.isEmpty)
    }

    func testStopRequiresAValidFrameAndAdmissionOnTheSameLinkedPhone() async throws {
        let storage = ReconnectMemoryStorage()
        let f = try await makeReplies(chats: ["a"], storage: storage)
        defer { f.host.disconnectFixture() }
        f.runs.finish("a")
        try await waitUntil("the admitted run has finished and drained") {
            try f.opened().last == .finished(runId: "a", reason: .complete) &&
                persistedReplyOutbox(storage, linkID: f.linkID).isEmpty
        }
        let (otherID, otherMaterial) = try await pairQR(host: f.host, relay: f.relay,
                                                       binding: f.relay.binding, offerByte: 0x38)
        _ = try await sendStop("unknown", from: f, to: f.relay, counter: 2)
        func stopFromOther(counter: UInt64) throws -> String {
            let wire = try NativeDeviceLinkEnvelope.seal(.stop(runId: "a"), counter: counter,
                                                         timestamp: f.clock.now, material: otherMaterial)
            return emitPhoneFrame(wire, linkID: otherID, through: f.relay)
        }
        let unrelated = try stopFromOther(counter: 1)
        try await waitUntil("the other phone's valid Stop is handled") { f.relay.didAcknowledge(unrelated) }

        let originalWire = try NativeDeviceLinkEnvelope.seal(.stop(runId: "a"), counter: 3,
                                                             timestamp: f.clock.now, material: f.material)
        let invalid = emitPhoneFrame(originalWire, linkID: otherID, through: f.relay)
        let afterInvalid = try stopFromOther(counter: 2)
        try await waitUntil("the other phone's next valid Stop is handled") { f.relay.didAcknowledge(afterInvalid) }
        XCTAssertFalse(f.relay.didAcknowledge(invalid))
        XCTAssertTrue(f.relay.attempts.isEmpty)
        XCTAssertEqual(try persistedReplyOutbox(storage, linkID: f.linkID), [])
        XCTAssertEqual(try persistedReplyOutbox(storage, linkID: otherID), [])

        let revoke = UUID().uuidString.lowercased()
        f.relay.emit(.revoked(id: revoke, linkID: f.linkID))
        try await waitUntil("the original phone is revoked") { f.relay.didAcknowledge(revoke) }
        let revoked = emitPhoneFrame(originalWire, linkID: f.linkID, through: f.relay)
        let afterRevoked = try stopFromOther(counter: 3)
        try await waitUntil("the other link stays active") { f.relay.didAcknowledge(afterRevoked) }
        XCTAssertFalse(f.relay.didAcknowledge(revoked))
        XCTAssertEqual(f.host.phones.map(\.id), [otherID])
        XCTAssertTrue(f.relay.attempts.isEmpty)
    }

    func testStopLeavesAFullOrUnreadableSavedOutboxIntact() async throws {
        for damaged in [false, true] {
            let storage = ReconnectMemoryStorage()
            let (f, received) = try await prepareSavedQueueFixture(storage: storage)
            let bodies: [NativeDeviceLinkBody] = (0..<(damaged ? 3 : 256)).map {
                .finished(runId: "other-\($0)", reason: .stopped)
            }
            XCTAssertEqual(try saveQueue(bodies, in: storage, linkID: f.linkID, damaged: damaged), received + 1)
            let original = try persistedReplyOutbox(storage, linkID: f.linkID)
            let (host, relay) = try await restart(f, storage: storage)
            defer { host.disconnectFixture() }
            relay.holdSends = true
            relay.emit(.ready)
            try await waitUntil("the saved queue has one writer") { relay.waitingSends == 1 }

            _ = try await sendStop("a", from: f, to: relay, counter: 2)
            XCTAssertEqual(try persistedReplyOutbox(storage, linkID: f.linkID), original)
            XCTAssertEqual(relay.attempts, Array(original.prefix(1)))
            if !damaged {
                XCTAssertEqual(host.statusMessage, "Linked phone messages are waiting for space. Try again after the phone reconnects.")
            }
        }
    }

    func testStopDoesNotDeliverATerminalIfItsSaveFails() async throws {
        let storage = ReconnectMemoryStorage()
        let (f, received) = try await prepareSavedQueueFixture(storage: storage)
        let (host, relay) = try await restart(f, storage: storage)
        defer { host.disconnectFixture() }
        relay.emit(.ready)
        try await waitUntil("the restarted host is online") { host.phones.first?.connectionStatus == .online }

        let wire = try NativeDeviceLinkEnvelope.seal(.stop(runId: "a"), counter: 2,
                                                     timestamp: f.clock.now, material: f.material)
        let writes = storage.writeCount
        storage.failAfterNextSave()
        let delivery = emitPhoneFrame(wire, linkID: f.linkID, through: relay)
        try await waitUntil("the outbound save fails closed") { !host.isEnabled }
        XCTAssertEqual(storage.writeCount, writes + 1, "Only the inbound receive was saved")
        XCTAssertEqual(host.statusMessage, "Secure storage could not be updated. Restart Fusion to reconnect.")
        XCTAssertFalse(relay.didAcknowledge(delivery))
        XCTAssertTrue(relay.attempts.isEmpty)
        XCTAssertEqual(try persistedReplyOutbox(storage, linkID: f.linkID), [])
        let counter = try XCTUnwrap(persistedReplyLink(storage, linkID: f.linkID)["sendCounter"] as? NSNumber)
        XCTAssertEqual(counter.uint64Value, received + 1)
    }

    private func sendStop(_ runID: String, from f: Replies, to relay: ReconnectMockRelay,
                          counter: UInt64) async throws -> String {
        let wire = try NativeDeviceLinkEnvelope.seal(.stop(runId: runID), counter: counter,
                                                     timestamp: f.clock.now, material: f.material)
        let delivery = emitPhoneFrame(wire, linkID: f.linkID, through: relay)
        try await waitUntil("the Stop frame at counter \(counter) is handled") { relay.didAcknowledge(delivery) }
        return wire
    }

    private func emitPhoneFrame(_ wire: String, linkID: String, through relay: ReconnectMockRelay) -> String {
        let delivery = UUID().uuidString.lowercased()
        relay.emit(.frame(id: delivery, linkID: linkID, frame: wire))
        return delivery
    }

    func testAnApprovalGoesAheadOfItsOwnChatsUnsentText() async throws {
        let f = try await makeReplies(chats: ["a"])
        defer { f.host.disconnectFixture() }
        f.runs.reply("a", "I will change this file.")
        f.runs.events["a"]?.yield(.approval(UUID(), "Change the file"))
        try await waitUntil("both arrive") { (try? f.opened().count) == 3 }
        let sent = try f.opened()
        guard case .approval("a", _, "Change the file", _) = sent[1] else { return XCTFail("The text went first") }
        XCTAssertEqual(sent[2], .reply(runId: "a", text: "I will change this file."))
    }

    // MARK: - Ten minutes away

    /// The relay keeps 64 messages for a phone that is away and then refuses more. The phone opens
    /// them when it returns and ignores what is older than two minutes, as iPhone build 25 does.
    func testAPhoneAwayForTenMinutesKeepsItsLinkAndOrder() async throws {
        let f = try await makeReplies(chats: ["a", "b"])
        defer { f.host.disconnectFixture() }
        var written = ["a": "", "b": ""]
        f.clock.advances = true
        f.relay.phoneIsAway = true
        let start = f.clock.now
        var step = 0
        while f.clock.now - start < 600_000, step < 5_000 {
            for id in ["a", "b"] { f.runs.reply(id, "\(step) "); written[id]! += "\(step) " }
            step += 1
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertGreaterThanOrEqual(f.clock.now - start, 600_000)
        f.clock.advances = false
        f.relay.phoneIsAway = false
        for id in ["a", "b"] { f.runs.finish(id) }
        try await waitUntil("both runs end") { (try? f.phoneReads().ends.count) == 2 }

        let phone = try f.phoneReads()
        XCTAssertEqual(f.host.phones.first?.connectionStatus, .online)
        XCTAssertEqual(phone.ends, ["a": .complete, "b": .complete])
        for id in ["a", "b"] {
            let read = (phone.text[id] ?? "").split(separator: " ").compactMap { Int($0) }
            XCTAssertEqual(read, Array(Set(read)).sorted(), "Order or repeats in chat \(id)")
            XCTAssertTrue(written[id]!.hasSuffix(phone.text[id] ?? "-"), "Only the oldest text may be missing")
        }
        // The Mac cannot see that the phone is away. This passes once it can (presence).
        XCTExpectFailure("Text that waited at the relay for more than two minutes is ignored by the phone") {
            XCTAssertEqual(phone.expired, 0, "Expired pieces")
            XCTAssertEqual(phone.text, written)
        }
    }

    /// Unlike the test above, the server reports that the phone is away.
    func testAPhoneThatIsKnownToBeAwayGetsEveryWordWhenItReturns() async throws {
        let f = try await makeReplies(chats: ["a", "b"])
        defer { f.host.disconnectFixture() }
        f.clock.presenceStaysUnreported = true
        let before = f.relay.sentFrames(for: f.linkID).count
        f.relay.emit(.presence(linkID: f.linkID, connected: false))
        try await waitUntil("the Mac knows that the phone is away") { f.host.peerPresence(for: f.linkID) == .offline }
        f.relay.phoneIsAway = true
        var written = ["a": "", "b": ""]
        for step in 0..<300 {
            for id in ["a", "b"] { f.runs.reply(id, "\(step) "); written[id]! += "\(step) " }
            f.clock.now += 2_000
            try await Task.sleep(for: .milliseconds(1))
            guard step % 30 == 29 else { continue }
            // The server ends this Mac's stream every minute and says again who is there.
            f.relay.dropActiveStream(with: NativeDeviceLinkRelayError.streamInterrupted)
            try await waitUntil("the Mac's stream ends") { f.host.phones.first?.connectionStatus == .offline }
            f.relay.emit(.ready)
            try await waitUntil("the Mac's stream is back") { f.host.phones.first?.connectionStatus == .online }
            try await Task.sleep(for: .milliseconds(30))
            f.relay.emit(.presence(linkID: f.linkID, connected: false))
            try await waitUntil("the absence is reported again") { f.host.peerPresence(for: f.linkID) == .offline }
        }
        f.runs.finish("b")
        try await waitUntil("one chat ends while the phone is away") { f.host.visibleRuns.count == 1 }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(f.relay.sentFrames(for: f.linkID).count, before, "Nothing may leave for a phone that is away")

        f.relay.phoneIsAway = false
        f.relay.emit(.presence(linkID: f.linkID, connected: true))
        f.runs.finish("a")
        try await waitUntil("both runs end") { (try? f.phoneReads().ends.count) == 2 }
        let phone = try f.phoneReads()
        // Only the two starts are old: this check reads the whole history at the present time.
        XCTAssertLessThanOrEqual(phone.expired, before)
        XCTAssertEqual(phone.text, written)
        XCTAssertEqual(phone.ends, ["a": .complete, "b": .complete])
    }

    func testAServerThatStopsReportingPresenceDoesNotHoldAReplyForever() async throws {
        let f = try await makeReplies(chats: ["a"])
        defer { f.host.disconnectFixture() }
        f.relay.emit(.presence(linkID: f.linkID, connected: false))
        try await waitUntil("the Mac knows that the phone is away") { f.host.peerPresence(for: f.linkID) == .offline }
        f.runs.reply("a", "kept")
        f.runs.finish("a")
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(f.text("a"), "")
        f.relay.dropActiveStream(with: NativeDeviceLinkRelayError.streamInterrupted)
        f.relay.emit(.ready)
        try await waitUntil("the reply leaves without a report") { f.ends() == ["a": .complete] }
        XCTAssertEqual(f.text("a"), "kept")
    }

    func testAMacAwayForTenMinutesLosesAtMostThePieceThatWasLeaving() async throws {
        let storage = ReconnectMemoryStorage()
        let f = try await makeReplies(chats: ["a", "b"], storage: storage)
        defer { f.relay.holdSends = false; f.host.disconnectFixture() }

        var phone = ReplyReceiver()
        try phone.readNewFrames(from: f)
        XCTAssertEqual(phone.messages, [.started(runId: "a"), .started(runId: "b")])
        XCTAssertEqual(phone.frameCount, 2)
        try await waitUntil("the host records both start deliveries") {
            try persistedReplyOutbox(storage, linkID: f.linkID).isEmpty
        }
        let beforeOutage = phone.frameCount
        print("RECONNECT Mac-away before hold: received \(beforeOutage)")

        f.relay.holdSends = true
        f.runs.reply("a", "0 ")
        try await waitUntil("one piece is leaving") { f.relay.waitingSends == 1 }
        let outbox = try persistedReplyOutbox(storage, linkID: f.linkID)
        XCTAssertEqual(outbox.count, 1)
        let heldReply = try XCTUnwrap(outbox.first)
        f.relay.dropActiveStream(with: NativeDeviceLinkRelayError.streamInterrupted)
        try await waitUntil("the Mac is offline and the held send is canceled") {
            f.host.phones.first?.connectionStatus == .offline && f.relay.waitingSends == 0
        }
        for step in 1...40 { for id in ["a", "b"] { f.runs.reply(id, "\(step) ") } }
        try await Task.sleep(for: .milliseconds(100))
        try phone.readNewFrames(from: f)
        XCTAssertEqual(phone.frameCount, beforeOutage)
        print("RECONNECT Mac-away before clock jump: received \(phone.frameCount), held 1")
        f.clock.now += 600_000
        f.relay.holdSends = false
        f.relay.emit(.ready)
        for id in ["a", "b"] { f.runs.finish(id) }
        try await waitUntil("both runs end and the host records delivery") {
            try phone.readNewFrames(from: f)
            let finishedChats = Set(phone.messages.compactMap { message -> String? in
                if case .finished(let id, _) = message { return id }
                return nil
            })
            guard finishedChats.contains("a"), finishedChats.contains("b") else { return false }
            return try persistedReplyOutbox(storage, linkID: f.linkID).isEmpty
        }

        try phone.readNewFrames(from: f)
        let frames = f.relay.sentFrames(for: f.linkID)
        XCTAssertEqual(phone.frameCount, frames.count)
        print("RECONNECT Mac-away after reconnect: received \(phone.frameCount - beforeOutage), "
              + "total \(phone.frameCount), expired counters \(phone.expiredCounters)")
        XCTAssertLessThanOrEqual(phone.expiredCounters.count, 1)
        if let expired = phone.expiredCounters.first {
            XCTAssertEqual(expired, UInt64(beforeOutage + 1))
            XCTAssertTrue(frames.first(where: { $0.0 == expired })?.1 == heldReply, "Only the held reply may expire")
        }

        var text: [String: String] = [:]
        var ends: [String: NativeDeviceLinkBody.FinishReason] = [:]
        for message in phone.messages.dropFirst(beforeOutage) {
            switch message {
            case .reply(let id, let piece):
                XCTAssertTrue(id == "a" || id == "b")
                XCTAssertNil(ends[id], "Reply arrived after the terminal for \(id)")
                text[id, default: ""] += piece
            case .finished(let id, let reason):
                XCTAssertNil(ends.updateValue(reason, forKey: id), "Duplicate terminal for \(id)")
            default:
                XCTFail("Unexpected message after reconnect: \(message)")
            }
        }
        let later = (1...40).map { "\($0) " }.joined()
        XCTAssertEqual(ends, ["a": .complete, "b": .complete])
        XCTAssertTrue(text["a"] == later || text["a"] == "0 " + later)
        XCTAssertEqual(text["b"], later)
        // It is sealed with its time and number, and the relay may have it already. It cannot be sealed again.
        XCTExpectFailure("The piece that was already sealed expires") {
            XCTAssertEqual(text["a"], "0 " + later)
        }
    }

    // MARK: - Saved data between versions

    /// One step for each app version, in its own process. See prove.sh.
    func testSavedQueueStep() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let step = environment["FUSION_LINK_TRIP_STEP"], let path = environment["FUSION_LINK_TRIP_DIR"] else {
            throw XCTSkip("Runs only between two versions")
        }
        let folder = URL(fileURLWithPath: path), storage = ReconnectFileStorage(url: folder.appending(path: "state.json"))
        let phoneFile = folder.appending(path: "phone.json")
        func savedOutbox(_ id: String) throws -> [String] {
            let bytes = try XCTUnwrap(try storage.load())
            let state = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let link = try XCTUnwrap((state["links"] as? [String: Any])?[id] as? [String: Any])
            XCTAssertNotEqual(link["quarantined"] as? Bool, true)
            return try XCTUnwrap(link["outbox"] as? [String])
        }
        if step == "write" {
            let f = try await makeReplies(chats: ["a"], storage: storage)
            let received = f.relay.sentFrames(for: f.linkID).count
            f.relay.holdSends = true
            for index in 1...80 { f.runs.events["a"]?.yield(.approval(UUID(), "Step \(index)")) }
            try await waitUntil("80 messages wait") { (try? savedOutbox(f.linkID).count) == 80 }
            f.host.disconnectFixture()
            let count = try savedOutbox(f.linkID).count
            XCTAssertGreaterThan(count, 64)
            print("TRIP write: \(count) waiting")
            try JSONEncoder().encode(TripPhone(received: UInt64(received), sent: 1, material: f.material)).write(to: phoneFile)
            return
        }
        var phone = try JSONDecoder().decode(TripPhone.self, from: Data(contentsOf: phoneFile))
        let id = phone.material.linkId, waiting = try savedOutbox(id)
        if step == "open" { XCTAssertGreaterThan(waiting.count, 64) }
        let relay = ReconnectMockRelay(binding: try makeBinding()), runs = ReplyRuns(), clock = ReplyClock(now: now)
        relay.listedLinks = [id]
        let host = NativeDeviceLinkHost(storage: storage, now: { clock.now }, sleep: { try await clock.sleep($0) },
                                        unitRandom: { 0.5 })
        defer { host.disconnectFixture() }
        try startReplies(host, relay: relay, runs: runs)
        await host.refreshProjects()
        relay.emit(.ready)
        try await waitUntil("the saved messages left") { relay.sentFrames(for: id).count >= waiting.count }
        XCTAssertEqual(Array(relay.sentFrames(for: id).map(\.1).prefix(waiting.count)), waiting, "Order")

        phone.sent += 1
        let run = "run-" + step
        let wire = try NativeDeviceLinkEnvelope.seal(
            .start(runId: run, chatId: "chat-" + step, projectId: "project-1", mode: .askForApproval, prompt: "Go"),
            counter: phone.sent, timestamp: now, material: phone.material)
        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: id, frame: wire))
        try await waitUntil("a new chat starts") { runs.events[run] != nil }
        runs.reply(run, "still linked")
        runs.finish(run)
        func read() throws -> [NativeDeviceLinkBody] {
            try relay.sentFrames(for: id).map {
                guard case .message(let body) = try NativeDeviceLinkEnvelope.open(
                    $0.1, expectedCounter: phone.received + $0.0, now: now, material: phone.material) else {
                    throw NativeDeviceLinkWireError.invalidEnvelope
                }
                return body
            }
        }
        try await waitUntil("the new chat ends") {
            (try? read().contains(.finished(runId: run, reason: .complete))) == true
        }
        XCTAssertTrue(try read().contains(.reply(runId: run, text: "still linked")))
        try await waitUntil("nothing waits") { (try? savedOutbox(id).isEmpty) == true }
        print("TRIP \(step): \(waiting.count) saved messages sent in order, then a new chat")
        phone.received += UInt64(relay.sentFrames(for: id).count)
        try JSONEncoder().encode(phone).write(to: phoneFile)
    }

    private struct TripPhone: Codable {
        var received: UInt64
        var sent: UInt64
        let material: NativeDeviceLinkMaterial
    }

    // MARK: - A full outbox

    func testAFullOutboxLosesNoTextAndNoEnd() async throws {
        let f = try await makeReplies(chats: ["a", "b", "c"])
        defer { f.relay.holdSends = false; f.host.disconnectFixture() }
        f.relay.holdSends = true
        // Together about 98 pieces. The outbox holds 64 messages.
        let texts = ["a": String(repeating: "Grüße 👋🏽 ", count: 9_000), "b": String(repeating: "zwei ", count: 40_000)]
        for (id, text) in texts { f.runs.reply(id, text); f.runs.finish(id) }
        try await waitUntil("both long chats ended on the Mac") { f.host.visibleRuns.count == 1 }
        f.runs.events["c"]?.yield(.approval(UUID(), "Review"))
        f.runs.finish("c")
        try await waitUntil("the third chat ended on the Mac") { f.host.visibleRuns.isEmpty }
        f.relay.holdSends = false
        try await waitUntil("the phone sees three ends") { f.ends().count == 3 }

        XCTAssertEqual(f.ends(), ["a": .complete, "b": .complete, "c": .complete])
        for (id, text) in texts { XCTAssertTrue(f.text(id) == text, "Chat \(id) lost or repeated text") }
        let sent = try f.opened()
        XCTAssertTrue(sent.contains { if case .approval("c", _, _, _) = $0 { return true }; return false })
        for id in ["a", "b"] {
            let end = try XCTUnwrap(sent.firstIndex(of: .finished(runId: id, reason: .complete)))
            XCTAssertFalse(sent[end...].contains { if case .reply(id, _) = $0 { return true }; return false })
        }
    }

    func testAReplyThatCannotLeaveBeforeClosingIsMarkedAsFailed() async throws {
        let f = try await makeReplies(chats: ["a", "b"])
        defer { f.relay.holdSends = false; f.host.disconnectFixture() }
        f.relay.holdSends = true
        for id in ["a", "b"] { f.runs.reply(id, String(repeating: id, count: 200_000)); f.runs.finish(id) }
        try await waitUntil("both chats ended on the Mac") { f.host.visibleRuns.isEmpty }
        f.host.setEnabled(false)
        f.relay.holdSends = false
        try await waitUntil("the phone sees both ends") { f.ends().count == 2 }
        for (id, reason) in f.ends() {
            XCTAssertEqual(reason, f.text(id).count == 200_000 ? .complete : .failed, "Chat \(id)")
        }
        XCTAssertTrue(f.ends().values.contains(.failed))
    }

    @MainActor private final class ReplyRuns {
        var events: [String: AsyncStream<NativePhoneRunEvent>.Continuation] = [:]
        func reply(_ id: String, _ text: String) { events[id]?.yield(.reply(text)) }
        func finish(_ id: String) { events[id]?.yield(.finished(.complete)); events[id]?.finish() }
    }

    /// Reply waits are short. The waits after a refusal are recorded.
    @MainActor private final class ReplyClock {
        private(set) var waits: [Duration] = []
        var now: Int64
        /// Short waits then move the clock as well.
        var advances = false
        /// The wait for a presence report does not end during the test.
        var presenceStaysUnreported = false
        init(now: Int64) { self.now = now }
        func sleep(_ duration: Duration) async throws {
            if advances, duration <= .seconds(30) {
                try await Task.sleep(for: .milliseconds(5))
                now += Int64(duration / .milliseconds(1))
                return
            }
            if presenceStaysUnreported, duration == .seconds(20) { return try await Task.sleep(for: .seconds(60)) }
            if duration == .milliseconds(1_600) { return try await Task.sleep(for: .milliseconds(10)) }
            if duration > .seconds(30) { return try await Task.sleep(for: .seconds(60)) }
            waits.append(duration)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor private struct Replies {
        let host: NativeDeviceLinkHost
        let relay: ReconnectMockRelay
        let runs: ReplyRuns
        let clock: ReplyClock
        let linkID: String
        let material: NativeDeviceLinkMaterial
        let sendPhone: (NativeDeviceLinkBody) -> Void

        /// What the phone reads. A gap, a repeat or a wrong order fails here.
        func opened() throws -> [NativeDeviceLinkBody] {
            try relay.sentFrames(for: linkID).map {
                guard case .message(let body) = try NativeDeviceLinkEnvelope.open(
                    $0.1, expectedCounter: $0.0, now: clock.now, material: material) else {
                    throw NativeDeviceLinkWireError.invalidEnvelope
                }
                return body
            }
        }

        /// Like `opened`, but reads everything now, and counts what is too old instead of failing.
        func phoneReads() throws -> (text: [String: String], ends: [String: NativeDeviceLinkBody.FinishReason], expired: Int) {
            var text: [String: String] = [:], ends: [String: NativeDeviceLinkBody.FinishReason] = [:], expired = 0
            for (counter, frame) in relay.sentFrames(for: linkID) {
                switch try NativeDeviceLinkEnvelope.open(frame, expectedCounter: counter, now: clock.now, material: material) {
                case .message(.reply(let id, let piece)): text[id, default: ""] += piece
                case .message(.finished(let id, let reason)): ends[id] = reason
                case .message: break
                case .stale: expired += 1
                case .startExpired(let id):
                    XCTFail("Unexpected expired start from Mac for run \(id)")
                }
            }
            return (text, ends, expired)
        }

        func ends() -> [String: NativeDeviceLinkBody.FinishReason] {
            ((try? opened()) ?? []).reduce(into: [:]) {
                if case .finished(let id, let reason) = $1 { $0[id] = reason }
            }
        }

        func text(_ run: String) -> String {
            ((try? opened()) ?? []).reduce(into: "") {
                if case .reply(run, let piece) = $1 { $0 += piece }
            }
        }
    }

    @MainActor private struct ReplyReceiver {
        private(set) var messages: [NativeDeviceLinkBody] = []
        private(set) var expiredCounters: [UInt64] = []
        var frameCount: Int { messages.count + expiredCounters.count }

        /// A phone keeps prior receipts when the test clock advances.
        mutating func readNewFrames(from fixture: Replies) throws {
            let frames = fixture.relay.sentFrames(for: fixture.linkID)
            XCTAssertGreaterThanOrEqual(frames.count, frameCount, "Relay delivery history shrank")
            for (counter, frame) in frames.dropFirst(frameCount) {
                let expected = UInt64(frameCount + 1)
                XCTAssertEqual(counter, expected)
                switch try NativeDeviceLinkEnvelope.open(frame, expectedCounter: expected, now: fixture.clock.now,
                                                         material: fixture.material) {
                case .message(let body): messages.append(body)
                case .stale: expiredCounters.append(counter)
                case .startExpired(let id):
                    XCTFail("Unexpected expired start from Mac for run \(id)")
                    throw NativeDeviceLinkWireError.invalidEnvelope
                }
            }
        }
    }

    private func persistedReplyOutbox(_ storage: ReconnectMemoryStorage, linkID: String) throws -> [String] {
        try XCTUnwrap(persistedReplyLink(storage, linkID: linkID)["outbox"] as? [String])
    }

    private func persistedReplyLink(_ storage: ReconnectMemoryStorage, linkID: String) throws -> [String: Any] {
        let data = try XCTUnwrap(storage.load())
        let state = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let links = try XCTUnwrap(state["links"] as? [String: Any])
        return try XCTUnwrap(links[linkID] as? [String: Any])
    }

    private func startReplies(_ host: NativeDeviceLinkHost, relay: ReconnectMockRelay, runs: ReplyRuns) throws {
        try host.useFixture(relay: relay, projects: {
            [.init(id: "project-1", name: "Replies", isAllowed: true),
             .init(id: "project-2", name: "Other", isAllowed: false)]
        }, start: { request, _ in
            let (stream, continuation) = AsyncStream.makeStream(of: NativePhoneRunEvent.self)
            return .init(threadID: UUID(), events: stream, decide: { _, _ in }, stop: { continuation.finish() },
                         begin: { runs.events[request.id] = continuation })
        })
    }

    private func makeReplies(chats: [String],
                             storage: any NativeDeviceLinkSecretStorage = ReconnectMemoryStorage(),
                             observeSleep: ((Duration) -> Void)? = nil) async throws -> Replies {
        let binding = try makeBinding(), clock = ReplyClock(now: now), runs = ReplyRuns()
        let relay = ReconnectMockRelay(binding: binding)
        let host = NativeDeviceLinkHost(storage: storage, now: { clock.now }, sleep: { duration in
            observeSleep?(duration)
            try await clock.sleep(duration)
        }, unitRandom: { 0.5 })
        try startReplies(host, relay: relay, runs: runs)
        await host.refreshProjects()
        host.setProjectAllowed("project-1", allowed: true)
        relay.emit(.ready)
        let (linkID, material) = try await pairQR(host: host, relay: relay, binding: binding)
        var counter: UInt64 = 1
        let sendPhone: (NativeDeviceLinkBody) -> Void = { body in
            guard let wire = try? NativeDeviceLinkEnvelope.seal(body, counter: counter, timestamp: clock.now, material: material)
            else { return XCTFail("The phone could not seal \(body)") }
            counter += 1
            relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: linkID, frame: wire))
        }
        let replies = Replies(host: host, relay: relay, runs: runs, clock: clock, linkID: linkID, material: material,
                              sendPhone: sendPhone)
        for (index, id) in chats.enumerated() {
            sendPhone(.start(runId: id, chatId: "chat-" + id, projectId: "project-1", mode: .askForApproval, prompt: "Go"))
            try await waitUntil("run \(id) started") { relay.sentFrames(for: linkID).count == index + 1 }
        }
        return replies
    }

    private func waitUntil(_ label: String, _ predicate: () throws -> Bool) async throws {
        for _ in 0..<800 {
            if try predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for \(label)")
    }
}

@MainActor
private final class SleepRecorder {
    private(set) var reconnectSleeps: [Duration] = []
    private(set) var replyTimers = 0
    var holdReplyTimer = false

    func clearReconnectSleeps() {
        reconnectSleeps.removeAll()
    }

    func record(_ duration: Duration) async throws {
        try Task.checkCancellation()
        // 1600 ms is reply coalescing; > 10 s are offer/approval deadlines.
        if duration == .milliseconds(1_600) {
            replyTimers += 1
            try await Task.sleep(for: holdReplyTimer ? .seconds(60) : .milliseconds(15))
            return
        }
        if duration > .seconds(10) {
            try await Task.sleep(for: .seconds(60))
            return
        }
        reconnectSleeps.append(duration)
        try await Task.sleep(for: .milliseconds(5))
    }
}

@MainActor
private final class ReconnectStubEngine {
    var events: AsyncStream<NativePhoneRunEvent>.Continuation?
    private(set) var beginCount = 0

    func prepare(_ request: NativePhoneRunRequest, valid: @escaping @MainActor () -> Bool) throws -> NativePhoneRunHandle {
        let threadID = request.threadID ?? UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: NativePhoneRunEvent.self)
        return .init(threadID: threadID, events: stream, decide: { _, _ in }, stop: {
            continuation.finish()
        }, begin: {
            guard valid() else { throw NativePhoneRunAdmissionError(.deviceOff) }
            self.beginCount += 1
            self.events = continuation
        })
    }
}

private final class ReconnectMemoryStorage: NativeDeviceLinkSecretStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    private var writes = 0
    private var writesFail = false
    private var successfulWriteLimit: Int?
    var writeCount: Int { lock.withLock { writes } }
    var failWrites: Bool {
        get { lock.withLock { writesFail } }
        set { lock.withLock { writesFail = newValue } }
    }
    func failAfterNextSave() {
        lock.withLock { successfulWriteLimit = writes + 1 }
    }

    func load() throws -> Data? { lock.withLock { data } }
    func save(_ bytes: Data) throws {
        try lock.withLock {
            if writesFail { throw ProjectError.metadataCorrupt }
            if let successfulWriteLimit, writes >= successfulWriteLimit { throw ProjectError.metadataCorrupt }
            data = bytes
            writes += 1
        }
    }
    func delete() throws { lock.withLock { data = nil } }
}

private final class ReconnectFileStorage: NativeDeviceLinkSecretStorage, @unchecked Sendable {
    private let url: URL
    init(url: URL) { self.url = url }
    func load() throws -> Data? { FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil }
    func save(_ bytes: Data) throws { try bytes.write(to: url, options: .atomic) }
    func delete() throws { try FileManager.default.removeItem(at: url) }
}

private final class ReconnectMockRelay: NativeDeviceLinkRelaying, @unchecked Sendable {
    enum StreamOutcome {
        case openAndReady
        case openReadyAndCloseCleanly
        case throwError(any Error)
    }

    let binding: NativeDeviceLinkBinding
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<NativeDeviceLinkEvent, any Error>.Continuation?
    private var buffered: [NativeDeviceLinkEvent] = []
    private var eventHandler: (@Sendable (NativeDeviceLinkEvent) async throws -> Void)?
    var currentEventHandler: (@Sendable (NativeDeviceLinkEvent) async throws -> Void)? {
        lock.withLock { eventHandler }
    }
    var acknowledgementCount: Int { lock.withLock { acknowledgements.count } }
    private var outcomes: [StreamOutcome] = []
    var queuedStreamOutcomes: [StreamOutcome] {
        get { lock.withLock { outcomes } }
        set { lock.withLock { outcomes = newValue } }
    }
    var nextOffer: NativeDeviceLinkOffer?
    var listedLinks: [String] = []
    var failLinksRemaining = 0
    private var confirmations = 0
    var confirmCalls: Int { lock.withLock { confirmations } }
    private var rawFrames: [(linkID: String, frame: String)] = []
    private var acknowledgements: Set<String> = []

    init(binding: NativeDeviceLinkBinding) {
        self.binding = binding
    }

    func emit(_ event: NativeDeviceLinkEvent) {
        lock.withLock {
            if let continuation { continuation.yield(event) }
            else { buffered.append(event) }
        }
    }

    func dropActiveStream(with error: any Error) {
        let active = lock.withLock { () -> AsyncThrowingStream<NativeDeviceLinkEvent, any Error>.Continuation? in
            let current = continuation
            continuation = nil
            return current
        }
        active?.finish(throwing: error)
    }

    func clearPairingFrames() {
        lock.withLock { rawFrames.removeAll(); tried.removeAll() }
    }

    func sentFrames(for linkID: String) -> [(UInt64, String)] {
        lock.withLock {
            rawFrames.filter { $0.linkID == linkID }.enumerated().map { (UInt64($0.offset + 1), $0.element.frame) }
        }
    }

    func receive(_ handler: @escaping @Sendable (NativeDeviceLinkEvent) async throws -> Void) async throws {
        let outcome = lock.withLock { () -> StreamOutcome? in
            outcomes.isEmpty ? nil : outcomes.removeFirst()
        }
        if let outcome {
            switch outcome {
            case .throwError(let error):
                throw error
            case .openReadyAndCloseCleanly:
                try await handler(.ready)
                return
            case .openAndReady:
                break
            }
        }

        let (stream, cont) = AsyncThrowingStream<NativeDeviceLinkEvent, any Error>.makeStream()
        let initial = lock.withLock { () -> [NativeDeviceLinkEvent] in
            continuation = cont
            eventHandler = handler
            let pending = buffered
            buffered.removeAll()
            return outcome != nil ? [.ready] + pending : pending
        }
        defer {
            lock.withLock {
                if continuation != nil { continuation = nil }
                eventHandler = nil
            }
        }
        for item in initial {
            try Task.checkCancellation()
            try await handler(item)
        }
        for try await item in stream {
            try Task.checkCancellation()
            try await handler(item)
        }
    }

    func offer() async throws -> NativeDeviceLinkOffer {
        guard let offer = lock.withLock({ nextOffer }) else { throw NativeDeviceLinkRelayError.invalidResponse }
        return offer
    }

    func links() async throws -> [NativeDeviceLinkRelayLink] {
        let shouldFail = lock.withLock { () -> Bool in
            if failLinksRemaining > 0 {
                failLinksRemaining -= 1
                return true
            }
            return false
        }
        if shouldFail { throw NativeDeviceLinkRelayError.http(status: 503, code: .backendUnavailable) }
        let ids = lock.withLock { listedLinks }
        return ids.map { .init(linkID: $0, createdAt: Date(timeIntervalSince1970: 1_760_000_000)) }
    }

    func attach(linkID: String, identity: Curve25519.Signing.PrivateKey) async throws {}

    private var holding = false, heldSends = 0, refusals: [any Error] = []
    var holdSends: Bool {
        get { lock.withLock { holding } }
        set { lock.withLock { holding = newValue } }
    }
    private var keptForPhone: Int?
    /// While the phone is away, the relay keeps 64 messages and refuses the next.
    var phoneIsAway: Bool {
        get { lock.withLock { keptForPhone != nil } }
        set { lock.withLock { keptForPhone = newValue ? 0 : nil } }
    }
    var waitingSends: Int { lock.withLock { heldSends } }
    func refuseNextSends(_ errors: [any Error]) { lock.withLock { refusals = errors } }
    private var tried: [String] = [], lostAnswers = 0
    /// Every message given to the relay, also when it was refused or its answer was lost.
    var attempts: [String] { lock.withLock { tried } }
    /// The relay takes the message, but the Mac does not hear it. The next send then waits.
    func loseNextAnswers(_ count: Int) { lock.withLock { lostAnswers = count; holding = false } }

    func send(linkID: String, frame: String) async throws {
        lock.withLock { heldSends += 1; tried.append(frame) }
        defer { lock.withLock { heldSends -= 1 } }
        while holdSends { try await Task.sleep(for: .milliseconds(2)) }
        try lock.withLock {
            if !refusals.isEmpty { throw refusals.removeFirst() }
            if let kept = keptForPhone {
                guard kept < 64 else { throw NativeDeviceLinkRelayError.http(status: 429, code: .limit) }
                keptForPhone = kept + 1
            }
            rawFrames.append((linkID, frame))
            if lostAnswers > 0 {
                lostAnswers -= 1
                holding = true
                throw NativeDeviceLinkRelayError.http(status: 503, code: .backendUnavailable)
            }
        }
    }

    func confirm(linkID: String) async throws -> Bool {
        lock.withLock { confirmations += 1 }
        return false
    }

    func acknowledge(id: String) async throws {
        _ = lock.withLock { acknowledgements.insert(id) }
    }

    func didAcknowledge(_ id: String) -> Bool {
        lock.withLock { acknowledgements.contains(id) }
    }
    func revoke(linkID: String) async throws {}
}
