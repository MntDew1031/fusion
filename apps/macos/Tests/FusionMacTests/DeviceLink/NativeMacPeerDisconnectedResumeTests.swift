#if DEBUG && !FUSION_RELEASE_BUILD
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeMacPeerDisconnectedResumeTests: XCTestCase {
    func testDisconnectedJoinedBootstrapRestoresResumeBeforePauseWriteCommits() async throws {
        try await assertResume(serverCommitted: false)
    }

    func testDisconnectedJoinedBootstrapRestoresResumeAfterPauseWriteCommits() async throws {
        try await assertResume(serverCommitted: true)
    }

    private func assertResume(serverCommitted: Bool) async throws {
        let fixture = try makeFixture()
        let bootstrap = try NativeMacPeerLocalBootstrap.disconnected(joinedProofGrant: fixture.grant)
        defer { bootstrap.close() }
        do {
            _ = try await bootstrap.links()
            XCTFail("The real disconnected joined guest must have no Classic transport")
        } catch let error as NativeDeviceLinkRelayError {
            XCTAssertEqual(error, .streamInterrupted)
        }
        let before = try fixture.open().load(binding: bootstrap.binding)
        let web = DisconnectedResumeWeb(binding: bootstrap.binding, installationID: fixture.installation,
                                        serverCommitted: serverCommitted)
        let peer = try makePeer(bootstrap, recovery: fixture.open())
        defer { peer.suspendWorkspaceLink() }
        try peer.configureWebFallback(web)
        var restoreFailure: Error?
        do { try await peer.restore() } catch { restoreFailure = error }

        // Both durable sides of the attempted Off must reconcile once, before
        // Classic validation, without discarding the original protected pair.
        let paused = try fixture.open().load(binding: bootstrap.binding)
        XCTAssertEqual(paused.paired, before.paired)
        XCTAssertEqual(paused.session, before.session)
        XCTAssertEqual(paused.installation, before.installation)
        XCTAssertEqual(paused.webEnrollment, .active)
        XCTAssertEqual(paused.homeNetworkAllowed, false)
        XCTAssertEqual(paused.fusionWebAllowed, false)
        XCTAssertEqual(paused.webPauseConfirmedPaused, true)
        XCTAssertNil(paused.webPauseIntent)
        let offWrites = await web.writes
        XCTAssertEqual(offWrites, serverCommitted ? [] : [true])
        let beforeResumeFrames = await web.frames
        XCTAssertTrue(beforeResumeFrames.isEmpty)
        XCTAssertNil(peer.linkedID)
        XCTAssertFalse(peer.canCarryApplication)
        guard peer.canManageSavedWebPause else {
            XCTFail("The saved joined pair must offer Resume after Off reconciliation; restore failed: \(String(describing: restoreFailure))")
            return
        }
        XCTAssertNil(restoreFailure)
        XCTAssertEqual(peer.webFallbackDisplayState, .off)

        try peer.setFusionWebAllowed(true)
        try await peer.retryFusionWebPause()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await web.frames.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let frames = await web.frames
        XCTAssertEqual(frames.count, 1, "Resume sends only the fresh peer hello")
        if let frame = frames.first {
            XCTAssertEqual(frame.linkID, before.paired.linkId)
            XCTAssertEqual(try NativeMacPeerSessionWire.decode(frame.text).kind, .hello)
        }
        let resumed = try fixture.open().load(binding: bootstrap.binding)
        XCTAssertEqual(resumed.paired, before.paired)
        XCTAssertEqual(resumed.session, before.session)
        XCTAssertEqual(resumed.installation, before.installation)
        XCTAssertEqual(resumed.webEnrollment, .active)
        XCTAssertEqual(resumed.homeNetworkAllowed, false)
        XCTAssertEqual(resumed.fusionWebAllowed, true)
        XCTAssertEqual(resumed.webPauseConfirmedPaused, false)
        XCTAssertNil(resumed.webPauseIntent)
        let writes = await web.writes
        XCTAssertEqual(writes, serverCommitted ? [false] : [true, false])
        XCTAssertNil(peer.linkedID, "Resume is not the peer's fresh session proof")
        XCTAssertFalse(peer.canCarryApplication)
        do {
            try await peer.send(.listProjects(requestId: "must-wait-for-peer-proof"))
            XCTFail("Application traffic escaped the restored-session fence")
        } catch let error as NativeMacPeerLink.Failure {
            XCTAssertEqual(error, .notPaired)
        }
        let afterApplication = await web.frames
        XCTAssertEqual(afterApplication.count, frames.count)
    }

    func testOrdinaryClassicStreamInterruptedDoesNotGainPausedRestoreAuthority() async throws {
        let fixture = try makeFixture()
        let binding = try NativeMacPeerLocalBootstrap.joinedProofBinding(fixture.grant)
        let peer = try makePeer(InterruptedResumeClassic(binding: binding), recovery: fixture.open())
        defer { peer.suspendWorkspaceLink() }
        try peer.configureWebFallback(DisconnectedResumeWeb(binding: binding,
            installationID: fixture.installation, serverCommitted: true))
        do { try await peer.restore(); XCTFail("An ordinary interrupted relay cannot grant bootstrap recovery") }
        catch let error as NativeDeviceLinkRelayError { XCTAssertEqual(error, .streamInterrupted) }
        XCTAssertFalse(peer.canManageSavedWebPause)
        XCTAssertFalse(peer.canCarryApplication)
    }

    func testDisconnectedJoinedBootstrapRetainsIdentityEnrollmentAndPreferenceFences() async throws {
        for refusal in ["session", "enrollment", "preference", "revoked"] {
            let fixture = try makeFixture()
            let store = fixture.open()
            let binding = try NativeMacPeerLocalBootstrap.joinedProofBinding(fixture.grant)
            _ = try store.load(binding: binding)
            if refusal != "session" {
                try store.change {
                    $0.webPauseIntent = nil
                    $0.webPauseConfirmedPaused = true
                    if refusal == "enrollment" { $0.webEnrollment = .pending }
                    if refusal == "preference" { $0.fusionWebAllowed = nil }
                    if refusal == "revoked" { $0.revoked = true }
                }
            }
            let grant = refusal == "session" ? try makeGrant() : fixture.grant
            let bootstrap = try NativeMacPeerLocalBootstrap.disconnected(joinedProofGrant: grant)
            defer { bootstrap.close() }
            let web = DisconnectedResumeWeb(binding: bootstrap.binding,
                installationID: fixture.installation, serverCommitted: true)
            let peer = try makePeer(bootstrap, recovery: fixture.open())
            defer { peer.suspendWorkspaceLink() }
            try peer.configureWebFallback(web)
            do { try await peer.restore(); XCTFail("Restore accepted invalid \(refusal)") }
            catch { }
            XCTAssertFalse(peer.canManageSavedWebPause, refusal)
            XCTAssertFalse(peer.canCarryApplication, refusal)
            let writes = await web.writes
            let frames = await web.frames
            XCTAssertTrue(writes.isEmpty, refusal)
            XCTAssertTrue(frames.isEmpty, refusal)
        }
    }

    private func makePeer(_ relay: any NativeDeviceLinkRelaying,
                          recovery: NativeMacPeerRecoveryStore) throws -> NativeMacPeerLink {
        try XCTUnwrap(NativeMacPeerLink(enabled: true, relay: relay, recovery: recovery,
            host: { _ in XCTFail("Unexpected host delivery") }, controller: { _ in XCTFail("Unexpected reply") }))
    }

    private func makeGrant() throws -> NativeSessionGrant {
        let account = try NativeAccount(ownerId: "fusion-disconnected-resume-fixture", displayName: "Fixture",
                                        email: "joined-mac-fixture@example.test")
        let session = try NativeSession(issuer: NativeIssuer("https://127.0.0.1:3410"), sessionId: UUID(), account: account,
            expiresAt: Date().addingTimeInterval(3_600), capabilities: NativeCapability.allCases, consentScopes: [.deviceLink])
        return NativeSessionGrant(session: session,
            accessToken: try NativeAccessToken("fna1_" + String(repeating: "A", count: 43)))
    }

    private func makeFixture() throws -> DisconnectedResumeFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fusion-disconnected-resume-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let fixture = DisconnectedResumeFixture(root: root, grant: try makeGrant())
        let binding = try NativeMacPeerLocalBootstrap.joinedProofBinding(fixture.grant)
        let material = NativeDeviceLinkMaterial(origin: binding.issuer.rawValue, accountBinding: binding.accountBinding,
            linkId: String(repeating: "c", count: 32),
            localPublicKey: NativeDeviceLinkCrypto.base64url(Data(repeating: 1, count: 32)),
            peerPublicKey: NativeDeviceLinkCrypto.base64url(Data(repeating: 2, count: 32)),
            sendKey: Data(repeating: 3, count: 32), receiveKey: Data(repeating: 4, count: 32))
        let store = fixture.open()
        try store.create(material: material, binding: binding, role: .guest)
        try store.change {
            $0.webEnrollment = .active
            $0.homeNetworkAllowed = false
            $0.fusionWebAllowed = false
            $0.webPauseConfirmedPaused = false
            $0.webPauseIntent = .init(generation: UUID(), paused: true, attemptedRevision: 0)
        }
        return fixture
    }
}

@MainActor private struct DisconnectedResumeFixture {
    let root: URL
    let grant: NativeSessionGrant
    let installation = UUID()
    func open() -> NativeMacPeerRecoveryStore {
        NativeMacPeerRecoveryStore(installation: installation,
            profile: DisconnectedResumeFile(url: root.appendingPathComponent("profile")),
            witness: DisconnectedResumeFile(url: root.appendingPathComponent("protected-witness")))
    }
}
private struct DisconnectedResumeFile: NativeDeviceLinkSecretStorage {
    let url: URL
    func load() throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }
    func save(_ data: Data) throws { try data.write(to: url, options: .atomic) }
    func delete() throws { try FileManager.default.removeItem(at: url) }
}

private actor DisconnectedResumeWeb: NativeMacPeerWebFallbackRelaying {
    struct Frame: Sendable { let linkID: String; let text: String }
    nonisolated let binding: NativeDeviceLinkBinding
    nonisolated let installationID: UUID
    nonisolated let isAdvertised = true
    nonisolated let supportsPause = true
    private var paused: Bool
    private var revision: UInt64
    private(set) var writes: [Bool] = []
    private(set) var frames: [Frame] = []
    init(binding: NativeDeviceLinkBinding, installationID: UUID, serverCommitted: Bool) {
        self.binding = binding; self.installationID = installationID
        paused = serverCommitted; revision = serverCommitted ? 1 : 0
    }
    private var view: NativeMacPeerWebPauseView {
        .init(local: .init(paused: paused, revision: revision), peer: .init(paused: false, revision: 0))
    }
    func prepare(linkID: String, role: NativeMacPeerWebFallbackRole, ticket: String) async throws -> NativeMacPeerWebFallbackState { .active }
    func approve(linkID: String, hostTicket: String, guestTicket: String) async throws -> NativeMacPeerWebFallbackState { .active }
    func status(linkID: String) async throws -> NativeMacPeerWebFallbackState { .active }
    func pauseStatus(linkID: String) async throws -> NativeMacPeerWebPauseStatus { .active(view) }
    func setPause(linkID: String, paused: Bool, expectedRevision: UInt64) async throws -> NativeMacPeerWebPauseWriteResult {
        writes.append(paused)
        guard revision == expectedRevision else { return .conflict(view) }
        self.paused = paused; revision += 1
        return .applied(view)
    }
    func send(linkID: String, frame: String) async throws -> String {
        guard !paused else { throw NativeMacPeerWebPauseError.paused }
        frames.append(.init(linkID: linkID, text: frame))
        return UUID().uuidString.lowercased()
    }
    func receive(linkID: String, waitMilliseconds: Int) async throws -> [NativeMacPeerWebFallbackEvent] {
        throw NativeDeviceLinkRelayError.transportUnavailable
    }
    func acknowledge(linkID: String, id: String) async throws {}
    func revoke(linkID: String) async throws {}
}

private struct InterruptedResumeClassic: NativeDeviceLinkRelaying {
    let binding: NativeDeviceLinkBinding
    let supportsMacPeers = true
    func receive(_ event: @escaping @Sendable (NativeDeviceLinkEvent) async throws -> Void) async throws { throw NativeDeviceLinkRelayError.streamInterrupted }
    func offer() async throws -> NativeDeviceLinkOffer { throw NativeDeviceLinkRelayError.streamInterrupted }
    func links() async throws -> [NativeDeviceLinkRelayLink] { throw NativeDeviceLinkRelayError.streamInterrupted }
    func send(linkID: String, frame: String) async throws { throw NativeDeviceLinkRelayError.streamInterrupted }
    func confirm(linkID: String) async throws -> Bool { throw NativeDeviceLinkRelayError.streamInterrupted }
    func acknowledge(id: String) async throws {}
    func revoke(linkID: String) async throws {}
}
#endif
