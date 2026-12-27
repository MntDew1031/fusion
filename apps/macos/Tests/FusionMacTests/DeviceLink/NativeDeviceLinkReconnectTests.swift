import AppKit
import Darwin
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
        // NSMenu dispatches through NSApplication, which the app normally creates before displaying a menu.
        _ = NSApplication.shared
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
                        offerByte: UInt8 = 0x37, replacing oldID: String? = nil,
                        at time: Int64? = nil, showsText: Bool = false,
                        afterBeginning: () -> Void = {}) async throws -> (String, NativeDeviceLinkMaterial) {
        let (offerID, material) = try await submitPairQR(host: host, relay: relay, binding: binding, offerByte: offerByte,
                                                         replacing: oldID, at: time, showsText: showsText,
                                                         afterBeginning: afterBeginning)
        relay.listedLinks.append(offerID)
        let delivery = UUID().uuidString.lowercased()
        relay.emit(.linked(id: delivery, linkID: offerID))
        try await waitUntil("Phone online and link delivery acknowledged") {
            host.phones.contains { $0.id == offerID && $0.connectionStatus == .online } &&
                relay.didAcknowledge(delivery)
        }
        relay.clearPairingFrames()
        return (offerID, material)
    }

    private func submitPairQR(host: NativeDeviceLinkHost, relay: ReconnectMockRelay, binding: NativeDeviceLinkBinding,
                              offerByte: UInt8 = 0x37, replacing oldID: String? = nil, at time: Int64? = nil,
                              showsText: Bool = false,
                              afterBeginning: () -> Void = {}) async throws -> (String, NativeDeviceLinkMaterial) {
        let offerID = NativeDeviceLinkCrypto.base64url(Data(repeating: offerByte, count: 24))
        let confirmations = relay.confirmCalls
        relay.nextOffer = .init(
            linkID: offerID,
            accountBinding: binding.accountBinding,
            expiresAt: Date(timeIntervalSince1970: Double((time ?? now) + 180_000) / 1_000)
        )
        if let oldID { XCTAssertTrue(host.beginPairing(replacing: oldID)) } else { host.beginPairing() }
        afterBeginning()
        try await waitUntil("QR offer ready") { host.pairing?.id == offerID }
        if showsText { host.pairingTextWasSeen(offerID: offerID) }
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

    /// The phone calls the Mac offline when its list request has no answer after 8 seconds. Behind a refused
    /// reply the answer can take longer. It must still come, once and in order, so the phone returns by itself.
    func testAListRequestBehindARefusedReplyIsAnsweredOnceTheRelayAccepts() async throws {
        let storage = ReconnectMemoryStorage()
        let f = try await makeReplies(chats: ["a"], storage: storage)
        defer { f.relay.holdSends = false; f.host.disconnectFixture() }
        try await waitUntil("the start was delivered") { try persistedReplyOutbox(storage, linkID: f.linkID).isEmpty }
        f.relay.holdSends = true
        f.runs.reply("a", "first ")
        try await waitUntil("the reply is leaving") { f.relay.waitingSends == 1 }
        f.sendPhone(.listProjects(requestId: "check-1"))
        try await waitUntil("the answer waits behind the reply") {
            try persistedReplyOutbox(storage, linkID: f.linkID).count == 2
        }
        let waitsBefore = f.clock.waits.count
        let limit = NativeDeviceLinkRelayError.http(status: 429, code: .limit)
        f.relay.refuseNextSends([limit, limit, limit])
        f.relay.holdSends = false
        try await waitUntil("reply and answer were delivered") {
            try f.opened().count == 3 && persistedReplyOutbox(storage, linkID: f.linkID).isEmpty
        }
        // The phone waits 8 seconds. With a short message in the queue the Mac asks again every 3.
        XCTAssertEqual(Array(f.clock.waits.dropFirst(waitsBefore)), [.seconds(3), .seconds(3), .seconds(3)])
        let sent = try f.opened()
        XCTAssertEqual(sent[1], .reply(runId: "a", text: "first "))
        guard case .projects("check-1", let projects, _) = sent[2] else { return XCTFail("The list request has no answer") }
        XCTAssertEqual(projects.map(\.id), ["project-1"])
        XCTAssertEqual(f.host.phones.first?.connectionStatus, .online)

        f.sendPhone(.listProjects(requestId: "check-2"))
        f.runs.reply("a", "second")
        f.runs.finish("a")
        try await waitUntil("the chat goes on and ends") { f.ends() == ["a": .complete] }
        XCTAssertEqual(f.text("a"), "first second")
        XCTAssertEqual(try f.opened().filter { if case .projects = $0 { return true }; return false }.count, 2)
    }

    /// The relay takes 48 messages a minute on a link, both directions together. The open chat on the
    /// phone uses about 14 of them. A reply that never pauses must leave that room.
    func testALongReplyLeavesRoomForShortMessages() async throws {
        let f = try await makeReplies(chats: ["a"])
        defer { f.host.disconnectFixture() }
        f.relay.limitPerMinute(48, now: f.clock.now)
        f.clock.moved = { [relay = f.relay] in relay.minuteMoved(to: $0) }
        f.clock.advances = true
        let start = f.clock.now
        var written = "", step = 0, asked = 0
        // The phone is connected all the time, so it reads each message when it arrives.
        var phone = ReplyReceiver()
        while f.clock.now - start < 300_000, step < 20_000 {
            f.runs.reply("a", "\(step) ")
            written += "\(step) "
            step += 1
            if f.clock.now - start >= Int64(asked) * 8_500 {
                XCTAssertTrue(f.relay.countPhoneMessage(), "The relay refused the phone at second \((f.clock.now - start) / 1_000)")
                f.sendPhone(.listProjects(requestId: "check-\(asked)"))
                asked += 1
            }
            try await Task.sleep(for: .milliseconds(2))
            try phone.readNewFrames(from: f)
        }
        XCTAssertGreaterThanOrEqual(f.clock.now - start, 300_000)
        f.clock.advances = false
        f.runs.finish("a")
        try await waitUntil("the reply ends") { try f.phoneReads().ends == ["a": .complete] }
        try phone.readNewFrames(from: f)
        XCTAssertEqual(f.relay.refusedByLimit, 0)
        XCTAssertEqual(phone.expiredCounters, [])
        XCTAssertEqual(phone.messages.reduce(into: "") { if case .reply("a", let piece) = $1 { $0 += piece } }, written)
        let pieces = f.relay.sentFrames(for: f.linkID).count - asked
        XCTAssertGreaterThan(pieces, 5 * 20, "The text still arrives at least every 3 seconds")
    }

    func testAListRequestEndsTheLongWaitAfterARefusal() async throws {
        let f = try await makeReplies(chats: ["a"])
        defer { f.host.disconnectFixture() }
        f.clock.heldWait = .milliseconds(6_400)
        let limit = NativeDeviceLinkRelayError.http(status: 429, code: .limit)
        f.relay.refuseNextSends([limit, limit])
        f.runs.reply("a", "first ")
        try await waitUntil("the Mac waits before its third try") { f.clock.waits.last == .milliseconds(6_400) }
        XCTAssertEqual(try f.opened().count, 1)
        f.sendPhone(.listProjects(requestId: "check-1"))
        try await waitUntil("the answer leaves without that wait") { try f.opened().count == 3 }
        let sent = try f.opened()
        XCTAssertEqual(sent[1], .reply(runId: "a", text: "first "), "A refused message keeps its number and its place")
        guard case .projects("check-1", _, _) = sent[2] else { return XCTFail("The list request has no answer") }
    }

    func testStopEndsTheLongWaitAfterARefusal() async throws {
        let f = try await makeReplies(chats: ["a"])
        defer { f.host.disconnectFixture() }
        f.clock.heldWait = .milliseconds(6_400)
        let limit = NativeDeviceLinkRelayError.http(status: 429, code: .limit)
        f.relay.refuseNextSends([limit, limit])
        f.runs.reply("a", "first ")
        try await waitUntil("the Mac waits before its third try") { f.clock.waits.last == .milliseconds(6_400) }
        f.sendPhone(.stop(runId: "a"))
        try await waitUntil("the phone hears the end without that wait") { f.ends() == ["a": .stopped] }
        XCTAssertEqual(f.text("a"), "first ")
    }

    /// The account's 128 messages a minute are shared by all its Macs and links. This Mac must give way with its
    /// text even while a short message is retried, or several Macs keep each other's minute full.
    func testTextGivesWayToOtherMacsWhileAShortMessageIsRetried() async throws {
        let storage = ReconnectMemoryStorage()
        var sleeps: [Duration] = []
        let f = try await makeReplies(chats: ["a"], storage: storage, observeSleep: { sleeps.append($0) })
        defer { f.relay.holdSends = false; f.host.disconnectFixture() }
        let isEmpty = { try self.persistedReplyOutbox(storage, linkID: f.linkID).isEmpty }
        try await waitUntil("the start was delivered") { try isEmpty() }
        f.relay.holdSends = true
        f.sendPhone(.listProjects(requestId: "check-1"))
        try await waitUntil("the answer is leaving") { f.relay.waitingSends == 1 }
        let limit = NativeDeviceLinkRelayError.http(status: 429, code: .limit)
        f.relay.refuseNextSends([limit, limit, limit])
        var before = sleeps.count
        f.relay.holdSends = false
        try await waitUntil("the answer was delivered") { try f.opened().count == 2 && isEmpty() }
        XCTAssertEqual(Array(sleeps.dropFirst(before)), [.seconds(3), .seconds(3), .seconds(3)], "The answer keeps its quick retry")

        before = sleeps.count
        f.runs.reply("a", "text")
        try await waitUntil("the text was delivered") { f.text("a") == "text" }
        XCTAssertEqual(Array(sleeps.dropFirst(before)), [.seconds(10)], "The text has slowed down as after any refusal")
    }

    /// The relay's queue filled up while the phone was away, so the Mac waits its longest time.
    func testAReturningPhoneGetsItsListsWithoutTheLongestWait() async throws {
        let f = try await makeReplies(chats: ["a"])
        defer { f.host.disconnectFixture() }
        f.clock.heldWait = .seconds(10)
        f.relay.phoneIsAway = true
        var written = "", step = 0
        while f.clock.waits.last != .seconds(10), step < 3_000 {
            f.runs.reply("a", "\(step) ")
            written += "\(step) "
            step += 1
            try await Task.sleep(for: .milliseconds(3))
        }
        XCTAssertEqual(f.clock.waits.last, .seconds(10))
        let kept = try f.opened().count
        f.relay.phoneIsAway = false
        f.sendPhone(.listProjects(requestId: "back"))
        try await waitUntil("the returning phone has its answer") {
            try f.opened().contains { if case .projects("back", _, _) = $0 { return true }; return false }
        }
        let sent = try f.opened()
        guard case .reply("a", _) = sent[kept], case .projects("back", _, _) = sent[kept + 1] else {
            return XCTFail("One waiting piece leaves, then the answer")
        }
        f.runs.finish("a")
        try await waitUntil("the reply ends") { f.ends() == ["a": .complete] }
        XCTAssertEqual(f.text("a"), written)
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
        print("REPEATS \(f.exactRepeats) ORDER \(order)")
        XCTAssertLessThanOrEqual(f.exactRepeats, 1, "One dropped connection repeats at most one frame")
        // The dropped connection can cost one chat its turn. Its text then goes with the next one.
        let start = order.prefix(4)
        XCTAssertLessThanOrEqual(zip(start, start.dropFirst()).filter { $0 == $1 }.count, 1, "Chats take turns: \(order)")
    }

    func testAFrameWhoseAnswerWasLostGoesAgainUnchanged() async throws {
        let f = try await makeReplies(chats: ["a"])
        defer { f.host.disconnectFixture() }
        f.relay.failAfterAccepting([NativeDeviceLinkRelayError.transportUnavailable])
        f.runs.reply("a", "once"); f.runs.finish("a")
        try await waitUntil("the run ends") { try f.opened().contains(.finished(runId: "a", reason: .complete)) }

        XCTAssertEqual(f.exactRepeats, 1)
        XCTAssertEqual(try f.opened(), [.started(runId: "a"), .reply(runId: "a", text: "once"),
                                        .finished(runId: "a", reason: .complete)])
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

    func testRetainedReceiveFailureMarkersRequirePairingRepair() async throws {
        for stopping in [false, true] {
            try await checkReceiveFailureRestart(stopping: stopping, order: .retainedMarkers)
        }
    }

    func testLostReceiveFailureMarkersStillReplayStartAndStopInOrder() async throws {
        for stopping in [false, true] {
            try await checkReceiveFailureRestart(stopping: stopping, order: .newerFirst)
            try await checkReceiveFailureRestart(stopping: stopping, order: .inOrder)
        }
    }

    func testPendingReceiveExpiryProcessesTheHeldFrameAndLeavesTheMissingOneUnacknowledged() async throws {
        try await checkReceiveFailureRestart(stopping: false, order: .expires)
    }

    func testExpiryProcessesHeldSixBeforeSevenOnTheSameRestoredStream() async throws {
        try await checkRestoredReceiveExpiry(heldCounters: [6], nextCounter: 7)
    }

    func testExpiryProcessesMultipleHeldFramesInCounterOrderOnTheSameRestoredStream() async throws {
        try await checkRestoredReceiveExpiry(heldCounters: [8, 6, 7], nextCounter: 9)
    }

    private func checkRestoredReceiveExpiry(heldCounters: [UInt64], nextCounter: UInt64) async throws {
        let storage = ReconnectMemoryStorage()
        let fixture = try await makeReplies(chats: [], storage: storage)
        defer { fixture.host.disconnectFixture() }
        for index in 1...4 {
            fixture.sendPhone(.listProjects(requestId: "before-restart-\(index)"))
        }
        let linkID = fixture.linkID
        try await waitUntil("four earlier phone messages have committed and left the outbox") {
            let empty = try persistedReplyOutbox(storage, linkID: linkID).isEmpty
            return fixture.relay.sentFrames(for: linkID).count == 4 && empty
        }
        let checkpoint = try persistedReplyLink(storage, linkID: linkID)
        XCTAssertEqual(checkpoint["receiveCounter"] as? NSNumber, 5)
        let firstOutboundCounter = try XCTUnwrap(checkpoint["sendCounter"] as? NSNumber).uint64Value
        fixture.host.disconnectFixture()

        let expiry = AsyncStream<Void>.makeStream()
        defer { expiry.continuation.finish() }
        let relay = ReconnectMockRelay(binding: fixture.relay.binding)
        relay.listedLinks = [linkID]
        let restored = NativeDeviceLinkHost(storage: storage, now: { fixture.clock.now }, sleep: { duration in
            if duration == .seconds(30) {
                for await _ in expiry.stream { return }
                try Task.checkCancellation()
            } else {
                try await Task.sleep(for: duration)
            }
        })
        defer { restored.disconnectFixture() }
        try startReplies(restored, relay: relay, runs: ReplyRuns())
        try await waitUntil("the restored Mac stream is listening") { relay.currentEventHandler != nil }
        let receive = try XCTUnwrap(relay.currentEventHandler)
        try await receive(.ready)

        func frame(_ counter: UInt64) throws -> (id: String, event: NativeDeviceLinkEvent) {
            let id = UUID().uuidString.lowercased()
            let wire = try NativeDeviceLinkEnvelope.seal(.listProjects(requestId: "request-\(counter)"),
                counter: counter, timestamp: fixture.clock.now, material: fixture.material)
            return (id, .frame(id: id, linkID: linkID, frame: wire))
        }

        let held = try heldCounters.map(frame)
        let next = try frame(nextCounter)
        for row in held { try await receive(row.event) }
        XCTAssertEqual(try persistedReplyLink(storage, linkID: linkID)["receiveCounter"] as? NSNumber, 5)
        XCTAssertTrue(held.allSatisfy { !relay.didAcknowledge($0.id) })
        XCTAssertTrue(relay.sentFrames(for: linkID).isEmpty)
        XCTAssertNil(restored.statusMessage)

        expiry.continuation.yield(())
        try await waitUntil("the notice identifies a missing phone message") {
            restored.statusMessage == "A phone message may need to be sent again."
        }
        // The live stream sends a new request before it redelivers any held frame.
        try await receive(next.event)
        try await waitUntil("the next phone request has been answered") {
            let empty = try persistedReplyOutbox(storage, linkID: linkID).isEmpty
            return relay.didAcknowledge(next.id) && empty
        }

        XCTAssertTrue(held.allSatisfy { relay.didAcknowledge($0.id) })
        XCTAssertEqual(try persistedReplyLink(storage, linkID: linkID)["receiveCounter"] as? NSNumber,
                       NSNumber(value: nextCounter + 1))
        let expected = (heldCounters.sorted() + [nextCounter]).map {
            NativeDeviceLinkEnvelope.Opened.message(.projects(requestId: "request-\($0)",
                projects: [.init(id: "project-1", name: "Replies")]))
        }
        func responses() throws -> [NativeDeviceLinkEnvelope.Opened] {
            try relay.sentFrames(for: linkID).enumerated().map { index, row in
                try NativeDeviceLinkEnvelope.open(row.1, expectedCounter: firstOutboundCounter + UInt64(index),
                                                  now: fixture.clock.now, material: fixture.material)
            }
        }
        XCTAssertEqual(try responses(), expected)

        for row in held { try await receive(row.event) }
        try await receive(next.event)
        XCTAssertTrue(try persistedReplyOutbox(storage, linkID: linkID).isEmpty)
        XCTAssertEqual(try responses(), expected)
        XCTAssertEqual(relay.confirmCalls, 0)
    }

    private enum ReceiveRestartOrder {
        case retainedMarkers, newerFirst, inOrder, expires
    }

    private func checkReceiveFailureRestart(stopping: Bool, order: ReceiveRestartOrder) async throws {
        let suite = "fusion-test-receive-suppression-\(UUID())"
        let emptySuite = suite + "-empty"
        let suppression = try XCTUnwrap(UserDefaults(suiteName: suite))
        let emptySuppression = try XCTUnwrap(UserDefaults(suiteName: emptySuite))
        defer {
            suppression.removePersistentDomain(forName: suite)
            emptySuppression.removePersistentDomain(forName: emptySuite)
        }
        let storage = ReconnectMemoryStorage()
        let runID = "ordered-run"
        let fixture = try await makeReplies(chats: stopping ? [runID] : [], storage: storage,
                                            localSuppression: suppression)
        defer { fixture.host.disconnectFixture() }
        let linkID = fixture.linkID
        try await waitUntil("initial frames are saved and sent") {
            try persistedReplyOutbox(storage, linkID: linkID).isEmpty
        }
        let checkpoint = try XCTUnwrap(storage.load())
        let link = try persistedReplyLink(storage, linkID: linkID)
        let counter = try XCTUnwrap(link["receiveCounter"] as? NSNumber).uint64Value
        let firstOutboundCounter = try XCTUnwrap(link["sendCounter"] as? NSNumber).uint64Value
        let earlier: NativeDeviceLinkBody = stopping ? .stop(runId: runID) :
            .start(runId: runID, chatId: "restored-chat", projectId: "project-1",
                   mode: .askForApproval, prompt: "Keep this request")
        let earlierID = UUID().uuidString.lowercased()
        let earlierWire = try NativeDeviceLinkEnvelope.seal(earlier, counter: counter,
                                                             timestamp: fixture.clock.now, material: fixture.material)
        let earlierDelivery = NativeDeviceLinkEvent.frame(id: earlierID, linkID: linkID, frame: earlierWire)
        storage.failWrites = true
        fixture.relay.emit(earlierDelivery)
        try await waitUntil("the failed write stops the original receive stream") {
            !fixture.host.isEnabled && fixture.relay.currentEventHandler == nil
        }
        XCTAssertEqual(try storage.load(), checkpoint)
        XCTAssertFalse(fixture.relay.didAcknowledge(earlierID))
        XCTAssertEqual(fixture.host.statusMessage, "Secure storage could not be updated. Restart Fusion to reconnect.")
        XCTAssertTrue(suppression.bool(forKey: "deviceLink.suppressResume"))
        XCTAssertEqual(suppression.stringArray(forKey: "deviceLink.suppressedLinkDigests")?.count, 1)

        let restoredStorage = ReconnectMemoryStorage()
        try restoredStorage.save(checkpoint)
        let relay = ReconnectMockRelay(binding: fixture.relay.binding)
        relay.listedLinks = [linkID]
        let runs = ReplyRuns()
        let expiry = AsyncStream<Void>.makeStream()
        defer { expiry.continuation.finish() }
        let restored = NativeDeviceLinkHost(storage: restoredStorage,
            localSuppression: order == .retainedMarkers ? suppression : emptySuppression,
            now: { fixture.clock.now }, sleep: { duration in
                if order == .expires, duration == .seconds(30) {
                    for await _ in expiry.stream { return }
                    try Task.checkCancellation()
                } else {
                    try await Task.sleep(for: duration)
                }
            })
        defer { restored.disconnectFixture() }
        try startReplies(restored, relay: relay, runs: runs)
        await restored.refreshProjects()
        try await waitUntil("the replacement stream is listening") { relay.currentEventHandler != nil }
        let receive = try XCTUnwrap(relay.currentEventHandler)
        try await receive(.ready)

        let newerID = UUID().uuidString.lowercased()
        let requestID = UUID().uuidString.lowercased()
        let newerWire = try NativeDeviceLinkEnvelope.seal(.listProjects(requestId: requestID),
            counter: counter + 1, timestamp: fixture.clock.now, material: fixture.material)
        let newerDelivery = NativeDeviceLinkEvent.frame(id: newerID, linkID: linkID, frame: newerWire)
        if order == .inOrder {
            try await receive(earlierDelivery)
            try await receive(newerDelivery)
        } else {
            try await receive(newerDelivery)
            let held = try persistedReplyLink(restoredStorage, linkID: linkID)
            XCTAssertEqual(held["receiveCounter"] as? NSNumber, NSNumber(value: counter))
            XCTAssertFalse(relay.didAcknowledge(newerID))
            XCTAssertTrue(relay.sentFrames(for: linkID).isEmpty)
            if order == .expires {
                expiry.continuation.yield(())
                try await waitUntil("expiry answers and acknowledges the held request without a redelivery") {
                    restored.statusMessage == "A phone message may need to be sent again." &&
                        relay.didAcknowledge(newerID) && relay.sentFrames(for: linkID).count == 1
                }
                XCTAssertFalse(relay.didAcknowledge(earlierID))
                XCTAssertEqual(try persistedReplyLink(restoredStorage, linkID: linkID)["receiveCounter"] as? NSNumber,
                               NSNumber(value: counter + 2))
                let sent = try XCTUnwrap(relay.sentFrames(for: linkID).first)
                let reply = try NativeDeviceLinkEnvelope.open(sent.1, expectedCounter: firstOutboundCounter,
                                                               now: fixture.clock.now, material: fixture.material)
                XCTAssertEqual(reply, .message(.projects(requestId: requestID,
                    projects: [.init(id: "project-1", name: "Replies")])))
                XCTAssertTrue(runs.events.isEmpty)
                return
            }
            try await receive(earlierDelivery)
        }

        let saved = try persistedReplyLink(restoredStorage, linkID: linkID)
        let phone = try XCTUnwrap(restored.phones.first)
        XCTAssertEqual(phone.id, linkID)
        XCTAssertEqual(relay.confirmCalls, 0)
        if order == .retainedMarkers {
            XCTAssertEqual(saved["receiveCounter"] as? NSNumber, NSNumber(value: counter))
            XCTAssertEqual(saved["quarantineReason"] as? String, "storageUncertain")
            XCTAssertEqual(phone.connectionStatus, .needsPairing)
            XCTAssertEqual(phone.status, "Pairing needs repair")
            XCTAssertTrue(restored.canPairAgain(linkID))
            XCTAssertFalse(relay.didAcknowledge(earlierID))
            XCTAssertFalse(relay.didAcknowledge(newerID))
            XCTAssertTrue(relay.sentFrames(for: linkID).isEmpty)
            return
        }

        XCTAssertEqual(saved["receiveCounter"] as? NSNumber, NSNumber(value: counter + 2))
        XCTAssertEqual(phone.connectionStatus, .online)
        XCTAssertTrue(relay.didAcknowledge(newerID))
        XCTAssertTrue(relay.didAcknowledge(earlierID))
        try await waitUntil("both the original request and catalog request receive an outcome") {
            relay.sentFrames(for: linkID).count >= 2
        }
        let replies = try relay.sentFrames(for: linkID).enumerated().map { index, item in
            try NativeDeviceLinkEnvelope.open(item.1, expectedCounter: firstOutboundCounter + UInt64(index),
                                             now: fixture.clock.now, material: fixture.material)
        }
        let outcome: NativeDeviceLinkBody = stopping ? .finished(runId: runID, reason: .stopped) : .started(runId: runID)
        XCTAssertEqual(replies.count, 2)
        XCTAssertEqual(replies.filter { $0 == .message(outcome) }.count, 1)
        let catalog = NativeDeviceLinkBody.projects(requestId: requestID, projects: [.init(id: "project-1", name: "Replies")])
        XCTAssertEqual(replies.filter { $0 == .message(catalog) }.count, 1)
    }

    func testRetryableReceiveSaveResumesSameLinkAndProcessesEachRequestOnce() async throws {
        for stopping in [false, true] {
            try await checkRetryableReceiveSave(stopping: stopping, change: nil)
        }
    }

    func testRetryableReceiveSaveRefusesChangedOrDamagedAuthority() async throws {
        for change in ReceiveRecoveryChange.allCases {
            try await checkRetryableReceiveSave(stopping: false, change: change)
        }
    }

    private enum ReceiveRecoveryChange: CaseIterable {
        case staleOwner, unlinked, permission, revised, damaged
    }

    private func checkRetryableReceiveSave(stopping: Bool, change: ReceiveRecoveryChange?) async throws {
        let owner = LocalProfileID()
        let suite = "fusion-test-receive-retry-\(UUID())"
        let suppression = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { suppression.removePersistentDomain(forName: suite) }
        let storage = ReconnectMemoryStorage()
        let delay = AsyncStream<Void>.makeStream()
        defer { delay.continuation.finish() }
        let fixture = try await makeReplies(chats: stopping ? ["prior-run"] : [], storage: storage,
                                            localSuppression: suppression, owner: owner, storageRetryDelay: {
            for await _ in delay.stream { return }
            try Task.checkCancellation()
        })
        defer { fixture.host.disconnectFixture() }
        let relay = fixture.relay
        let host = fixture.host
        let linkID = fixture.linkID
        let confirmations = relay.confirmCalls
        try await waitUntil("the initial outbox is empty") {
            try persistedReplyOutbox(storage, linkID: linkID).isEmpty
        }
        let previousReplies = try fixture.opened()
        XCTAssertEqual(previousReplies, stopping ? [.started(runId: "prior-run")] : [])
        let checkpoint = try XCTUnwrap(storage.load())
        let before = try persistedReplyLink(storage, linkID: linkID)
        let counter = try XCTUnwrap(before["receiveCounter"] as? NSNumber).uint64Value
        let earlier: NativeDeviceLinkBody = stopping ? .stop(runId: "prior-run") :
            .start(runId: "retry-run", chatId: "retry-chat", projectId: "project-1",
                   mode: .askForApproval, prompt: "Retry this request once")
        func delivery(_ body: NativeDeviceLinkBody, at position: UInt64) throws -> (String, NativeDeviceLinkEvent) {
            let id = UUID().uuidString.lowercased()
            let wire = try NativeDeviceLinkEnvelope.seal(body, counter: position,
                                                        timestamp: fixture.clock.now, material: fixture.material)
            return (id, .frame(id: id, linkID: linkID, frame: wire))
        }
        let (earlierID, earlierFrame) = try delivery(earlier, at: counter)
        let requestID = UUID().uuidString.lowercased()
        let (newerID, newerFrame) = try delivery(.listProjects(requestId: requestID), at: counter + 1)

        storage.retryableWriteFailure = true
        relay.emit(earlierFrame)
        try await waitUntil("the failed receive closes the reader") {
            !host.isEnabled && relay.currentEventHandler == nil
        }
        XCTAssertEqual(try storage.load(), checkpoint)
        XCTAssertFalse(relay.didAcknowledge(earlierID))
        let pending = "Secure storage is temporarily unavailable. Reconnecting linked phones…"
        XCTAssertEqual(host.statusMessage, pending)
        guard host.statusMessage == pending else { return }
        storage.retryableWriteFailure = false

        var replacement = checkpoint
        switch change {
        case .staleOwner:
            let metadata = NativeAccountMetadataStore(rootURL: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true))
            let connection = NativeConnectionStore(metadata: metadata)
            host.bind(connection: connection, profileID: LocalProfileID(), projects: { [] },
                      start: { _, _ in throw NativePhoneRunAdmissionError(.deviceOff) })
        case .unlinked:
            relay.listedLinks = []
        case .permission:
            relay.linksError = .http(status: 403, code: .accessDenied)
        case .revised:
            var state = try XCTUnwrap(JSONSerialization.jsonObject(with: checkpoint) as? [String: Any])
            state["projects"] = []
            replacement = try JSONSerialization.data(withJSONObject: state)
            // A valid record with a different project list must be left byte for byte as stored.
            try storage.save(replacement)
        case .damaged:
            replacement = Data("damaged protected record".utf8)
            try storage.save(replacement)
        case nil: break
        }
        delay.continuation.yield(())

        if change != nil {
            try await waitUntil("recovery remains blocked") { host.statusMessage != pending }
            XCTAssertFalse(host.isEnabled)
            XCTAssertNil(relay.currentEventHandler)
            XCTAssertFalse(relay.didAcknowledge(earlierID))
            XCTAssertFalse(relay.didAcknowledge(newerID))
            XCTAssertEqual(try storage.load(), replacement)
            XCTAssertEqual(try fixture.opened(), previousReplies)
            XCTAssertEqual(relay.confirmCalls, confirmations)
            return
        }

        try await waitUntil("the same relay listener opens again") {
            host.isEnabled && relay.currentEventHandler != nil
        }
        let receive = try XCTUnwrap(relay.currentEventHandler)
        try await receive(.ready)
        XCTAssertEqual(host.phones.first?.id, linkID)
        XCTAssertEqual(host.phones.first?.connectionStatus, .online)
        XCTAssertEqual(relay.confirmCalls, confirmations)
        try await receive(newerFrame)
        try await receive(newerFrame)
        XCTAssertFalse(relay.didAcknowledge(newerID))
        XCTAssertEqual(try persistedReplyLink(storage, linkID: linkID)["receiveCounter"] as? NSNumber,
                       NSNumber(value: counter))
        try await receive(earlierFrame)
        try await receive(earlierFrame)
        try await receive(newerFrame)
        XCTAssertTrue(relay.didAcknowledge(earlierID))
        XCTAssertTrue(relay.didAcknowledge(newerID))
        XCTAssertEqual(try persistedReplyLink(storage, linkID: linkID)["receiveCounter"] as? NSNumber,
                       NSNumber(value: counter + 2))
        XCTAssertFalse(suppression.bool(forKey: "deviceLink.suppressResume"))
        XCTAssertTrue(suppression.stringArray(forKey: "deviceLink.suppressedLinkDigests")?.isEmpty == true)
        try await waitUntil("Start or Stop and catalog outcomes have left the queue") {
            relay.sentFrames(for: linkID).count >= previousReplies.count + 2
        }
        let outcome: NativeDeviceLinkBody = stopping ?
            .finished(runId: "prior-run", reason: .stopped) : .started(runId: "retry-run")
        let transcript = try fixture.opened()
        XCTAssertEqual(Array(transcript.prefix(previousReplies.count)), previousReplies)
        let replies = transcript.dropFirst(previousReplies.count)
        XCTAssertEqual(replies.count, 2)
        XCTAssertEqual(replies.filter { $0 == outcome }.count, 1)
        let catalog = NativeDeviceLinkBody.projects(requestId: requestID, projects: [.init(id: "project-1", name: "Replies")])
        XCTAssertEqual(replies.filter { $0 == catalog }.count, 1)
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
        /// This wait does not end by itself during the test.
        var heldWait: Duration?
        var moved: ((Int64) -> Void)?
        init(now: Int64) { self.now = now }
        func sleep(_ duration: Duration) async throws {
            if advances, duration <= .seconds(30) {
                try await Task.sleep(for: .milliseconds(5))
                now += Int64(duration / .milliseconds(1))
                moved?(now)
                return
            }
            if presenceStaysUnreported, duration == .seconds(20) { return try await Task.sleep(for: .seconds(60)) }
            if duration == .milliseconds(1_600) { return try await Task.sleep(for: .milliseconds(10)) }
            if duration > .seconds(30) { return try await Task.sleep(for: .seconds(60)) }
            waits.append(duration)
            try await Task.sleep(for: duration == heldWait ? .seconds(60) : .milliseconds(5))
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
        /// The Mac sends the same frame again when the connection ends before it learns that the relay
        /// took it. The phone skips that exact repeat by its receipt, so only a direct repeat is skipped here.
        func opened() throws -> [NativeDeviceLinkBody] {
            try distinctFrames().enumerated().map { index, frame in
                guard case .message(let body) = try NativeDeviceLinkEnvelope.open(
                    frame, expectedCounter: UInt64(index + 1), now: clock.now, material: material) else {
                    throw NativeDeviceLinkWireError.invalidEnvelope
                }
                return body
            }
        }

        func distinctFrames() -> [String] {
            relay.sentFrames(for: linkID).reduce(into: []) { if $0.last != $1.1 { $0.append($1.1) } }
        }

        var exactRepeats: Int { relay.sentFrames(for: linkID).count - distinctFrames().count }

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

    private func startReplies(_ host: NativeDeviceLinkHost, relay: ReconnectMockRelay, runs: ReplyRuns,
                              owner: LocalProfileID? = nil) throws {
        try host.useFixture(relay: relay, sharingOwner: owner, projects: {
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
                             localSuppression: UserDefaults? = nil,
                             owner: LocalProfileID? = nil,
                             storageRetryDelay: (() async throws -> Void)? = nil,
                             observeSleep: ((Duration) -> Void)? = nil) async throws -> Replies {
        let binding = try makeBinding(), clock = ReplyClock(now: now), runs = ReplyRuns()
        let relay = ReconnectMockRelay(binding: binding)
        let host = NativeDeviceLinkHost(storage: storage, localSuppression: localSuppression,
                                        now: { clock.now }, sleep: { duration in
            observeSleep?(duration)
            if duration == .seconds(1), let storageRetryDelay {
                try await storageRetryDelay()
            } else {
                try await clock.sleep(duration)
            }
        }, unitRandom: { 0.5 })
        try startReplies(host, relay: relay, runs: runs, owner: owner)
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

    // MARK: - The library list

    func testTheListIsOfferedAnsweredAndFollowsChanges() async throws {
        let f = try await makeLibrary()
        defer { f.host.disconnectFixture() }
        let phone = f.phones[0]
        let page = try await f.open(phone)
        XCTAssertEqual(try phone.received().compactMap { body -> [String]? in
            if case .catalogOffer(_, _, let features) = body { return features }; return nil
        }, [["models", "catalog"]])
        XCTAssertEqual(Set(page.projects.map(\.legacyProjectID)), Set([f.library.id(0), f.library.id(1)]))
        XCTAssertEqual(Set(page.chats.map(\.title)), ["First", "Second"])
        XCTAssertTrue(f.library.asked.allSatisfy { $0 == [f.library.id(0), f.library.id(1)] }, "Only shared folders are read")

        let same = UUID().uuidString.lowercased()
        phone.send(.catalog(.list(requestID: same, known: page.version, page: 0)))
        try await waitUntil("the short answer") { try phone.catalog().contains(.same(requestID: same, version: page.version)) }

        f.library.rename(0, "Renamed")
        f.host.libraryMayHaveChanged()
        try await waitUntil("the first change") { try phone.changes().count == 1 }
        let first = try XCTUnwrap(phone.changes().first)
        XCTAssertEqual(first.from, page.version.revision)
        XCTAssertEqual(first.chats.map(\.title), ["Renamed"])

        // Two more changes within 30 seconds come together, after that time.
        f.library.rename(0, "Twice")
        f.host.libraryMayHaveChanged()
        f.library.rename(1, "Also")
        f.host.libraryMayHaveChanged()
        try await settle()
        XCTAssertEqual(try phone.changes().count, 1)
        f.clock.now += 30_000
        try await waitUntil("the second change") { try phone.changes().count == 2 }
        XCTAssertEqual(try phone.changes().last?.from, first.revision)
        XCTAssertEqual(Set(try XCTUnwrap(phone.changes().last).chats.map(\.title)), ["Twice", "Also"])

        phone.send(.catalog(.stop))
        try await settle()
        f.library.rename(0, "After closing")
        f.host.libraryMayHaveChanged()
        f.clock.now += 30_000
        try await settle()
        XCTAssertEqual(try phone.changes().count, 2)
    }

    func testSharedProjectRenameWithSameGrantRefreshesOpenCatalog() async throws {
        let f = try await makeLibrary()
        defer { f.host.disconnectFixture() }
        let phone = f.phones[0]
        let original = try await f.open(phone)
        let grantID = f.library.id(0)
        let project = try XCTUnwrap(original.projects.first { $0.legacyProjectID == grantID })

        // WorkspaceRootView calls this refresh when a remembered grant's revision changes.
        try f.library.renameProject(0, "Renamed project")
        await f.host.refreshProjects()

        XCTAssertEqual(f.library.id(0), grantID)
        XCTAssertTrue(f.host.sharedProjectNames?.contains("Renamed project") == true)
        try await waitUntil("the renamed project in the open catalog") { try phone.changes().count == 1 }
        let change = try XCTUnwrap(phone.changes().first)
        let renamed = try XCTUnwrap(change.projects.first)
        XCTAssertEqual(change.projects.count, 1)
        XCTAssertEqual(renamed.projectID, project.projectID)
        XCTAssertEqual(renamed.legacyProjectID, grantID)
        XCTAssertEqual(renamed.name, "Renamed project")
        XCTAssertTrue(change.removedProjects.isEmpty)
        XCTAssertTrue(change.chats.isEmpty)
        XCTAssertTrue(change.removedChats.isEmpty)
    }

    func testWatchLibraryPublishesChatRenameAndArchive() async throws {
        // Not the usual temporary folder: /var is a link, and the chat library follows no links.
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-catalog-observation-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: ListCostProfile(owner: owner),
                                               storage: NativeChatFolderThreadStorage(rootURL: root, owner: owner))
        await library.load()
        XCTAssertEqual(library.state, .ready)
        let f = try await makeLibrary(chatLibrary: library)
        defer { f.host.disconnectFixture() }

        let project = try XCTUnwrap(f.library.projects.first)
        let empty = try await library.createThread(project: project.reference)
        let saved = try await library.rename(threadID: empty.id, expectedRevision: empty.revision, title: "Saved chat")
        let threadID = saved.id.uuidString.lowercased()
        let phone = f.phones[0]
        let page = try await f.open(phone)
        XCTAssertEqual(page.chats.first { $0.threadID == threadID }?.title, "Saved chat")

        let router = NativeSettingsWorkspaceRouter(activateForNotification: {})
        let watcher = NativeDeviceLinkAppBinding()
        watcher.watchLibrary(library, host: f.host, router: router)
        defer { watcher.watchLibrary(nil, host: f.host, router: router) }

        let renamed = try await library.rename(threadID: saved.id, expectedRevision: saved.revision, title: "Updated chat")
        try await waitUntil("the observed rename") { try phone.changes().count == 1 }
        let rename = try XCTUnwrap(phone.changes().first)
        XCTAssertEqual(rename.chats.map(\.threadID), [threadID])
        XCTAssertEqual(rename.chats.map(\.title), ["Updated chat"])

        f.clock.now += NativeLinkedLibraryFeed.changeInterval
        try await library.setListFlag(threadID: renamed.id, revision: renamed.revision, flag: .archived, value: true)
        try await waitUntil("the observed archive") { try phone.changes().count == 2 }
        let archive = try XCTUnwrap(phone.changes().last)
        XCTAssertEqual(archive.removedChats, [threadID])
        XCTAssertTrue(archive.chats.isEmpty)
    }

    func testClosedCatalogStillReceivesImmediateUnshare() async throws {
        let f = try await makeLibrary()
        defer { f.host.disconnectFixture() }
        let phone = f.phones[0]
        let page = try await f.open(phone)
        let project = try XCTUnwrap(page.projects.first { $0.legacyProjectID == f.library.id(1) })

        phone.send(.catalog(.stop))
        let barrier = "catalog-v1_" + UUID().uuidString.lowercased()
        phone.send(.listProjects(requestId: barrier))
        try await waitUntil("the request after closing is answered") {
            try phone.received().contains {
                if case .catalogOffer(let request, _, _) = $0 { return request == barrier }
                return false
            }
        }

        f.library.rename(0, "Closed sidebar title")
        f.host.libraryMayHaveChanged()
        f.host.setProjectAllowed(f.library.id(1), allowed: false)
        try await waitUntil("the removal with the catalog closed") { try phone.changes().count == 1 }
        let removal = try XCTUnwrap(phone.changes().first)
        XCTAssertEqual(removal.from, page.version.revision)
        XCTAssertEqual(removal.removedProjects, [project.projectID])
        XCTAssertEqual(removal.removedChats, [f.library.thread(1)])
        XCTAssertTrue(removal.chats.isEmpty)

        f.clock.now += NativeLinkedLibraryFeed.changeInterval
        f.host.libraryMayHaveChanged()
        try await settle()
        XCTAssertEqual(try phone.changes(), [removal])
    }

    func testAMacThatMayNotShowItsChatsOffersNoList() async throws {
        let f = try await makeLibrary()
        defer { f.host.disconnectFixture() }
        f.library.ready = false
        let phone = f.phones[0]
        phone.askForProjects("catalog-v1_")
        try await waitUntil("the answer without a list") {
            try phone.received().contains { if case .catalogOffer(_, let projects, ["models"]) = $0 { projects.count == 2 } else { false } }
        }
        phone.send(.catalog(.list(requestID: "a", known: nil, page: 0)))
        phone.send(.catalog(.chats(requestID: "b", projectID: nil, before: nil)))
        try await waitUntil("two refusals") {
            try phone.catalog() == [.refused(requestID: "a", .notReady), .refused(requestID: "b", .notReady)]
        }
        XCTAssertTrue(f.library.asked.isEmpty)
        f.library.ready = true
        f.library.unreadable = true
        phone.askForProjects("catalog-v1_")
        phone.send(.catalog(.list(requestID: "c", known: nil, page: 0)))
        try await waitUntil("a refusal when the chats cannot be read") {
            try phone.catalog().last == .refused(requestID: "c", .notReady)
        }
    }

    func testTheListWaitsUntilTheNoteWasSeen() async throws {
        let f = try await makeLibrary(explained: false)
        defer { f.host.disconnectFixture() }
        let phone = f.phones[0]
        XCTAssertTrue(f.host.showsLibraryNote)
        f.host.pairingTextWasSeen(offerID: phone.linkID)
        XCTAssertFalse(f.library.explained, "The pairing is over")
        phone.askForProjects("catalog-v1_")
        try await waitUntil("the answer without a list") {
            try phone.received().contains { if case .catalogOffer(_, _, ["models"]) = $0 { true } else { false } }
        }
        XCTAssertTrue(f.library.asked.isEmpty)

        f.host.libraryNoteWasSeen()
        XCTAssertTrue(f.library.explained)
        await f.host.refreshProjects()
        XCTAssertTrue(f.host.showsLibraryNote, "It stays until it is closed")
        _ = try await f.open(phone)
        f.host.dismissLibraryNote()
        await f.host.refreshProjects()
        XCTAssertFalse(f.host.showsLibraryNote)
    }

    func testPairingUnderTheTextOpensTheListWithoutTheNote() async throws {
        let offerID = NativeDeviceLinkCrypto.base64url(Data(repeating: 0x37, count: 24))
        var explanationCount = 0
        let f = try await makeLibrary(explained: false, showsText: true) { storage in
            explanationCount += 1
            XCTAssertEqual(try self.savedPairing(offerID, in: storage)["confirmed"] as? Bool, true)
        }
        defer { f.host.disconnectFixture() }
        XCTAssertTrue(f.library.explained)
        XCTAssertFalse(f.host.showsLibraryNote)
        XCTAssertEqual(explanationCount, 1)
        XCTAssertEqual(f.host.sharedProjectNames, ["Project 0", "Project 1"])
        _ = try await f.open(f.phones[0])
    }

    func testFailedPairingSaveDoesNotRecordSeenPairingText() async throws {
        let f = try await makeLibrary(phones: 0, explained: false)
        defer { f.host.disconnectFixture() }

        let (offerID, _) = try await submitPairQR(host: f.host, relay: f.relay, binding: f.relay.binding,
                                                  showsText: true)
        XCTAssertEqual(try savedPairing(offerID, in: f.storage)["confirmed"] as? Bool, false)
        XCTAssertFalse(f.library.explained)
        f.storage.failWrites = true
        let delivery = UUID().uuidString.lowercased()
        f.relay.emit(.linked(id: delivery, linkID: offerID))
        try await waitUntil("the confirmation save failed") { !f.host.isEnabled }
        XCTAssertFalse(f.library.explained)
        XCTAssertTrue(f.host.phones.isEmpty)
        XCTAssertFalse(f.relay.didAcknowledge(delivery))
        XCTAssertEqual(try savedPairing(offerID, in: f.storage)["confirmed"] as? Bool, false)
    }

    private func savedPairing(_ id: String, in storage: ReconnectMemoryStorage) throws -> [String: Any] {
        let data = try XCTUnwrap(storage.load())
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let links = try XCTUnwrap(record["links"] as? [String: [String: Any]])
        return try XCTUnwrap(links[id])
    }

    /// A measurement, not a check: processor time of this process while one long reply runs in real time.
    func testMeasureTheListDuringALongReply() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_MEASURE_LINKED_LIST"] == "1" else {
            throw XCTSkip("Opt-in measurement of about five minutes")
        }
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-list-cost-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let fixture = try LibraryState(), owner = fixture.profile, project = try XCTUnwrap(fixture.projects.first)
        let store = NativeChatFolderStore(rootURL: root, ownerID: owner)
        for index in 0..<NativeChatSyncLimits.maxChats {
            var head = NativeChatFolderMetadata(ownerID: owner, title: "Fixture \(index)",
                                                createdAtMilliseconds: Int64(index + 1), project: project.reference)
            head.madeElsewhere = false
            _ = try await store.create(metadata: head)
        }
        let library = NativeChatLibraryService(ownerID: owner, profile: ListCostProfile(owner: owner),
                                               storage: NativeChatFolderThreadStorage(rootURL: root, owner: owner))
        await library.load()
        let router = NativeSettingsWorkspaceRouter(activateForNotification: {})
        var reads = 0
        let binding = try makeBinding(), relay = ReconnectMockRelay(binding: binding)
        let clock = ReplyClock(now: Int64(Date().timeIntervalSince1970 * 1_000))
        let host = NativeDeviceLinkHost(storage: ReconnectMemoryStorage())
        try host.useFixture(relay: relay, projects: { [.init(id: fixture.id(0), name: "Project 0", isAllowed: true)] },
                            library: .init(isReady: { true }, load: { _ in
            reads += 1
            guard let heads = await library.linkedLibraryHeads() else { return nil }
            return .init(profile: owner, projects: [project], chatHeads: heads,
                         activityByThreadID: router.linkedLibraryActivity(library))
        }), start: { _, _ in throw NativePhoneRunAdmissionError(.deviceOff) })
        defer { host.disconnectFixture() }
        await host.refreshProjects()
        host.setProjectAllowed(fixture.id(0), allowed: true)
        relay.emit(.ready)
        let (linkID, material) = try await pairQR(host: host, relay: relay, binding: binding, at: clock.now)
        let phone = LibraryPhone(relay: relay, clock: clock, linkID: linkID, material: material)
        let watcher = NativeDeviceLinkAppBinding()
        watcher.watchLibrary(library, host: host, router: router)

        let runtime = ListCostRuntime()
        let workspace = WorkspaceStore(makeChatRuntime: { runtime },
            chatProvider: .init(kind: .ollama, providerId: "ollama", modelId: "synthetic", baseUrl: "http://127.0.0.1:3410"))
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        let thread = try await library.createThread()
        workspace.selectChat(threadID: thread.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: workspace.layout.focusedPaneID))
        try await waitUntil("the chat") { chat.folderThreadIsHydrated }
        chat.draft = "Write a long synthetic reply."
        workspace.sendFocusedChat()
        try await waitUntil("the reply") { !chat.streamingResponse.isEmpty }

        // Open and closed alternate, so that the growing reply weighs the same on both.
        for open in [false, true, true, false] {
            clock.now = Int64(Date().timeIntervalSince1970 * 1_000)
            if open {
                phone.askForProjects("catalog-v1_")
                phone.send(.catalog(.list(requestID: UUID().uuidString.lowercased(), known: nil, page: 0)))
            } else { phone.send(.catalog(.stop)) }
            try await Task.sleep(for: .seconds(1))
            let readsBefore = reads, changes = try phone.changes().count, length = chat.streamingResponse.utf8.count
            let start = ContinuousClock.now, before = Self.processorSeconds()
            try await Task.sleep(for: .seconds(65))
            let used = Self.processorSeconds() - before, wall = start.duration(to: .now) / .seconds(1)
            clock.now = Int64(Date().timeIntervalSince1970 * 1_000)
            print("LISTCOST \(open ? "open" : "closed"): \(String(format: "%.2f", used)) s of processor time in",
                  "\(String(format: "%.1f", wall)) s; list read \(reads - readsBefore) times;",
                  "\(try phone.changes().count - changes) changes sent; reply grew by \(chat.streamingResponse.utf8.count - length) bytes")
            XCTAssertTrue(chat.isRunning)
        }
        // One reading of the whole list, without the reply's own work.
        await runtime.finish()
        try await waitUntil("the end of the reply") { !chat.isRunning }
        let ids = try NativeLinkedLibraryIDs(installIdentity: Data(repeating: 7, count: 32))
        let before = Self.processorSeconds()
        for _ in 0..<20 {
            let heads = await library.linkedLibraryHeads()
            _ = NativeLinkedLibraryCatalog.build(ids: ids, profile: owner, currentProjects: [project],
                sharedProjectIDs: [fixture.id(0)], chatHeads: try XCTUnwrap(heads),
                activityByThreadID: router.linkedLibraryActivity(library))
        }
        print("LISTCOST one reading: \(String(format: "%.1f", (Self.processorSeconds() - before) * 50)) ms; \(library.threads.count) chats")
        _ = await workspace.finishNativeClose()?.value
    }

    private static func processorSeconds() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return .nan }
        return [usage.ru_utime, usage.ru_stime].reduce(0) { $0 + Double($1.tv_sec) + Double($1.tv_usec) / 1_000_000 }
    }

    func testAnOlderDeviceNeverGetsANewMessage() async throws {
        let f = try await makeLibrary(phones: 2)
        defer { f.host.disconnectFixture() }
        let new = f.phones[0], old = f.phones[1]
        _ = try await f.open(new)
        old.askForProjects("models-v1_")
        old.askForProjects("")
        old.start("old", project: f.library.id(1))
        try await waitUntil("the old phone runs a chat") { try old.received().contains(.started(runId: "old")) }
        f.library.runs.finish("old")
        f.library.failure = .init(.chatUnavailable)
        old.start("refused", project: f.library.id(1))
        try await waitUntil("a code that it knows") {
            try old.received().contains(.error(runId: "refused", code: .projectUnavailable))
        }
        f.library.rename(0, "Renamed")
        f.host.libraryMayHaveChanged()
        try await waitUntil("the new phone hears of it") { try !new.changes().isEmpty }
        f.host.setProjectAllowed(f.library.id(0), allowed: false)
        try await waitUntil("the new phone hears of the removal") { try new.changes().last?.removedProjects.count == 1 }
        f.clock.now += 40_000
        old.askForProjects("models-v1_")
        try await settle()
        for body in try old.received() {
            switch body {
            case .catalog, .catalogOffer, .error(_, .chatUnavailable): XCTFail("The old phone cannot read \(body)")
            default: break
            }
        }
    }

    func testOnlyAnOlderAppsRequestEndsTheChanges() async throws {
        let f = try await makeLibrary()
        defer { f.host.disconnectFixture() }
        let phone = f.phones[0]
        _ = try await f.open(phone)
        // iPhone 28 also sends a plain request, and so does a newer one for a Stop.
        phone.askForProjects("")
        try await settle()
        f.library.rename(0, "Still told")
        f.host.libraryMayHaveChanged()
        try await waitUntil("a plain request changes nothing") { try phone.changes().count == 1 }

        phone.askForProjects("models-v1_")
        try await settle()
        f.library.rename(0, "Not told")
        f.host.libraryMayHaveChanged()
        f.host.setProjectAllowed(f.library.id(0), allowed: false)
        f.clock.now += 30_000
        try await settle()
        XCTAssertEqual(try phone.changes().count, 1)
    }

    func testNoChangeIsSentWhileAReplyRuns() async throws {
        let f = try await makeLibrary()
        defer { f.host.disconnectFixture() }
        let phone = f.phones[0]
        _ = try await f.open(phone)
        phone.start("a", project: f.library.id(0))
        try await waitUntil("the run started") { try phone.received().contains(.started(runId: "a")) }
        f.library.rename(1, "Renamed")
        f.host.libraryMayHaveChanged()
        try await settle()
        XCTAssertEqual(try phone.changes(), [])
        // A removal does not wait.
        f.host.setProjectAllowed(f.library.id(1), allowed: false)
        try await waitUntil("the removal") { try phone.changes().count == 1 }
        XCTAssertEqual(try phone.changes().first?.removedProjects.count, 1)
        XCTAssertFalse(try phone.received().contains(.finished(runId: "a", reason: .complete)))
        f.library.rename(0, "New title")
        f.host.libraryMayHaveChanged()
        f.library.runs.finish("a")
        f.clock.now += 30_000
        try await waitUntil("the change after the reply") { try phone.changes().last?.chats.map(\.title) == ["New title"] }
        let all = try phone.received()
        let end = try XCTUnwrap(all.firstIndex(of: .finished(runId: "a", reason: .complete)))
        XCTAssertGreaterThan(try XCTUnwrap(all.lastIndex { if case .catalog(.changed) = $0 { true } else { false } }), end)
    }

    func testAnUnsharedProjectLeavesAtOnceAndUntilItIsConfirmed() async throws {
        let f = try await makeLibrary()
        defer { f.host.disconnectFixture() }
        let phone = f.phones[0]
        let page = try await f.open(phone)
        let gone = try XCTUnwrap(page.projects.first { $0.legacyProjectID == f.library.id(1) })
        f.host.setProjectAllowed(f.library.id(1), allowed: false)
        try await waitUntil("the removal") { try phone.changes().count == 1 }
        let removal = try XCTUnwrap(phone.changes().first)
        XCTAssertEqual(removal.from, page.version.revision)
        XCTAssertEqual(removal.removedProjects, [gone.projectID])
        XCTAssertEqual(removal.removedChats, [f.library.thread(1)])

        phone.send(.catalog(.chats(requestID: "chats", projectID: gone.projectID, before: nil)))
        phone.start("late", project: f.library.id(1), thread: f.library.thread(1))
        try await waitUntil("both are refused") {
            try phone.catalog().contains(.refused(requestID: "chats", .projectUnavailable)) &&
                phone.received().contains(.error(runId: "late", code: .projectUnavailable))
        }
        XCTAssertTrue(f.library.requests.isEmpty)

        // The phone did not confirm it. Its next message brings the removal again.
        f.clock.now += 30_000
        phone.askForProjects("catalog-v1_")
        try await waitUntil("the removal again") { try phone.changes().count == 2 }
        let again = try XCTUnwrap(phone.changes().last)
        XCTAssertEqual(again.removedProjects, [gone.projectID])
        phone.send(.catalog(.list(requestID: "confirm", known: .init(epoch: again.epoch, revision: again.revision), page: 0)))
        try await waitUntil("the confirmation") { try phone.catalog().last == .same(
            requestID: "confirm", version: .init(epoch: again.epoch, revision: again.revision)) }
        f.clock.now += 30_000
        phone.askForProjects("catalog-v1_")
        try await settle()
        XCTAssertEqual(try phone.changes().count, 2)
    }

    func testAProjectUnsharedWhileTheListIsReadIsNotInIt() async throws {
        let f = try await makeLibrary()
        defer { f.host.disconnectFixture() }
        let phone = f.phones[0]
        f.library.duringLoad = { f.host.setProjectAllowed(f.library.id(1), allowed: false) }
        let page = try await f.open(phone)
        XCTAssertEqual(page.projects.map(\.legacyProjectID), [f.library.id(0)])
        XCTAssertEqual(page.chats.map(\.threadID), [f.library.thread(0)])
    }

    func testAnUnsentListIsTakenBackWhenAProjectIsUnshared() async throws {
        let f = try await makeLibrary()
        defer { f.relay.holdSends = false; f.host.disconnectFixture() }
        let phone = f.phones[0]
        let page = try await f.open(phone)
        let shared = try XCTUnwrap(page.projects.first { $0.legacyProjectID == f.library.id(0) }).projectID
        let gone = try XCTUnwrap(page.projects.first { $0.legacyProjectID == f.library.id(1) }).projectID
        f.relay.holdSends = true
        // The first one may have left already. The others have not.
        phone.send(.catalog(.chats(requestID: "sent", projectID: shared, before: nil)))
        try await waitUntil("one message is on its way") { f.relay.waitingSends == 1 }
        phone.askForProjects("catalog-v1_")
        phone.send(.catalog(.chats(requestID: "chats", projectID: gone, before: nil)))
        phone.send(.catalog(.list(requestID: "list", known: nil, page: 0)))
        try await waitUntil("four messages wait") { try persistedReplyOutbox(f.storage, linkID: phone.linkID).count == 4 }
        f.host.setProjectAllowed(f.library.id(1), allowed: false)
        f.relay.holdSends = false
        try await waitUntil("the removal arrives") { try phone.changes().last?.removedProjects == [gone] }
        let answers = try phone.catalog()
        XCTAssertTrue(answers.contains(.refused(requestID: "chats", .notReady)))
        XCTAssertTrue(answers.contains(.refused(requestID: "list", .notReady)))
        guard case .catalogOffer(_, let offered, _)? = try phone.received().last(where: {
            if case .catalogOffer = $0 { true } else { false }
        }) else { return XCTFail("No offer") }
        XCTAssertEqual(offered.map(\.id), [f.library.id(0)])
    }

    func testAStartThatNamesAChatUsesItAndTheModeOfTheMessage() async throws {
        let f = try await makeLibrary(phones: 2)
        defer { f.host.disconnectFixture() }
        let phone = f.phones[0], other = f.phones[1]
        _ = try await f.open(phone)
        phone.start("too-much", project: f.library.id(0), thread: f.library.thread(0), mode: .fullAccessV2)
        try await waitUntil("the Mac's present limit counts") {
            try phone.received().contains(.error(runId: "too-much", code: .approvalModeForbidden))
        }
        XCTAssertTrue(f.library.requests.isEmpty)
        f.host.setCeiling(.fullAccessV2)
        for (id, mode) in [("ask", NativeDeviceLinkMode.askForApproval), ("full", .fullAccessV2)] {
            phone.start(id, project: f.library.id(0), thread: f.library.thread(0), mode: mode)
            try await waitUntil("run \(id)") { try phone.received().contains(.started(runId: id)) }
            let request = try XCTUnwrap(f.library.requests.last)
            XCTAssertEqual(request.mode, mode)
            XCTAssertEqual(request.threadID?.uuidString.lowercased(), f.library.thread(0))
            XCTAssertTrue(request.namesChat)
            XCTAssertNil(request.modelID)
            f.library.runs.finish(id)
            try await waitUntil("the end of \(id)") { try phone.received().contains(.finished(runId: id, reason: .complete)) }
        }

        // The latest chat ID of this phone counts. The other phone never sees it.
        let linked1 = try await f.linkedChatID(phone, thread: 0)
        XCTAssertEqual(linked1, "chat-full")
        let otherPage = try await f.open(other)
        XCTAssertTrue(otherPage.chats.allSatisfy { $0.linkedChatID == nil })
        other.start("mine", project: f.library.id(0), thread: f.library.thread(0))
        try await waitUntil("the other phone's run") { try other.received().contains(.started(runId: "mine")) }
        f.library.runs.finish("mine")
        let linked2 = try await f.linkedChatID(other, thread: 0)
        XCTAssertEqual(linked2, "chat-mine")
        let linked3 = try await f.linkedChatID(phone, thread: 0)
        XCTAssertEqual(linked3, "chat-full")
    }

    func testARefusedChatKeepsNothingAndNamesTheReason() async throws {
        let f = try await makeLibrary()
        defer { f.host.disconnectFixture() }
        let phone = f.phones[0]
        _ = try await f.open(phone)
        for code in [NativeDeviceLinkBody.ErrorCode.chatUnavailable, .modelUnavailable, .runBusy] {
            f.library.failure = .init(code)
            phone.start(code.rawValue, project: f.library.id(0), thread: f.library.thread(0))
            try await waitUntil("\(code)") { try phone.received().contains(.error(runId: code.rawValue, code: code)) }
        }
        let linked = try await f.linkedChatID(phone, thread: 0)
        XCTAssertNil(linked)
    }

    func testPairAgainKeepsTheChatIDs() async throws {
        let f = try await makeLibrary()
        defer { f.host.disconnectFixture() }
        let phone = f.phones[0]
        _ = try await f.open(phone)
        phone.start("a", project: f.library.id(0), thread: f.library.thread(0))
        try await waitUntil("the run started") { try phone.received().contains(.started(runId: "a")) }
        f.library.runs.finish("a")
        try await waitUntil("the run finished") {
            try phone.received().contains(.finished(runId: "a", reason: .complete))
        }

        f.relay.emit(.presence(linkID: phone.linkID, connected: false))
        try await waitUntil("the peer presence is offline") { f.host.peerPresence(for: phone.linkID) == .offline }
        f.clock.now += 86_401_000
        XCTAssertFalse(f.host.canPairAgain(phone.linkID), "Peer presence alone does not make the link replaceable")

        f.relay.dropActiveStream(with: NativeDeviceLinkRelayError.streamInterrupted)
        try await waitUntil("the phone is offline") {
            f.host.phones.contains { $0.id == phone.linkID && $0.connectionStatus == .offline }
        }
        XCTAssertTrue(f.host.canPairAgain(phone.linkID))
        let (linkID, material) = try await pairQR(host: f.host, relay: f.relay, binding: f.relay.binding, offerByte: 0x40,
                                                  replacing: phone.linkID, at: f.clock.now) {
            f.relay.emit(.ready)
        }
        XCTAssertEqual(f.host.phones.map(\.id), [linkID])
        let again = LibraryPhone(relay: f.relay, clock: f.clock, linkID: linkID, material: material)
        let page = try await f.open(again)
        XCTAssertEqual(page.chats.first { $0.threadID == f.library.thread(0) }?.linkedChatID, "chat-a")
    }

    func testPresenceDecidesWhetherChangesAreSent() async throws {
        let f = try await makeLibrary()
        defer { f.host.disconnectFixture() }
        let phone = f.phones[0]
        _ = try await f.open(phone)
        f.relay.emit(.presence(linkID: phone.linkID, connected: true))
        try await waitUntil("online") { f.host.peerPresence(for: phone.linkID) == .online }
        f.clock.now += 29 * 60_000
        f.library.rename(0, "While reading")
        f.host.libraryMayHaveChanged()
        try await waitUntil("a silent reader is told") { try phone.changes().count == 1 }

        f.relay.emit(.presence(linkID: phone.linkID, connected: false))
        try await waitUntil("offline") { f.host.peerPresence(for: phone.linkID) == .offline }
        f.library.rename(0, "While away")
        f.host.libraryMayHaveChanged()
        f.host.setProjectAllowed(f.library.id(1), allowed: false)
        try await settle()
        XCTAssertEqual(try phone.changes().count, 1)
        f.relay.emit(.presence(linkID: phone.linkID, connected: true))
        try await waitUntil("online again") { f.host.peerPresence(for: phone.linkID) == .online }
        phone.askForProjects("catalog-v1_")
        try await waitUntil("the removal comes with the next message") { try phone.changes().last?.removedProjects.count == 1 }

        f.clock.now += 2 * 60_000
        let count = try phone.changes().count
        f.library.rename(0, "Too late")
        f.host.libraryMayHaveChanged()
        try await settle()
        XCTAssertEqual(try phone.changes().count, count, "30 minutes after the last request for the list")
    }

    /// The relay keeps 64 messages for a phone. The list must leave them to the replies.
    func testASuspendedPhoneKeepsRoomForALongReply() async throws {
        let f = try await makeLibrary()
        defer { f.host.disconnectFixture() }
        let phone = f.phones[0]
        _ = try await f.open(phone)
        let before = f.relay.sentFrames(for: phone.linkID).count
        f.relay.phoneIsAway = true
        for minute in 0..<60 {
            f.library.rename(0, "Title \(minute)")
            f.host.libraryMayHaveChanged()
            try await Task.sleep(for: .milliseconds(25))
            f.clock.now += 30_000
        }
        try await settle()
        let used = f.relay.sentFrames(for: phone.linkID).count - before
        XCTAssertGreaterThan(used, 0)
        XCTAssertLessThanOrEqual(used, 5, "Only within two minutes of the phone's last message")

        // The start is the one message of the phone here. Nothing is taken out of the relay.
        _ = try? phone.received()
        phone.start("long", project: f.library.id(0))
        try await waitUntil("the run started") { try phone.received().contains(.started(runId: "long")) }
        let text = String(repeating: "Grüße ", count: 25_000)
        f.library.runs.reply("long", text)
        f.library.runs.finish("long")
        try await waitUntil("the end of the reply") { try phone.received().contains(.finished(runId: "long", reason: .complete)) }
        let reply = try phone.received().reduce(into: "") { if case .reply("long", let piece) = $1 { $0 += piece } }
        XCTAssertTrue(reply == text, "The reply lost text")
        XCTAssertGreaterThan(f.relay.sentFrames(for: phone.linkID).count - before - used, 20, "This was a long reply")
        XCTAssertLessThanOrEqual(f.relay.sentFrames(for: phone.linkID).count - before, 64)
    }

    func testProjectlessPhoneStartRequiresExplicitCapabilityAndKeepsTheThreadID() async throws {
        let f = try await makeLibrary()
        defer { f.host.disconnectFixture() }
        let phone = f.phones[0]
        _ = try await f.open(phone)
        let thread = f.library.thread(0)
        func body(_ id: String) -> NativeDeviceLinkBody {
            .startProjectless(runId: id, chatId: "existing", threadId: thread,
                              mode: .askForApproval, prompt: "Synthetic")
        }
        phone.send(body("unnegotiated"))
        try await f.wait("unsupported start refused") {
            try phone.received().contains(.error(runId: "unnegotiated", code: .deviceOff))
        }
        XCTAssertTrue(f.library.requests.isEmpty)
        let request = NativeDeviceLinkWire.projectlessProbe + UUID().uuidString.lowercased()
        phone.send(.listProjects(requestId: request))
        try await f.wait("capability echoed") {
            try phone.received().contains {
                if case .catalogOffer(request, _, ["models", NativeDeviceLinkWire.projectlessFeature]) = $0 { true }
                else { false }
            }
        }
        let named = body("accepted")
        let object = try JSONSerialization.jsonObject(with: Data(named.json().utf8)) as? [String: Any]
        XCTAssertNil(object?["projectId"])
        XCTAssertEqual(try NativeDeviceLinkBody.parse(object), named)
        phone.send(named)
        try await f.wait("exact thread started") { try phone.received().contains(.started(runId: "accepted")) }
        let started = try XCTUnwrap(f.library.requests.first)
        XCTAssertEqual(started.threadID, UUID(uuidString: thread))
        XCTAssertNil(started.projectID)
        XCTAssertEqual(f.library.requests.count, 1)
        f.library.runs.finish("accepted")
    }

    func testNegotiatedProjectlessReplySurvivesOnlyTheMacStreamRollingOver() async throws {
        let f = try await makeLibrary()
        defer { f.host.disconnectFixture() }
        let phone = f.phones[0]
        _ = try await f.open(phone)
        let probe = NativeDeviceLinkWire.projectlessProbe + UUID().uuidString.lowercased()
        phone.send(.listProjects(requestId: probe))
        try await f.wait("projectless capability acknowledged") {
            try phone.received().contains {
                if case .catalogOffer(probe, _, ["models", NativeDeviceLinkWire.projectlessFeature]) = $0 { true }
                else { false }
            }
        }

        // Close only the Mac's reader. The same phone and link never send another offer or probe.
        f.relay.dropActiveStream()
        try await f.wait("old Mac stream closed") { f.host.phones.first?.connectionStatus == .offline }
        f.relay.emit(.ready)
        try await f.wait("same phone verified by the new Mac stream") {
            f.host.phones.first?.connectionStatus == .online
        }

        let thread = f.library.thread(0)
        func start(_ id: String) {
            phone.send(.startProjectless(runId: id, chatId: "same-chat", threadId: thread,
                                         mode: .askForApproval, prompt: "Synthetic follow-up"))
        }

        f.library.ready = false
        start("sharing-unavailable")
        try await f.wait("current library readiness is still required") {
            try phone.received().contains(.error(runId: "sharing-unavailable", code: .deviceOff))
        }
        XCTAssertTrue(f.library.requests.isEmpty)
        f.library.ready = true

        start("after-rollover")
        let started = NativeDeviceLinkBody.started(runId: "after-rollover")
        let refused = NativeDeviceLinkBody.error(runId: "after-rollover", code: .deviceOff)
        try await f.wait("same phone receives a correlated start or refusal") {
            let received = try phone.received()
            return received.contains(started) || received.contains(refused)
        }
        let received = try phone.received()
        XCTAssertFalse(received.contains(refused), "Only the Mac stream rolled over")
        XCTAssertTrue(received.contains(started))
        XCTAssertEqual(f.library.requests.map(\.threadID), [UUID(uuidString: thread)])
        XCTAssertEqual(f.library.requests.map(\.projectID), [nil])
        f.library.runs.finish("after-rollover")
    }

    func testEarlierMessagesPageStoredHistoryWithCodePathsAndNoDuplicateRows() async throws {
        let parent = ProcessInfo.processInfo.environment["FUSION_LINKED_HISTORY_TEST_TMP"] ?? "/private/tmp"
        let root = URL(fileURLWithPath: parent, isDirectory: true)
            .appendingPathComponent("fusion-linked-history-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let owner = LocalProfileID()
        let project = try XCTUnwrap(NativeChatProjectReference.forFolder(
            URL(fileURLWithPath: "/fixture-projects/0", isDirectory: true), displayName: "Project 0"))
        var head = NativeChatFolderMetadata(ownerID: owner, title: "Earlier", createdAtMilliseconds: 1000, project: project)
        head.madeElsewhere = false
        let longReply = String(repeating: "Grüße 🫧 ", count: 1000)
        let pathAndCode = #"""
        Read /fixture/src/main.swift and C:\fixture\main.swift.
        ```swift
        let greeting = "hello"
        ```
        """#
        let attachment = try NativeChatLocalAttachment(name: "fixture-attachment-name.txt",
            mediaType: "text/plain", byteCount: 17, previewImage: nil)
        let credentialTail = String(repeating: "é", count: 1010)
        let credentialText = credentialTail + "\nBearer synthetic-token-1234\napi_key = \"unknown-shaped-fixture\"\n"
            + "Run tests for dev@example.invalid\n"
            + "-----BEGIN" + " PRIVATE KEY-----\nsynthetic-unterminated-private-key"
        let rows = try (0..<47).map { index in
            let text: String
            switch index {
            case 22: text = longReply
            case 23: text = pathAndCode
            case 24: text = credentialText
            case 25: text = ""
            default: text = "Message \(index)"
            }
            let isAssistant = index == 22 || index == 25
            return try NativeChatMessageRecord(id: UUID(), role: isAssistant ? .assistant : .user,
                content: text, createdAtMilliseconds: 1000,
                reasoning: isAssistant ? "Private reasoning" : nil,
                composerAttachmentsIncluded: index == 23,
                localAttachments: index == 23 ? [attachment] : nil)
        }
        let folder = NativeChatFolderStore(rootURL: root, ownerID: owner)
        _ = try await folder.create(metadata: head, initialRecords: rows.map {
            .init(messages: [$0], updatedAtMilliseconds: 1000)
        })
        let metadataBefore = try await folder.metadata(threadID: head.id)
        let library = NativeChatLibraryService(ownerID: owner, profile: ListCostProfile(owner: owner),
                                                storage: NativeChatFolderThreadStorage(rootURL: root, owner: owner))
        await library.load()
        let f = try await makeLibrary(chatLibrary: library)
        defer { f.host.disconnectFixture() }
        let (phone, projectID) = try await readyForEarlierMessages(f)
        var before: String?
        var entries: [NativeLinkedHistoryMessage.Entry] = []
        var pages = 0
        repeat {
            let query = historyQuery(projectID, thread: head.id.uuidString.lowercased())
            phone.send(.history(.read(query, before: before)))
            let response = try await historyResponse(f, phone: phone, query: query)
            guard case .page(_, let page, let next) = response else {
                return XCTFail("Expected a history page, got \(response)")
            }
            let encoded = try response.json()
            XCTAssertLessThanOrEqual(encoded.utf8.count, 16_384)
            XCTAssertLessThanOrEqual(page.count, 20)
            XCTAssertFalse(encoded.contains("Private reasoning"))
            XCTAssertFalse(encoded.contains("fixture-attachment-name.txt"))
            XCTAssertFalse(encoded.contains("synthetic-token-1234"))
            XCTAssertFalse(encoded.contains("unknown-shaped-fixture"))
            XCTAssertFalse(encoded.contains("synthetic-unterminated-private-key"))
            XCTAssertFalse(next == before && before != nil)
            entries.insert(contentsOf: page, at: 0)
            before = next
            pages += 1
        } while before != nil && pages < 16
        XCTAssertNil(before)
        XCTAssertGreaterThan(pages, 4)
        XCTAssertEqual(entries.reduce(into: [UUID]()) { ids, row in
            if ids.last != row.id { ids.append(row.id) }
        }, rows.filter { !$0.content.isEmpty }.map(\.id))
        XCTAssertFalse(entries.contains { $0.id == rows[25].id })
        XCTAssertEqual(entries.filter { $0.id == rows[22].id }.compactMap(\.text).joined(), longReply)
        XCTAssertEqual(entries.filter { $0.id == rows[22].id }.first?.moreBefore, false)
        let attached = entries.filter { $0.id == rows[23].id }
        XCTAssertEqual(attached.count, 1)
        XCTAssertEqual(attached.first?.text, pathAndCode)
        XCTAssertEqual(attached.first?.hasAttachment, true)
        XCTAssertEqual(entries.filter(\.hasAttachment).map(\.id), [rows[23].id])
        XCTAssertEqual(entries.filter { $0.id == rows[24].id }.compactMap(\.text).joined(),
            credentialTail + "\nBearer [redacted]\napi_key=[redacted]\n"
                + "Run tests for dev@example.invalid\n[private key omitted]")
        let metadataAfter = try await folder.metadata(threadID: head.id)
        XCTAssertEqual(metadataAfter, metadataBefore)
    }

    func testEarlierMessagesRejectAThreadThatChangesDuringRead() async throws {
        let reader = EarlierMessagesFixture()
        reader.hold = true
        let f = try await makeLibrary(earlierMessages: reader)
        defer { reader.release(); f.host.disconnectFixture() }
        let (phone, projectID) = try await readyForEarlierMessages(f)
        let query = historyQuery(projectID, thread: f.library.thread(0))
        phone.send(.history(.read(query, before: nil)))
        try await waitUntil("read suspended") { reader.started }
        reader.revision += 1
        reader.release()
        let response = try await historyResponse(f, phone: phone, query: query)
        XCTAssertEqual(response, .refused(query, .refreshRequired))
        XCTAssertEqual(reader.reads, 1)
    }

    func testEarlierMessagesCancelOnUnshareAndNeverReadAnUnsharedThread() async throws {
        let reader = EarlierMessagesFixture()
        let f = try await makeLibrary(earlierMessages: reader)
        defer { reader.release(); f.host.disconnectFixture() }
        let (phone, projectID) = try await readyForEarlierMessages(f)
        let wrong = historyQuery(projectID, thread: f.library.thread(1))
        phone.send(.history(.read(wrong, before: nil)))
        let refusal = try await historyResponse(f, phone: phone, query: wrong)
        XCTAssertEqual(refusal, .refused(wrong, .chatUnavailable))
        XCTAssertEqual(reader.reads, 0)

        let head = historyQuery(projectID, thread: f.library.thread(0))
        phone.send(.history(.read(head, before: nil)))
        let firstPage = try await historyResponse(f, phone: phone, query: head)
        guard case .page(_, _, let cursor?) = firstPage else { return XCTFail("Expected a continuation") }
        reader.hold = true
        let query = historyQuery(projectID, thread: head.threadID)
        phone.send(.history(.read(query, before: cursor)))
        try await waitUntil("continuation read suspended") { reader.reads == 2 }
        f.host.setProjectAllowed(f.library.id(0), allowed: false)
        reader.release()
        try await waitUntil("cancelled page settled") { !f.host.isSendingEarlierMessages(to: phone.linkID) }
        try await probeEarlierMessages(f, phone: phone)
        let after = historyQuery(projectID, thread: f.library.thread(0))
        phone.send(.history(.read(after, before: nil)))
        let result = try await historyResponse(f, phone: phone, query: after)
        XCTAssertEqual(result, .refused(after, .chatUnavailable))
        XCTAssertEqual(try phone.earlierMessages(), [refusal, firstPage, result])
        XCTAssertEqual(reader.reads, 2)
    }

    func testEarlierMessagesReconnectNeverReplaysAndRequiresFreshOptIn() async throws {
        let reader = EarlierMessagesFixture()
        let f = try await makeLibrary(earlierMessages: reader)
        defer { f.relay.holdSends = false; f.host.disconnectFixture() }
        let (phone, projectID) = try await readyForEarlierMessages(f)
        let first = historyQuery(projectID, thread: f.library.thread(0))
        phone.send(.history(.read(first, before: nil)))
        let page = try await historyResponse(f, phone: phone, query: first)
        guard case .page(_, _, let cursor?) = page else { return XCTFail("Expected a continuation") }
        f.relay.holdSends = true
        let held = historyQuery(projectID, thread: first.threadID)
        phone.send(.history(.read(held, before: cursor)))
        try await waitUntil("held write") { f.relay.waitingSends == 1 }
        let attempted = try XCTUnwrap(f.relay.attempts.last)
        try phone.accountForAbandonedHistory(attempted, query: held)
        f.relay.dropActiveStream(with: NativeDeviceLinkRelayError.streamInterrupted)
        try await waitUntil("old stream settled") {
            f.host.phones.first?.connectionStatus == .offline && f.relay.waitingSends == 0
        }
        f.relay.holdSends = false
        f.relay.emit(.ready)
        try await waitUntil("new stream ready") { f.host.phones.first?.connectionStatus == .online }
        let withoutProbe = historyQuery(projectID, thread: first.threadID)
        phone.send(.history(.read(withoutProbe, before: cursor)))
        try await probeEarlierMessages(f, phone: phone)
        XCTAssertEqual(try phone.earlierMessages(), [page])
        let stale = historyQuery(projectID, thread: first.threadID)
        phone.send(.history(.read(stale, before: cursor)))
        let refused = try await historyResponse(f, phone: phone, query: stale)
        XCTAssertEqual(refused, .refused(stale, .refreshRequired))
        let fresh = historyQuery(projectID, thread: first.threadID)
        phone.send(.history(.read(fresh, before: nil)))
        guard case .page = try await historyResponse(f, phone: phone, query: fresh) else {
            return XCTFail("Fresh request did not load the head")
        }
        XCTAssertEqual(f.relay.attempts.filter { $0 == attempted }.count, 1)
        XCTAssertFalse(f.relay.sentFrames(for: phone.linkID).map(\.1).contains(attempted))
        XCTAssertEqual(reader.reads, 3)
    }

    func testEarlierMessagesStayInvisibleWhenOffOrPhoneLacksSupport() async throws {
        let reader = EarlierMessagesFixture()
        let f = try await makeLibrary(earlierMessages: reader)
        defer { f.host.disconnectFixture() }
        f.host.sendsEarlierMessages = false
        let phone = f.phones[0]
        let catalog = try await f.open(phone)
        let project = try XCTUnwrap(catalog.projects.first)
        let request = NativeLinkedHistoryMessage.discoveryPrefix + UUID().uuidString.lowercased()
        phone.send(.listProjects(requestId: request))
        try await waitUntil("disabled fallback") {
            try phone.received().contains { if case .projects(request, _, false) = $0 { true } else { false } }
        }
        f.host.sendsEarlierMessages = true
        phone.send(.history(.read(historyQuery(project.projectID, thread: f.library.thread(0)), before: nil)))
        let legacy = "models-v1_" + UUID().uuidString.lowercased()
        phone.send(.listProjects(requestId: legacy))
        try await waitUntil("legacy barrier") {
            try phone.received().contains { if case .projects(legacy, _, true) = $0 { true } else { false } }
        }
        XCTAssertEqual(try phone.earlierMessages(), [])
        XCTAssertEqual(reader.reads, 0)
        let features = try phone.received().flatMap { body -> [String] in
            if case .catalogOffer(_, _, let features) = body { features } else { [] }
        }
        XCTAssertFalse(features.contains(NativeLinkedHistoryMessage.feature))
    }

    func testEarlierMessagesProjectlessReadRequiresLocalUnarchivedChat() async throws {
        let reader = EarlierMessagesFixture()
        let f = try await makeLibrary(earlierMessages: reader)
        defer { f.host.disconnectFixture() }
        let phone = f.phones[0]
        let local = f.library.addHistoryChat(madeElsewhere: false)
        let archived = f.library.addHistoryChat(madeElsewhere: false, archived: true)
        let synced = f.library.addHistoryChat(madeElsewhere: true)
        let ambiguous = f.library.addHistoryChat(madeElsewhere: nil)
        let foreign = f.library.addHistoryChat(madeElsewhere: false, owner: LocalProfileID())
        let (linked, projectID) = try await readyForEarlierMessages(f)
        XCTAssertEqual(linked.linkID, phone.linkID)
        for thread in [archived, synced, ambiguous, foreign, f.library.thread(0)] {
            let query = historyQuery(nil, thread: thread)
            phone.send(.history(.read(query, before: nil)))
            let response = try await historyResponse(f, phone: phone, query: query)
            XCTAssertEqual(response, .refused(query, .chatUnavailable))
        }
        let wrongProject = historyQuery(projectID, thread: local)
        phone.send(.history(.read(wrongProject, before: nil)))
        let wrongResponse = try await historyResponse(f, phone: phone, query: wrongProject)
        XCTAssertEqual(wrongResponse, .refused(wrongProject, .chatUnavailable))
        XCTAssertEqual(reader.reads, 0)

        let query = historyQuery(nil, thread: local)
        phone.send(.history(.read(query, before: nil)))
        let first = try await historyResponse(f, phone: phone, query: query)
        guard case .page(_, let entries, let cursor?) = first else { return XCTFail("Expected projectless history") }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(first.json().utf8)) as? [String: Any])
        XCTAssertNil(object["projectId"])
        XCTAssertEqual(entries.map(\.id), [reader.messageID])
        XCTAssertEqual(entries.first?.moreBefore, true)

        f.library.archiveHistoryChat(local)
        let continuation = historyQuery(nil, thread: local)
        phone.send(.history(.read(continuation, before: cursor)))
        let archivedResponse = try await historyResponse(f, phone: phone, query: continuation)
        XCTAssertEqual(archivedResponse, .refused(continuation, .chatUnavailable))
        XCTAssertEqual(reader.reads, 1)
    }

    func testEarlierMessagesWireRejectsNullScopeAndInvalidAttachmentMarker() throws {
        let query = historyQuery(nil, thread: UUID().uuidString.lowercased())
        let read = NativeDeviceLinkBody.history(.read(query, before: nil))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(read.json().utf8)) as? [String: Any])
        XCTAssertEqual(try NativeDeviceLinkBody.parse(object), read)
        for invalid in [NSNull() as Any, "" as Any] {
            object["projectId"] = invalid
            XCTAssertThrowsError(try NativeDeviceLinkBody.parse(object))
        }

        let entry = NativeLinkedHistoryMessage.Entry(id: UUID(), role: .user, time: 1,
            text: "Visible text", moreBefore: false, hasAttachment: true)
        let page = NativeDeviceLinkBody.history(.page(query, entries: [entry], next: nil))
        let pageObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(page.json().utf8)) as? [String: Any])
        XCTAssertEqual(try NativeDeviceLinkBody.parse(pageObject), page)
        XCTAssertNil(pageObject["projectId"])
        var rows = try XCTUnwrap(pageObject["entries"] as? [[String: Any]])
        for invalid in [false as Any, "true" as Any, NSNull() as Any] {
            rows[0]["hasAttachment"] = invalid
            var badPage = pageObject
            badPage["entries"] = rows
            XCTAssertThrowsError(try NativeDeviceLinkBody.parse(badPage))
        }
    }

    func testEarlierMessagesOriginSurvivesMacReopenAndStaysOnTheOriginatingLink() async throws {
        let parent = ProcessInfo.processInfo.environment["FUSION_LINKED_HISTORY_TEST_TMP"] ?? "/private/tmp"
        let root = URL(fileURLWithPath: parent, isDirectory: true)
            .appendingPathComponent("fusion-linked-origin-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }

        let profile = LocalProfileID()
        var head = NativeChatFolderMetadata(ownerID: profile, title: "Origin fixture", createdAtMilliseconds: 1000)
        head.madeElsewhere = false
        let legacy = try NativeChatMessageRecord(id: UUID(), role: .assistant,
                                                 content: "Before the phone link", createdAtMilliseconds: 1000)
        let folder = NativeChatFolderStore(rootURL: root, ownerID: profile)
        _ = try await folder.create(metadata: head, initialRecords: [.init(messages: [legacy], updatedAtMilliseconds: 1000)])
        func openLibrary() async -> NativeChatLibraryService {
            let library = NativeChatLibraryService(ownerID: profile, profile: ListCostProfile(owner: profile),
                storage: NativeChatFolderThreadStorage(rootURL: root, owner: profile))
            await library.load()
            return library
        }
        var original: NativeChatLibraryService? = await openLibrary()
        let f = try await makeLibrary(phones: 2, chatLibrary: original)
        defer { f.host.disconnectFixture() }
        let phone = f.phones[0], second = f.phones[1]
        let threadID = head.id.uuidString.lowercased()
        _ = try await f.open(phone)
        let capability = NativeDeviceLinkWire.projectlessProbe + UUID().uuidString.lowercased()
        phone.send(.listProjects(requestId: capability))
        try await f.wait("projectless capability") {
            try phone.received().contains {
                if case .catalogOffer(capability, _, ["models", NativeDeviceLinkWire.projectlessFeature]) = $0 { return true }
                return false
            }
        }
        let runID = UUID().uuidString.lowercased()
        let prompt = "Synthetic question"
        let reply = String(repeating: "Reply 🫧 ", count: 640)
        phone.send(.startProjectless(runId: runID, chatId: "origin-fixture", threadId: threadID,
                                     mode: .askForApproval, prompt: prompt))
        try await f.wait("phone start") { try phone.received().contains(.started(runId: runID)) }
        let request = try XCTUnwrap(f.library.requests.first)
        let scope = try XCTUnwrap(request.historyOriginScope)
        XCTAssertEqual(scope.linkID, phone.linkID)
        XCTAssertEqual(scope.ownerID, profile)
        let origin = NativeLinkedPhoneOrigin(scope: scope, threadID: head.id, runID: request.id)
        let writer = NativeChatRunOwner(paneID: UUID(), threadID: head.id, selectionGeneration: 1,
                                         requestID: "distinct-native-execution")
        let promptID = UUID(), replyID = UUID()
        do {
            let library = try XCTUnwrap(original)
            try await library.hydrateFolderThread(head.id)
            let pending = try library.makePendingBeginExecution(prompt: request.prompt, userMessageID: promptID,
                assistantMessageID: replyID, provider: .developerDefault, owner: writer, linkedPhoneOrigin: origin)
            try library.reserveRun(writer)
            _ = try await library.beginExecution(pending)
            _ = try await library.completeExecution(text: reply, finishReason: "stop", usage: nil, owner: writer)
            library.releaseRun(writer)
        }
        f.library.runs.reply(runID, reply)
        f.library.runs.finish(runID)
        try await f.wait("live reply completed") { try phone.received().contains(.finished(runId: runID, reason: .complete)) }
        XCTAssertEqual(try phone.received().compactMap {
            if case .reply(runID, let text) = $0 { return text }
            return nil
        }.joined(), reply)

        func inspectHistory(_ fixture: LibraryLinks, peer: LibraryPhone, includesOrigin: Bool) async throws {
            try await probeEarlierMessages(fixture, phone: peer, includesOrigin: includesOrigin)
            var before: String?
            var entries: [NativeLinkedHistoryMessage.Entry] = []
            var pageCount = 0
            repeat {
                let query = historyQuery(nil, thread: threadID)
                peer.send(.history(.read(query, before: before)))
                let response = try await historyResponse(fixture, phone: peer, query: query)
                guard case .page(_, let page, let next) = response else { return XCTFail("Missing page: \(response)") }
                XCTAssertLessThanOrEqual(try response.json().utf8.count, 16_384)
                let wire = try response.json()
                XCTAssertFalse(wire.contains(scope.linkID))
                XCTAssertFalse(wire.contains(scope.accountBinding))
                XCTAssertFalse(wire.contains(writer.requestID))
                entries.insert(contentsOf: page, at: 0)
                before = next
                pageCount += 1
            } while before != nil && pageCount < 16
            XCTAssertNil(before)
            XCTAssertGreaterThan(pageCount, 1)
            XCTAssertEqual(entries.reduce(into: [UUID]()) { ids, entry in
                if ids.last != entry.id { ids.append(entry.id) }
            }, [legacy.id, promptID, replyID])
            let savedPrompt = entries.filter { $0.id == promptID }
            XCTAssertEqual(savedPrompt.map(\.text), [prompt])
            XCTAssertEqual(savedPrompt.map(\.role), [.user])
            let savedReply = entries.filter { $0.id == replyID }
            XCTAssertGreaterThan(savedReply.count, 1)
            XCTAssertTrue(savedReply.compactMap(\.text).joined().utf8.elementsEqual(reply.utf8))
            XCTAssertTrue(savedReply.allSatisfy { $0.role == .assistant })
            let disclose = includesOrigin && peer.linkID == phone.linkID
            XCTAssertTrue(entries.allSatisfy { entry in
                entry.runID == (disclose && entry.id != legacy.id ? runID : nil)
            })
        }

        try await inspectHistory(f, peer: phone, includesOrigin: true)
        f.host.disconnectFixture()
        try await f.wait("old relay reader finished") { f.relay.currentEventHandler == nil }
        weak var formerLibrary = original
        original = nil
        try await f.wait("old library and journal writer released") { formerLibrary == nil }
        let reloaded = await openLibrary()
        let restarted = try await makeLibrary(chatLibrary: reloaded, restoring: f)
        defer { restarted.host.disconnectFixture() }
        try await restarted.wait("original links reverified") {
            restarted.host.phones.count == 2 && restarted.host.phones.allSatisfy { $0.connectionStatus == .online }
        }
        try await inspectHistory(restarted, peer: phone, includesOrigin: true)
        try await inspectHistory(restarted, peer: second, includesOrigin: true)
        try await inspectHistory(restarted, peer: phone, includesOrigin: false)
        XCTAssertEqual(restarted.library.requests.count, 1, "Reading and reopening must never start a run")
    }

    func testEarlierMessagesOriginOnlyMatchesExactScopeAndCanonicalRunID() throws {
        let profile = LocalProfileID(), thread = UUID(), runID = "abababab-abab-4bab-8aba-abababababab"
        let message = try NativeChatMessageRecord(role: .user, content: "Synthetic question")
        let record = try NativeChatThreadRecord(id: thread, revision: 1, title: "Origin", createdAt: message.createdAt,
                                                messages: [message])
        let scope = NativeLinkedPhoneOrigin.Scope(ownerID: profile, issuer: "https://fusion.example",
            accountBinding: "fixture-account", linkID: "fixture-link")
        let origin = NativeLinkedPhoneOrigin(scope: scope, threadID: thread, runID: runID)
        let chunk = NativeChatLogicalHistoryPage(chunk: record, earlier: nil, hasNewerMessages: false,
                                                 phoneOrigins: [message.id: origin])
        let query = historyQuery(nil, thread: thread.uuidString.lowercased())
        let token = UUID().uuidString.lowercased()
        for viewer in [
            nil,
            NativeLinkedPhoneOrigin.Scope(ownerID: LocalProfileID(), issuer: scope.issuer,
                                         accountBinding: scope.accountBinding, linkID: scope.linkID),
            .init(ownerID: profile, issuer: "https://different.example", accountBinding: scope.accountBinding, linkID: scope.linkID),
            .init(ownerID: profile, issuer: scope.issuer, accountBinding: "different-account", linkID: scope.linkID),
            .init(ownerID: profile, issuer: scope.issuer, accountBinding: scope.accountBinding, linkID: "different-link"),
            scope,
        ] {
            let result = try NativeLinkedHistoryMessage.makePage(query, chunk: chunk, from: .init(storage: nil),
                                                                token: token, viewer: viewer)
            guard case .page(_, let entries, _) = result.message else { return XCTFail("Expected a page") }
            XCTAssertEqual(entries.first?.runID, viewer == scope ? runID : nil)
        }
        let otherThread = UUID()
        let copied = try NativeChatThreadRecord(id: otherThread, revision: 1, title: "Different chat",
                                                createdAt: message.createdAt, messages: [message])
        let otherQuery = historyQuery(nil, thread: otherThread.uuidString.lowercased())
        let mismatched = NativeChatLogicalHistoryPage(chunk: copied, earlier: nil, hasNewerMessages: false,
                                                      phoneOrigins: [message.id: origin])
        let result = try NativeLinkedHistoryMessage.makePage(otherQuery, chunk: mismatched, from: .init(storage: nil),
                                                            token: token, viewer: scope)
        guard case .page(_, let wrongChatEntries, _) = result.message else { return XCTFail("Expected a page") }
        XCTAssertNil(wrongChatEntries.first?.runID)

        let encoded = try NativeLinkedHistoryMessage.makePage(query, chunk: chunk, from: .init(storage: nil),
                                                               token: token, viewer: scope).message.json()
        var page = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String: Any])
        var rows = try XCTUnwrap(page["entries"] as? [[String: Any]])
        for invalid in ["00000000-0000-1000-8000-000000000000" as Any, runID.uppercased() as Any, NSNull() as Any] {
            rows[0]["runId"] = invalid
            page["entries"] = rows
            XCTAssertThrowsError(try NativeDeviceLinkBody.parse(page))
        }
    }

    private func historyQuery(_ project: String?, thread: String) -> NativeLinkedHistoryMessage.Query {
        .init(requestID: UUID().uuidString.lowercased(), projectID: project, threadID: thread)
    }

    private func readyForEarlierMessages(_ fixture: LibraryLinks) async throws -> (LibraryPhone, String) {
        let phone = fixture.phones[0]
        let catalog = try await fixture.open(phone)
        let project = try XCTUnwrap(catalog.projects.first { $0.legacyProjectID == fixture.library.id(0) })
        try await probeEarlierMessages(fixture, phone: phone)
        return (phone, project.projectID)
    }

    private func probeEarlierMessages(_ fixture: LibraryLinks, phone: LibraryPhone, includesOrigin: Bool = false) async throws {
        let prefix = includesOrigin ? NativeLinkedHistoryMessage.originDiscoveryPrefix : NativeLinkedHistoryMessage.discoveryPrefix
        let probe = prefix + UUID().uuidString.lowercased()
        var expected = ["models", NativeLinkedHistoryMessage.feature]
        if includesOrigin { expected.append(NativeLinkedHistoryMessage.originFeature) }
        phone.send(.listProjects(requestId: probe))
        try await fixture.wait("probe acknowledged") {
            try phone.received().contains {
                if case .catalogOffer(probe, _, let features) = $0 {
                    return features == expected
                }
                return false
            }
        }
    }

    private func historyResponse(_ fixture: LibraryLinks, phone: LibraryPhone,
                                 query: NativeLinkedHistoryMessage.Query) async throws -> NativeLinkedHistoryMessage {
        func response() throws -> NativeLinkedHistoryMessage? {
            try phone.earlierMessages().first {
                switch $0 {
                case .page(query, _, _), .refused(query, _): true
                default: false
                }
            }
        }
        try await fixture.wait("history response") { try response() != nil }
        try await fixture.wait("history writer settled") { !fixture.host.isSendingEarlierMessages(to: phone.linkID) }
        return try XCTUnwrap(response())
    }

    @MainActor private final class EarlierMessagesFixture {
        let lifecycle = UUID()
        let messageID = UUID()
        var revision: UInt64 = 1
        var version: NativeLinkedHistoryMessage.Version { .init(lifecycle: lifecycle, revision: revision) }
        var hold = false
        var started = false
        var reads = 0
        private var gate: CheckedContinuation<Void, Never>?

        func release() {
            gate?.resume()
            gate = nil
        }

        func read(thread: UUID, version: NativeLinkedHistoryMessage.Version,
                  before: NativeChatLogicalHistoryPageCursor?) async throws -> NativeChatLogicalHistoryPage {
            reads += 1
            started = true
            if hold { await withCheckedContinuation { gate = $0 } }
            let time = Date(timeIntervalSince1970: 1)
            let row = try NativeChatMessageRecord(id: messageID, role: .assistant,
                content: String(repeating: "Earlier reply ", count: 600), createdAt: time)
            let chunk = try NativeChatThreadRecord(id: thread, revision: version.revision, title: "Synthetic",
                                                   createdAt: time, messages: [row])
            return .init(chunk: chunk, earlier: nil, hasNewerMessages: before != nil)
        }
    }

    @MainActor private final class LibraryState {
        let profile: LocalProfileID
        let runs = ReplyRuns()
        var ready = true
        var explained = true
        var unreadable = false
        var duringLoad: (() -> Void)?
        var failure: NativePhoneRunAdmissionError?
        private(set) var requests: [NativePhoneRunRequest] = []
        private(set) var asked: [Set<String>] = []
        private(set) var projects: [NativeLinkedLibraryCatalog.ProjectSource] = []
        private var chats: [NativeChatFolderMetadata] = []

        init(profile: LocalProfileID = LocalProfileID()) throws {
            self.profile = profile
            for (index, title) in ["First", "Second"].enumerated() {
                let date = Date(timeIntervalSince1970: 1), name = "Project \(index)"
                let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(
                    URL(fileURLWithPath: "/fixture-projects/\(index)", isDirectory: true), displayName: name))
                projects.append(try .init(grant: .init(id: ProjectGrantID(), ownerID: profile, revision: 1, mode: .readWrite,
                                                       bookmark: Data([1]), displayName: name, allowsAgentReading: true,
                                                       createdAt: date, updatedAt: date),
                                          reference: reference, lastUsedAtMilliseconds: nil))
                var chat = NativeChatFolderMetadata(ownerID: profile, title: title, createdAtMilliseconds: 1, project: reference)
                chat.madeElsewhere = false
                chats.append(chat)
            }
        }

        func id(_ project: Int) -> String { projects[project].grant.id.rawValue.uuidString.lowercased() }
        func thread(_ chat: Int) -> String { chats[chat].id.uuidString.lowercased() }
        func rename(_ chat: Int, _ title: String) { chats[chat].title = title }

        func addHistoryChat(madeElsewhere: Bool?, archived: Bool = false, owner: LocalProfileID? = nil) -> String {
            var head = NativeChatFolderMetadata(ownerID: owner ?? profile, archived: archived, createdAtMilliseconds: 1)
            head.madeElsewhere = madeElsewhere
            chats.append(head)
            return head.id.uuidString.lowercased()
        }

        func archiveHistoryChat(_ thread: String) {
            guard let index = chats.firstIndex(where: { $0.id.uuidString.lowercased() == thread }) else { return }
            chats[index].archived = true
        }

        func renameProject(_ index: Int, _ name: String) throws {
            let project = projects[index], grant = project.grant
            projects[index] = try .init(grant: .init(id: grant.id, ownerID: grant.ownerID, revision: grant.revision + 1,
                                                    mode: grant.mode, bookmark: grant.bookmark, displayName: name,
                                                    allowsAgentReading: grant.allowsAgentReading,
                                                    createdAt: grant.createdAt, updatedAt: grant.updatedAt),
                                        reference: project.reference, lastUsedAtMilliseconds: project.lastUsedAtMilliseconds)
        }

        func load(_ shared: Set<String>, chatLibrary: NativeChatLibraryService?) async -> NativeLinkedLibraryCatalog.Sources? {
            asked.append(shared)
            let heads: [NativeChatFolderMetadata]
            if let chatLibrary {
                guard let loaded = await chatLibrary.linkedLibraryHeads() else { return nil }
                heads = loaded
            } else {
                heads = chats
            }
            let read = NativeLinkedLibraryCatalog.Sources(profile: profile, projects: projects, chatHeads: heads,
                                                          activityByThreadID: [:])
            await Task.yield()
            duringLoad?()
            duringLoad = nil
            return unreadable ? nil : read
        }

        func start(_ request: NativePhoneRunRequest) throws -> NativePhoneRunHandle {
            if let failure { self.failure = nil; throw failure }
            requests.append(request)
            let (stream, continuation) = AsyncStream.makeStream(of: NativePhoneRunEvent.self)
            return .init(threadID: request.threadID ?? UUID(), events: stream, decide: { _, _ in },
                         stop: { continuation.finish() }, begin: { self.runs.events[request.id] = continuation })
        }
    }

    /// Reads every message as it arrives. A gap, a repeat or a wrong order fails.
    @MainActor private final class LibraryPhone {
        let linkID: String
        private let relay: ReconnectMockRelay
        private let clock: ReplyClock
        private let material: NativeDeviceLinkMaterial
        private var counter: UInt64 = 1
        private var messages: [NativeDeviceLinkBody] = []
        private var read = 0
        private var verifiedAbandonedFrames: UInt64 = 0

        init(relay: ReconnectMockRelay, clock: ReplyClock, linkID: String, material: NativeDeviceLinkMaterial) {
            self.relay = relay
            self.clock = clock
            self.linkID = linkID
            self.material = material
        }

        func send(_ body: NativeDeviceLinkBody) {
            guard let wire = try? NativeDeviceLinkEnvelope.seal(body, counter: counter, timestamp: clock.now, material: material)
            else { return XCTFail("The phone could not seal \(body)") }
            counter += 1
            relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: linkID, frame: wire))
        }

        func askForProjects(_ prefix: String) { send(.listProjects(requestId: prefix + UUID().uuidString.lowercased())) }

        func start(_ run: String, project: String, thread: String? = nil, mode: NativeDeviceLinkMode = .askForApproval) {
            if let thread {
                send(.startInChat(runId: run, chatId: "chat-" + run, projectId: project, threadId: thread, mode: mode, prompt: "Go"))
            } else {
                send(.start(runId: run, chatId: "chat-" + run, projectId: project, mode: mode, prompt: "Go"))
            }
        }

        func accountForAbandonedHistory(_ frame: String, query: NativeLinkedHistoryMessage.Query) throws {
            _ = try received()
            let expected = UInt64(read + 1) + verifiedAbandonedFrames
            let opened = try NativeDeviceLinkEnvelope.open(frame, expectedCounter: expected, now: clock.now, material: material)
            guard case .message(.history(.page(query, _, _))) = opened else {
                return XCTFail("The skipped position was not the held history page")
            }
            verifiedAbandonedFrames += 1
        }

        func received() throws -> [NativeDeviceLinkBody] {
            for (number, frame) in relay.sentFrames(for: linkID).dropFirst(read) {
                switch try NativeDeviceLinkEnvelope.open(frame, expectedCounter: number + verifiedAbandonedFrames,
                                                         now: clock.now, material: material) {
                case .message(let body): messages.append(body)
                case .stale: break
                case .startExpired: throw NativeDeviceLinkWireError.invalidEnvelope
                }
                read += 1
            }
            return messages
        }

        func catalog() throws -> [NativeLinkedCatalogMessage] {
            try received().compactMap { if case .catalog(let message) = $0 { message } else { nil } }
        }

        func earlierMessages() throws -> [NativeLinkedHistoryMessage] {
            try received().compactMap { if case .history(let message) = $0 { message } else { nil } }
        }

        func changes() throws -> [NativeLinkedCatalogMessage.Change] {
            try catalog().compactMap { if case .changed(let change) = $0 { change } else { nil } }
        }
    }

    @MainActor private struct LibraryLinks {
        let host: NativeDeviceLinkHost
        let relay: ReconnectMockRelay
        let clock: ReplyClock
        let storage: ReconnectMemoryStorage
        let library: LibraryState
        let phones: [LibraryPhone]
        let wait: (String, () throws -> Bool) async throws -> Void

        /// Asks as a new device does, and returns its first page.
        func open(_ phone: LibraryPhone) async throws -> NativeLinkedCatalogMessage.Page {
            phone.askForProjects("catalog-v1_")
            let request = UUID().uuidString.lowercased()
            phone.send(.catalog(.list(requestID: request, known: nil, page: 0)))
            func page() throws -> NativeLinkedCatalogMessage.Page? {
                try phone.catalog().compactMap { message -> NativeLinkedCatalogMessage.Page? in
                    if case .page(let page) = message, page.requestID == request { page } else { nil }
                }.first
            }
            try await wait("the first page") { try page() != nil }
            return try XCTUnwrap(page())
        }

        func linkedChatID(_ phone: LibraryPhone, thread: Int) async throws -> String? {
            try await open(phone).chats.first { $0.threadID == library.thread(thread) }?.linkedChatID
        }
    }

    /// Time for something that must not happen. The waits of the host are 5 ms here.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(150)) }

    private func makeLibrary(phones count: Int = 1, explained: Bool = true, showsText: Bool = false,
                             chatLibrary: NativeChatLibraryService? = nil,
                             earlierMessages: EarlierMessagesFixture? = nil, restoring prior: LibraryLinks? = nil,
                             onExplain: (@MainActor (ReconnectMemoryStorage) throws -> Void)? = nil) async throws -> LibraryLinks {
        let binding = try makeBinding(), clock = prior?.clock ?? ReplyClock(now: now)
        let library = try prior?.library ?? LibraryState(profile: chatLibrary?.ownerID ?? LocalProfileID())
        library.explained = explained
        let relay = prior?.relay ?? ReconnectMockRelay(binding: binding)
        let storage = prior?.storage ?? ReconnectMemoryStorage()
        let host = NativeDeviceLinkHost(storage: storage, now: { clock.now }, sleep: { try await clock.sleep($0) },
                                        unitRandom: { 0.5 })
        try host.useFixture(relay: relay, sharingOwner: chatLibrary?.ownerID, projects: {
            library.projects.map {
                .init(id: $0.grant.id.rawValue.uuidString.lowercased(), name: $0.grant.displayName, isAllowed: true)
            }
        }, library: .init(isReady: { library.ready && library.explained },
                         load: { [weak chatLibrary] in await library.load($0, chatLibrary: chatLibrary) },
                         wasExplained: { library.explained }, explain: {
            do { try onExplain?(storage) } catch { XCTFail("The check during the explanation failed: \(error)") }
            library.explained = true
        }, historyVersion: { [weak chatLibrary] thread in
            if let earlierMessages { return earlierMessages.version }
            return chatLibrary?.linkedHistoryVersion(threadID: thread)
        }, readHistory: { [weak chatLibrary] thread, version, before in
            if let earlierMessages {
                return try await earlierMessages.read(thread: thread, version: version, before: before)
            }
            guard let chatLibrary else { throw NativeChatLibraryServiceError.notReady }
            return try await chatLibrary.linkedHistoryPage(threadID: thread, version: version, before: before)
        }), start: { request, _ in
            try library.start(request)
        })
        await host.refreshProjects()
        if prior == nil {
            for index in [0, 1] { host.setProjectAllowed(library.id(index), allowed: true) }
        }
        relay.emit(.ready)
        var phones = prior?.phones ?? []
        if prior == nil {
            for index in 0..<count {
                let (linkID, material) = try await pairQR(host: host, relay: relay, binding: binding, offerByte: UInt8(0x37 + index),
                                                         showsText: showsText)
                phones.append(.init(relay: relay, clock: clock, linkID: linkID, material: material))
            }
        }
        return .init(host: host, relay: relay, clock: clock, storage: storage, library: library, phones: phones,
                     wait: { try await self.waitUntil($0, $1) })
    }

    private func waitUntil(_ label: String, _ predicate: () throws -> Bool) async throws {
        for _ in 0..<800 {
            if try predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for \(label)")
    }

    // MARK: Long reply cost, three setups

    /// Same synthetic reply in three setups: without library, with the folder library, and with the
    /// folder library and an open linked list. Each setup takes in the same fixed reply.
    func testMeasureLongReplyCostInThreeSetups() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_MEASURE_LONG_REPLY_COST"] == "1" else {
            throw XCTSkip("Opt-in measurement of about two minutes")
        }
        LongReplyCost.say("LONGREPLYCOST pid \(ProcessInfo.processInfo.processIdentifier)")
        var lengths: [Int] = []
        lengths.append(try await measureLongReply(setup: 1, link: false, library: false))
        lengths.append(try await measureLongReply(setup: 2, link: false, library: true))
        lengths.append(try await measureLongReply(setup: 3, link: true, library: true))
        LongReplyCost.say("LONGREPLYCOST lengths \(lengths) equal \(Set(lengths).count == 1)")
        XCTAssertEqual(Set(lengths).count, 1, "The three setups must take in the same reply")
        XCTAssertEqual(lengths.first, LongReplyCost.pieces * LongReplyCost.piece.utf8.count)
    }

    private func measureLongReply(setup: Int, link: Bool, library useLibrary: Bool) async throws -> Int {
        let name = useLibrary ? (link ? "library-and-link" : "library") : "without-library"
        let checkpoints = LongReplyCheckpointCounter()
        var host: NativeDeviceLinkHost?
        var watcher: NativeDeviceLinkAppBinding?
        let clock = ReplyClock(now: Int64(Date().timeIntervalSince1970 * 1_000))
        defer { host?.disconnectFixture() }

        let runtime = LongReplyRuntime()
        let chat: NativeChatPaneStore
        var workspace: WorkspaceStore?
        if useLibrary {
            // On the external drive when the run script names its run folder; otherwise the temporary folder.
            let base = ProcessInfo.processInfo.environment["FUSION_LONG_REPLY_COST_ROOT"].map {
                URL(fileURLWithPath: $0, isDirectory: true)
            } ?? FileManager.default.temporaryDirectory
            let folder = base.appendingPathComponent("fusion-long-reply-cost-\(setup)-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            addTeardownBlock { try FileManager.default.removeItem(at: folder) }
            let fixture = try LibraryState(), owner = fixture.profile, project = try XCTUnwrap(fixture.projects.first)
            let store = NativeChatFolderStore(rootURL: folder, ownerID: owner)
            for index in 0..<NativeChatSyncLimits.maxChats {
                var head = NativeChatFolderMetadata(ownerID: owner, title: "Fixture \(index)",
                                                    createdAtMilliseconds: Int64(index + 1), project: project.reference)
                head.madeElsewhere = false
                _ = try await store.create(metadata: head)
            }
            let storage = NativeChatFolderThreadStorage(rootURL: folder, owner: owner,
                appendCheckpoint: { phase, transaction in
                    if phase == .logSynced, !transaction.responseStates.isEmpty { checkpoints.add() }
                })
            let chats = NativeChatLibraryService(ownerID: owner, profile: ListCostProfile(owner: owner), storage: storage)
            await chats.load()
            let space = WorkspaceStore(makeChatRuntime: { runtime },
                chatProvider: .init(kind: .ollama, providerId: "ollama", modelId: "synthetic", baseUrl: "http://127.0.0.1:3410"))
            space.nativeCloseIsProtected = { true }
            space.nativeCompositionIsClear = { true }
            space.bindChatLibrary(chats)
            let thread = try await chats.createThread()
            space.selectChat(threadID: thread.id)
            chat = try XCTUnwrap(space.chatStore(for: space.layout.focusedPaneID))
            try await waitUntil("the chat") { chat.folderThreadIsHydrated }
            workspace = space
            if link {
                let router = NativeSettingsWorkspaceRouter(activateForNotification: {})
                let binding = try makeBinding(), relay = ReconnectMockRelay(binding: binding)
                let linkHost = NativeDeviceLinkHost(storage: ReconnectMemoryStorage())
                try linkHost.useFixture(relay: relay, projects: { [.init(id: fixture.id(0), name: "Project 0", isAllowed: true)] },
                                        library: .init(isReady: { true }, load: { _ in
                    guard let heads = await chats.linkedLibraryHeads() else { return nil }
                    return .init(profile: owner, projects: [project], chatHeads: heads,
                                 activityByThreadID: router.linkedLibraryActivity(chats))
                }), start: { _, _ in throw NativePhoneRunAdmissionError(.deviceOff) })
                host = linkHost
                await linkHost.refreshProjects()
                linkHost.setProjectAllowed(fixture.id(0), allowed: true)
                relay.emit(.ready)
                let (linkID, material) = try await pairQR(host: linkHost, relay: relay, binding: binding, at: clock.now)
                let linkedPhone = LibraryPhone(relay: relay, clock: clock, linkID: linkID, material: material)
                watcher = NativeDeviceLinkAppBinding()
                watcher?.watchLibrary(chats, host: linkHost, router: router)
                clock.now = Int64(Date().timeIntervalSince1970 * 1_000)
                linkedPhone.askForProjects("catalog-v1_")
                linkedPhone.send(.catalog(.list(requestID: UUID().uuidString.lowercased(), known: nil, page: 0)))
                try await Task.sleep(for: .seconds(1))
            }
        } else {
            chat = NativeChatPaneStore(paneID: UUID(), runtime: runtime, provider: .developerDefault)
        }

        chat.draft = "Write a long synthetic reply."
        try await waitUntil("ready to send") { chat.canSend }
        LongReplyCost.say("LONGREPLYCOST setup \(setup) \(name) START pid \(ProcessInfo.processInfo.processIdentifier)")
        XCTAssertTrue(chat.send(), chat.errorMessage ?? "send failed")
        try await waitUntil("the reply") { !chat.streamingResponse.isEmpty }

        let target = LongReplyCost.pieces * LongReplyCost.piece.utf8.count
        let start = ContinuousClock.now
        var sliceStart = start, sliceCPU = Self.processorSeconds(), slice = 0
        var sliceSampled = false
        var startSampleAsked = false, endSampleAsked = false
        var sampleWindows: [(ContinuousClock.Instant, ContinuousClock.Instant)] = []
        let totalCPUStart = sliceCPU
        while true {
            let length = chat.streamingResponse.utf8.count
            let elapsed = start.duration(to: .now) / .seconds(1)
            if setup >= 2, !startSampleAsked, length > 0 {
                startSampleAsked = true
                sampleWindows.append((.now, ContinuousClock.now.advanced(by: .seconds(5))))
                LongReplyCost.say("LONGREPLYCOST setup \(setup) SAMPLE start")
            }
            if setup >= 2, !endSampleAsked, length >= target * 5 / 6 {
                endSampleAsked = true
                sampleWindows.append((.now, ContinuousClock.now.advanced(by: .seconds(5))))
                LongReplyCost.say("LONGREPLYCOST setup \(setup) SAMPLE end")
            }
            if sampleWindows.contains(where: { $0.0 <= .now && .now <= $0.1 }) { sliceSampled = true }
            if sliceStart.duration(to: .now) >= .seconds(10) {
                slice += 1
                let cpu = Self.processorSeconds()
                let from = start.duration(to: sliceStart) / .seconds(1)
                LongReplyCost.say(String(format: "LONGREPLYCOST setup %d slice %d %.1f-%.1f s: %.2f s of processor time; reply %d bytes%@",
                    setup, slice, from, from + sliceStart.duration(to: .now) / .seconds(1), cpu - sliceCPU, length,
                    sliceSampled ? "; sampled" : ""))
                sliceStart = .now; sliceCPU = cpu; sliceSampled = false
            }
            if length >= target { break }
            if !chat.isRunning && length < target {
                XCTFail("setup \(setup) stopped at \(length) of \(target) bytes")
                break
            }
            if elapsed > 150 {
                XCTFail("setup \(setup) did not reach \(target) bytes in 150 s (\(length))")
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let length = chat.streamingResponse.utf8.count
        let cpu = Self.processorSeconds() - totalCPUStart
        let wall = start.duration(to: .now) / .seconds(1)
        if sliceStart.duration(to: .now) > .milliseconds(200) {
            slice += 1
            let from = start.duration(to: sliceStart) / .seconds(1)
            LongReplyCost.say(String(format: "LONGREPLYCOST setup %d slice %d %.1f-%.1f s: %.2f s of processor time; reply %d bytes%@; partial",
                setup, slice, from, wall, Self.processorSeconds() - sliceCPU, length, sliceSampled ? "; sampled" : ""))
        }
        LongReplyCost.say(String(format: "LONGREPLYCOST setup %d %@ END: reply %d bytes; %.1f s wall; %.2f s of processor time; checkpoint saves %d",
            setup, name, length, wall, cpu, checkpoints.value))
        await runtime.finish()
        try await waitUntil("the end of the reply") { !chat.isRunning }
        if let workspace { _ = await workspace.finishNativeClose()?.value }
        withExtendedLifetime(watcher) {}
        return length
    }
}

private actor ListCostProfile: NativeDeviceProfileProviding {
    private let owner: LocalProfileID
    private var nextSequence: UInt64 = 0

    init(owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }

    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        nextSequence += 1
        return try NativeChatMutationID(sequence: nextSequence)
    }
}

/// Writes twenty pieces a second until it is told to finish.
private actor ListCostRuntime: LegacyPreparedTestRuntime {
    private var writing: Task<Void, Never>?
    private var finished = false

    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in Task { await write(continuation) } }
    }

    private func write(_ continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        continuation.yield(.accepted)
        writing = Task {
            var text = ""
            while !finished, !Task.isCancelled {
                let piece = "Some words of a long reply. "
                text += piece
                continuation.yield(.delta(piece))
                try? await Task.sleep(for: .milliseconds(50))
            }
            continuation.yield(.completed(text: text, finishReason: "stop", usage: nil))
            continuation.finish()
        }
    }

    func finish() { finished = true }
    func cancel(requestID: String) { writing?.cancel() }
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
    private var temporarilyUnavailable = false
    var retryableWriteFailure: Bool {
        get { lock.withLock { temporarilyUnavailable } }
        set { lock.withLock { temporarilyUnavailable = newValue } }
    }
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
            if temporarilyUnavailable { throw NativeDeviceLinkStorageError.unavailable }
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
    private var configuredLinksError: NativeDeviceLinkRelayError?
    var linksError: NativeDeviceLinkRelayError? {
        get { lock.withLock { configuredLinksError } }
        set { lock.withLock { configuredLinksError = newValue } }
    }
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

    func dropActiveStream(with error: (any Error)? = nil) {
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
        if let error = linksError { throw error }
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
    private var unseenAnswers: [any Error] = []
    /// The relay takes these frames, but the Mac does not learn it.
    func failAfterAccepting(_ errors: [any Error]) { lock.withLock { unseenAnswers = errors } }
    private var minute: (limit: Int, start: Int64, now: Int64, used: Int)?, overLimit = 0
    /// The real relay counts accepted messages of both ends in a fixed minute.
    func limitPerMinute(_ limit: Int, now: Int64) { lock.withLock { minute = (limit, now, now, 0) } }
    func minuteMoved(to now: Int64) { lock.withLock { minute?.now = now } }
    func countPhoneMessage() -> Bool { lock.withLock { fitsInMinute() } }
    var refusedByLimit: Int { lock.withLock { overLimit } }
    private func fitsInMinute() -> Bool {
        guard var current = minute else { return true }
        if current.now >= current.start + 60_000 { current.start = current.now; current.used = 0 }
        let fits = current.used < current.limit
        if fits { current.used += 1 } else { overLimit += 1 }
        minute = current
        return fits
    }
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
            guard fitsInMinute() else { throw NativeDeviceLinkRelayError.http(status: 429, code: .limit) }
            if let kept = keptForPhone {
                guard kept < 64 else { throw NativeDeviceLinkRelayError.http(status: 429, code: .limit) }
                keptForPhone = kept + 1
            }
            rawFrames.append((linkID, frame))
            if !unseenAnswers.isEmpty { throw unseenAnswers.removeFirst() }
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

private enum LongReplyCost {
    /// 600 pieces of 228 bytes, one piece every 50 ms: about 136.8 KB in about 30 s.
    static let pieces = 600
    static let piece = String(repeating: "Some words of a long reply. ", count: 8) + "word"

    static func say(_ line: String) {
        print(line)
        fflush(stdout)
    }
}

private final class LongReplyCheckpointCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

/// Writes a fixed number of pieces, twenty a second, then waits until it is told to finish.
private actor LongReplyRuntime: LegacyPreparedTestRuntime {
    private var writing: Task<Void, Never>?
    private var finished = false

    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in Task { await write(continuation) } }
    }

    private func write(_ continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        continuation.yield(.accepted)
        writing = Task {
            let clock = ContinuousClock()
            let started = clock.now
            var text = ""
            for index in 0..<LongReplyCost.pieces {
                if finished || Task.isCancelled { break }
                text += LongReplyCost.piece
                continuation.yield(.delta(LongReplyCost.piece))
                try? await clock.sleep(until: started.advanced(by: .milliseconds((index + 1) * 50)))
            }
            while !finished, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
            continuation.yield(.completed(text: text, finishReason: "stop", usage: nil))
            continuation.finish()
        }
    }

    func finish() { finished = true }
    func cancel(requestID: String) { writing?.cancel() }
}
