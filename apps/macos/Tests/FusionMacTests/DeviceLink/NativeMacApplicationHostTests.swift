#if DEBUG && !FUSION_RELEASE_BUILD
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeMacApplicationHostTests: XCTestCase {
    func testDisablingRetiresAnAcknowledgedStartThatHasNotRun() async throws {
        let link = try Harness()
        defer { link.host.closeMacApplication(revoked: false) }
        try link.attach()
        let id = UUID().uuidString.lowercased()
        let start = NativeDeviceLinkBody.start(runId: id, chatId: UUID().uuidString.lowercased(),
            projectId: link.fixture.projectID, mode: .askForApproval, prompt: "Do not start after turning off")
        let digest = try link.incoming(start)

        // No actor turn between receiving the request and switching the owner off.
        link.host.closeMacApplication(revoked: false)
        try link.attach()
        try link.host.receiveMacApplication(.message(start), digest: digest)
        try await link.client.reconnected()
        try await link.waitUntil { link.client.connection == .online }
        XCTAssertTrue(link.fixture.starts.isEmpty)
        XCTAssertTrue(link.outgoing.contains(.finished(runId: id, reason: .stopped)))
    }

    func testRetiringTheOnlyRecoveryNoticeKeepsTheOldReplyMarkedUnconfirmed() async throws {
        let link = try Harness()
        defer { link.host.closeMacApplication(revoked: false) }
        try link.attach()
        try await link.client.reconnected()
        try await link.waitUntil { link.client.connection == .online && !link.client.chats.isEmpty }
        let thread = link.fixture.seededThreadID.uuidString.lowercased()
        try await link.client.open(thread)
        try await link.client.send("Keep the old request", to: thread)
        try await link.waitUntil { link.client.activeRun?.started == true }
        let id = try XCTUnwrap(link.client.activeRun?.id)
        let oldReply = NativeDeviceLinkBody.reply(runId: id, text: "Old reply without a receipt")
        let notice = NativeDeviceLinkBody.error(runId: id, code: .deliveryUnconfirmed)
        var oldAttempts = 0
        var noticeAttempts = 0
        link.retireWrite = { body in
            if body == oldReply {
                oldAttempts += 1
                return true
            }
            if body == notice {
                noticeAttempts += 1
                return noticeAttempts == 1
            }
            return false
        }

        try link.fixture.emit("Old reply without a receipt", runID: id)
        try await link.waitUntil { link.outgoing.contains(.finished(runId: id, reason: .stopped)) }
        do {
            try await link.waitUntil { link.outgoing.contains(notice) }
        } catch {
            XCTFail("Retiring the notice must leave an explicit delivery status for this run")
        }
        XCTAssertEqual(oldAttempts, 1)
        XCTAssertEqual(noticeAttempts, 2)
        XCTAssertEqual(link.client.activeRun?.id, id)
        XCTAssertEqual(link.client.activeRun?.error, .deliveryUnconfirmed)
        XCTAssertFalse(link.outgoing.contains(oldReply))
    }

    func testVerifiedMacCanReadSharedHistoryAfterThePhoneProbeWindow() async throws {
        let link = try Harness()
        defer { link.host.closeMacApplication(revoked: false) }
        try link.attach()
        try await link.client.reconnected()
        try await link.waitUntil { link.client.connection == .online && !link.client.chats.isEmpty }
        let thread = link.fixture.seededThreadID.uuidString.lowercased()
        try await link.client.open(thread)
        try await link.waitUntil { link.client.history.count == 2 }

        link.now += 65_000
        try await link.client.open(thread)
        try await link.waitUntil { link.client.history.count == 2 && !link.client.isLoadingHistory }
        XCTAssertEqual(link.client.history.compactMap(\.text), ["Saved question on Cedar Mac", "Saved answer on Cedar Mac"])
    }

    func testTwoNewLinkedChatsPublishTheirOwnTitles() async throws {
        let link = try Harness()
        defer { link.host.closeMacApplication(revoked: false) }
        let prompts = ["Draft the field guide", "Review the notebook"]
        for prompt in prompts {
            let runID = UUID().uuidString.lowercased()
            let handle = try await link.fixture.start(.init(id: runID, chatID: UUID().uuidString.lowercased(),
                projectID: link.fixture.projectID, mode: .askForApproval, prompt: prompt,
                threadID: nil, linkID: link.scope.linkID), isCurrent: { true })
            try handle.begin()
            try link.fixture.finish(runID: runID)
        }
        let loaded = await link.fixture.library.load([link.fixture.projectID])
        let catalog = try XCTUnwrap(loaded)
        let newHeaders = catalog.chatHeads.filter { $0.id != link.fixture.seededThreadID }
        XCTAssertEqual(newHeaders.count, prompts.count)
        XCTAssertEqual(Set(newHeaders.map(\.displayTitle)), Set(prompts))
    }

    func testLocalPreviewCannotActivateWithoutItsExplicitFixture() {
        let links = NativeMacLinkedDevices()
        links.bind(.init(profile: LocalProfileID(), credential: nil))
        XCTAssertFalse(links.isAvailable)
        XCTAssertFalse(links.isEnabled)
        links.setEnabled(true)
        XCTAssertFalse(links.isEnabled)
        XCTAssertNil(links.client)
        XCTAssertTrue(links.projects.isEmpty)
    }

    func testMacProjectSharingDefaultsOffAndRestoresOnlySavedChoices() throws {
        let link = try Harness()
        defer { link.host.closeMacApplication(revoked: false) }
        try link.attach(sharedProjects: nil)
        XCTAssertTrue(link.host.macSharedProjectIDs.isEmpty)
        try link.host.updateMacShares([link.fixture.projectID])
        XCTAssertEqual(link.host.macSharedProjectIDs, [link.fixture.projectID])

        link.host.closeMacApplication(revoked: false)
        XCTAssertTrue(link.host.macSharedProjectIDs.isEmpty)
        try link.attach(sharedProjects: nil)
        XCTAssertEqual(link.host.macSharedProjectIDs, [link.fixture.projectID])
        try link.host.updateMacShares([])
        link.host.closeMacApplication(revoked: false)
        try link.attach(sharedProjects: nil)
        XCTAssertTrue(link.host.macSharedProjectIDs.isEmpty)
    }

    @MainActor private final class Harness {
        let host: NativeDeviceLinkHost
        let fixture: NativeMacLinkedChatProofFixture
        let scope: NativeDeviceLinkHost.MacApplicationScope
        var now: Int64 = 1_790_000_000_000
        private var digestIndex: UInt8 = 0
        var outgoing: [NativeDeviceLinkBody] = []
        var retireWrite: ((NativeDeviceLinkBody) -> Bool)?
        lazy var client = NativeMacLinkedChatClient(now: { [weak self] in self?.now ?? 1_790_000_000_000 },
            isAuthorized: { [weak self] in self != nil }) { [weak self] body in
                guard let self else { throw CancellationError() }
                _ = try self.incoming(body)
            }

        init() throws {
            let owner = LocalProfileID()
            let issuer = try NativeIssuer("https://linked-host.example.test")
            scope = .init(linkID: NativeDeviceLinkCrypto.base64url(Data(repeating: 1, count: 24)),
                binding: .init(issuer: issuer, sessionID: UUID(),
                    accountBinding: NativeDeviceLinkCrypto.accountBinding(issuer: issuer.rawValue, ownerID: "synthetic-owner")),
                localKey: NativeDeviceLinkCrypto.base64url(Data(repeating: 2, count: 32)),
                peerKey: NativeDeviceLinkCrypto.base64url(Data(repeating: 3, count: 32)))
            fixture = .init(name: "Cedar Mac", profileID: owner)
            let time = Clock()
            host = .init(storage: MemoryStorage(), now: { time.value })
            time.read = { [weak self] in self?.now ?? 1_790_000_000_000 }
        }

        func attach() throws { try attach(sharedProjects: [fixture.projectID]) }

        func attach(sharedProjects: Set<String>?) throws {
            try host.bindMacApplication(scope: scope, owner: fixture.profileID, peerName: "Juniper Mac",
                sharedProjects: sharedProjects, isCurrent: { [weak self] in self != nil }, write: { [weak self] body, _ in
                    guard let self else { throw CancellationError() }
                    if self.retireWrite?(body) == true { throw NativeMacPeerRecoveryFailure.hostDeliveryUnconfirmed }
                    self.outgoing.append(body)
                    try await self.client.receive(body)
                }, projects: fixture.projects, models: fixture.models, library: fixture.library, start: fixture.start)
        }

        @discardableResult
        func incoming(_ body: NativeDeviceLinkBody) throws -> Data {
            digestIndex += 1
            let digest = Data(repeating: digestIndex, count: 32)
            try host.receiveMacApplication(.message(body), digest: digest)
            return digest
        }

        func waitUntil(_ condition: @MainActor () -> Bool) async throws {
            let until = ContinuousClock.now + .seconds(4)
            while !condition() {
                guard ContinuousClock.now < until else { throw TestFailure.timedOut }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        enum TestFailure: Error { case timedOut }
    }

    @MainActor private final class Clock {
        var read: () -> Int64 = { 1_790_000_000_000 }
        var value: Int64 { read() }
    }

    private final class MemoryStorage: NativeDeviceLinkSecretStorage, @unchecked Sendable {
        private let lock = NSLock()
        private var bytes: Data?
        func load() throws -> Data? { lock.withLock { bytes } }
        func save(_ data: Data) throws { lock.withLock { bytes = data } }
        func delete() throws { lock.withLock { bytes = nil } }
        func replace(_ data: Data, expected: Data?) throws {
            try lock.withLock {
                guard bytes == expected else { throw NativeDeviceLinkStorageError.recordChanged }
                bytes = data
            }
        }
    }
}
#endif
