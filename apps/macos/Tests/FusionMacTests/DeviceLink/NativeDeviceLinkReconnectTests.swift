import CryptoKit
import Foundation
import FusionCore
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

    // MARK: - Helpers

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
                        binding: NativeDeviceLinkBinding) async throws -> (String, NativeDeviceLinkMaterial) {
        let offerID = NativeDeviceLinkCrypto.base64url(Data(repeating: 0x37, count: 24))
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
        try await waitUntil("Mac confirmed pairing") { relay.confirmCalls >= 1 }
        relay.listedLinks = [offerID]
        relay.emit(.linked(id: UUID().uuidString.lowercased(), linkID: offerID))
        try await waitUntil("Phone online") { host.phones.first?.connectionStatus == .online }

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

    private func waitUntil(_ label: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<250 {
            if predicate() { return }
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
    func load() throws -> Data? { lock.withLock { data } }
    func save(_ bytes: Data) throws { lock.withLock { data = bytes } }
    func delete() throws { lock.withLock { data = nil } }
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
    private var outcomes: [StreamOutcome] = []
    var queuedStreamOutcomes: [StreamOutcome] {
        get { lock.withLock { outcomes } }
        set { lock.withLock { outcomes = newValue } }
    }
    var nextOffer: NativeDeviceLinkOffer?
    var listedLinks: [String] = []
    var failLinksRemaining = 0
    private(set) var confirmCalls = 0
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
        lock.withLock { rawFrames.removeAll() }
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
            let pending = buffered
            buffered.removeAll()
            return outcome != nil ? [.ready] + pending : pending
        }
        defer {
            lock.withLock {
                if continuation != nil { continuation = nil }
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

    func send(linkID: String, frame: String) async throws {
        lock.withLock { rawFrames.append((linkID, frame)) }
    }

    func confirm(linkID: String) async throws -> Bool {
        lock.withLock { confirmCalls += 1 }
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
