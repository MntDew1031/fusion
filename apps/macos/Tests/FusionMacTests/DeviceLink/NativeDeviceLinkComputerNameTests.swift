import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeDeviceLinkComputerNameTests: XCTestCase {
    private let now: Int64 = 1_760_000_000_000

    func testNameWaitsForConfirmationThenUsesOnlyEncryptedFramesAndResendsOnRename() async throws {
        let binding = try makeBinding()
        let relay = ComputerNameRelay(binding: binding)
        let storage = ComputerNameStorage()
        var setting = "  Alpine MacBook  "
        let names = NativeDeviceLinkNames(readComputerName: { setting })
        let host = NativeDeviceLinkHost(storage: storage, names: names, now: { self.now })
        defer { host.disconnectFixture() }
        try host.useFixture(relay: relay, projects: {
            [.init(id: "project", name: "Synthetic Project", isAllowed: true)]
        }, start: { _, _ in throw NativePhoneRunAdmissionError(.deviceOff) })
        await host.refreshProjects()
        host.setProjectAllowed("project", allowed: true)
        relay.emit(.ready)

        let offerID = NativeDeviceLinkCrypto.base64url(Data(repeating: 0x42, count: 24))
        relay.nextOffer = .init(linkID: offerID, accountBinding: binding.accountBinding,
                                expiresAt: Date(timeIntervalSince1970: Double(now + 180_000) / 1_000))
        host.beginPairing()
        try await waitUntil("QR offer") { host.pairing?.id == offerID }
        let presentation = try XCTUnwrap(host.pairing)
        let qrPayload = try XCTUnwrap(presentation.qrPayload)
        XCTAssertFalse(qrPayload.contains("Alpine"))
        XCTAssertFalse(try XCTUnwrap(presentation.code).contains("Alpine"))
        let qr = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(qrPayload.utf8)) as? [String: Any])
        XCTAssertNil(qr["name"])
        XCTAssertNil(qr["computerName"])

        let phoneKey = Curve25519.KeyAgreement.PrivateKey()
        let deviceKey = try NativeDeviceLinkCrypto.decodeBase64url(try XCTUnwrap(qr["devicePublicKey"] as? String), expectedLength: 32)
        let secret = try NativeDeviceLinkCrypto.decodeBase64url(try XCTUnwrap(qr["secret"] as? String), expectedLength: 16)
        let transcript = NativeDeviceLinkCrypto.transcript(mode: "qr", origin: binding.issuer.description,
            accountBinding: binding.accountBinding, offerId: offerID, deviceKey: deviceKey,
            phoneKey: phoneKey.publicKey.rawRepresentation)
        let root = try NativeDeviceLinkCrypto.root(identity: phoneKey, phoneKey: deviceKey,
            transcript: transcript, qrSecret: secret)
        let proof = NativeDeviceLinkCrypto.proof(root: root, transcript: transcript, role: "qr-phone-confirmation")
        let proofJSON: [String: Any] = [
            "type": "qr-phone-proof", "offerId": offerID,
            "phonePublicKey": NativeDeviceLinkCrypto.base64url(phoneKey.publicKey.rawRepresentation),
            "mac": NativeDeviceLinkCrypto.base64url(proof),
        ]
        let proofFrame = NativeDeviceLinkCrypto.base64url(try JSONSerialization.data(withJSONObject: proofJSON))
        XCTAssertFalse(proofFrame.contains("Alpine"))
        relay.emit(.frame(id: UUID().uuidString, linkID: offerID, frame: proofFrame))
        try await waitUntil("proof sent before confirmation") { relay.confirmCalls == 1 }
        XCTAssertEqual(relay.frames.count, 1) // Pairing proof only.
        let deviceProof = try NativeDeviceLinkCrypto.decodeBase64url(try XCTUnwrap(relay.frames.first?.frame))
        let proofFields = try NativeDeviceLinkWire.parseObject(deviceProof)
        XCTAssertEqual(Set(proofFields.keys), ["type", "offerId", "mac"])

        // The phone endpoint derives keys from the QR, independently of the host's saved state.
        func key(_ role: String) -> Data {
            NativeDeviceLinkCrypto.key(root: root, transcript: transcript, role: role)
                .withUnsafeBytes { Data($0) }
        }
        let phone = NativeDeviceLinkMaterial(origin: binding.issuer.description,
            accountBinding: binding.accountBinding, linkId: offerID,
            localPublicKey: NativeDeviceLinkCrypto.base64url(phoneKey.publicKey.rawRepresentation),
            peerPublicKey: try XCTUnwrap(qr["devicePublicKey"] as? String),
            sendKey: key("phone-to-device"), receiveKey: key("device-to-phone"))

        relay.emit(.linked(id: UUID().uuidString, linkID: offerID))
        try await waitUntil("name after linked event") { relay.frames.count == 2 }
        XCTAssertEqual(try NativeDeviceLinkEnvelope.open(relay.frames[1].frame, expectedCounter: 1,
            now: now, material: phone), .message(.computerName(name: "Alpine MacBook")))
        XCTAssertEqual(relay.frames.map(\.linkID), [offerID, offerID])
        assertRelayFramesHideName(relay.frames, names: ["Alpine MacBook"])

        relay.emit(.linked(id: UUID().uuidString, linkID: offerID))
        names.refresh()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(relay.frames.count, 2)

        setting = "Renamed Mac"
        names.refresh()
        try await waitUntil("renamed computer name") { relay.frames.count == 3 }
        XCTAssertEqual(try NativeDeviceLinkEnvelope.open(relay.frames[2].frame, expectedCounter: 2,
            now: now, material: phone), .message(.computerName(name: "Renamed Mac")))
        assertRelayFramesHideName(relay.frames, names: ["Alpine MacBook", "Renamed Mac"])

        // The next project response proves that the name frames occupied exactly two counters.
        let request = try NativeDeviceLinkEnvelope.seal(.listProjects(requestId: "after-rename"),
            counter: 1, timestamp: now, material: phone)
        relay.emit(.frame(id: UUID().uuidString, linkID: offerID, frame: request))
        try await waitUntil("project response") { relay.frames.count == 4 }
        XCTAssertEqual(try NativeDeviceLinkEnvelope.open(relay.frames[3].frame, expectedCounter: 3,
            now: now, material: phone), .message(.projects(requestId: "after-rename",
                projects: [.init(id: "project", name: "Synthetic Project")])))
        assertRelayFramesHideName(relay.frames, names: ["Alpine MacBook", "Renamed Mac"])

        // A 496-format reader drops the unknown authenticated body and advances its counter.
        var legacyCounter: UInt64 = 1
        XCTAssertNil(try legacyProjects(relay.frames[1].frame, nextCounter: &legacyCounter, phone: phone))
        XCTAssertNil(try legacyProjects(relay.frames[2].frame, nextCounter: &legacyCounter, phone: phone))
        XCTAssertEqual(try legacyProjects(relay.frames[3].frame, nextCounter: &legacyCounter, phone: phone),
            ["Synthetic Project"])
        XCTAssertEqual(legacyCounter, 4)
    }

    func testNameIsBoundedAtWholeGraphemesAndControlsCannotReachWire() throws {
        let raw = "  " + String(repeating: "😀", count: 19) + "e\u{301}" + "😀\u{0007}\u{202E}  "
        let normalized = try XCTUnwrap(NativeDeviceLinkNames.normalizedComputerName(raw))
        XCTAssertEqual(normalized, String(repeating: "😀", count: 19) + "e\u{301}")
        XCTAssertLessThanOrEqual(normalized.utf8.count, 80)
        XCTAssertFalse(normalized.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) })
        XCTAssertThrowsError(try NativeDeviceLinkBody.computerName(name: "bad\u{0007}name").json())
        XCTAssertThrowsError(try NativeDeviceLinkBody.parse(["type": "computerName", "name": "bad\u{0007}name"]))
        XCTAssertThrowsError(try NativeDeviceLinkBody.parse(["type": "computerName", "name": String(repeating: "x", count: 81)]))
    }

    func test496FormatSavedLinkRestartsWithoutPairingAndPreservesChannelCounters() async throws {
        let binding = try makeBinding()
        let linkID = NativeDeviceLinkCrypto.base64url(Data(repeating: 0x51, count: 24))
        let macPublic = NativeDeviceLinkCrypto.base64url(Data(repeating: 0x52, count: 32))
        let phonePublic = NativeDeviceLinkCrypto.base64url(Data(repeating: 0x53, count: 32))
        let deviceToPhone = Data(repeating: 0x54, count: 32)
        let phoneToDevice = Data(repeating: 0x55, count: 32)
        let oldMaterial: [String: Any] = [
            "origin": binding.issuer.description, "accountBinding": binding.accountBinding,
            "linkId": linkID, "localPublicKey": macPublic, "peerPublicKey": phonePublic,
            "sendKey": deviceToPhone.base64EncodedString(),
            "receiveKey": phoneToDevice.base64EncodedString(),
        ]
        // Handwritten 496 state: no computer-name digest, model feature, or new schema keys.
        let saved: [String: Any] = [
            "identity": NativeDeviceLinkPairing.newIdentity().base64EncodedString(),
            "enabled": true, "ceiling": "askForApproval", "projects": ["project"],
            "links": [linkID: [
                "material": oldMaterial, "session": binding.sessionID.uuidString,
                "date": Date(timeIntervalSince1970: Double(now) / 1_000).timeIntervalSinceReferenceDate,
                "name": "Existing iPhone", "confirmed": true, "proofSent": false,
                "sendCounter": 7, "receiveCounter": 11,
                "receivedDigests": [], "outbox": [], "admittedRuns": [], "threads": [:],
            ]],
            "revocations": [], "approvals": [],
        ]
        let storage = ComputerNameStorage()
        try storage.save(JSONSerialization.data(withJSONObject: saved))
        let relay = ComputerNameRelay(binding: binding)
        var setting = "Restored Mac"
        let names = NativeDeviceLinkNames(readComputerName: { setting })
        let host = NativeDeviceLinkHost(storage: storage, names: names, now: { self.now })
        defer { host.disconnectFixture() }
        try host.useFixture(relay: relay, projects: {
            [.init(id: "project", name: "Synthetic Project", isAllowed: true)]
        }, start: { _, _ in throw NativePhoneRunAdmissionError(.deviceOff) })
        relay.emit(.ready)
        try await waitUntil("restored link and first name") {
            host.phones.map(\.id) == [linkID] && relay.frames.count == 1
        }
        XCTAssertEqual(relay.offerCalls, 0)
        XCTAssertEqual(relay.confirmCalls, 0)
        XCTAssertEqual(host.phones.first?.name, "Existing iPhone")
        let phone = NativeDeviceLinkMaterial(origin: binding.issuer.description,
            accountBinding: binding.accountBinding, linkId: linkID,
            localPublicKey: phonePublic, peerPublicKey: macPublic,
            sendKey: phoneToDevice, receiveKey: deviceToPhone)
        XCTAssertEqual(try NativeDeviceLinkEnvelope.open(relay.frames[0].frame, expectedCounter: 7,
            now: now, material: phone), .message(.computerName(name: "Restored Mac")))
        var legacyCounter: UInt64 = 7
        XCTAssertNil(try legacyProjects(relay.frames[0].frame, nextCounter: &legacyCounter, phone: phone))
        let request = try NativeDeviceLinkEnvelope.seal(.listProjects(requestId: "old-phone-request"),
            counter: 11, timestamp: now, material: phone)
        relay.emit(.frame(id: UUID().uuidString, linkID: linkID, frame: request))
        try await waitUntil("old linked phone project reply") { relay.frames.count == 2 }
        XCTAssertEqual(try legacyProjects(relay.frames[1].frame, nextCounter: &legacyCounter, phone: phone),
            ["Synthetic Project"])
        XCTAssertEqual(host.phones.map(\.id), [linkID])
        XCTAssertEqual(relay.offerCalls, 0)
        assertRelayFramesHideName(relay.frames, names: ["Restored Mac"])

        try await waitUntil("persisted outbox drained") { storage.outboxIsEmpty(linkID) }
        host.disconnectFixture()
        let sameNameRelay = ComputerNameRelay(binding: binding)
        let sameName = NativeDeviceLinkHost(storage: storage,
            names: NativeDeviceLinkNames(readComputerName: { setting }), now: { self.now })
        defer { sameName.disconnectFixture() }
        try sameName.useFixture(relay: sameNameRelay, projects: { [] },
                                start: { _, _ in throw NativePhoneRunAdmissionError(.deviceOff) })
        sameNameRelay.emit(.ready)
        let nextRequest = try NativeDeviceLinkEnvelope.seal(.listProjects(requestId: "unchanged-name"),
            counter: 12, timestamp: now, material: phone)
        sameNameRelay.emit(.frame(id: UUID().uuidString, linkID: linkID, frame: nextRequest))
        try await waitUntil("restored digest skips a duplicate name") { sameNameRelay.frames.count >= 1 }
        XCTAssertEqual(try NativeDeviceLinkEnvelope.open(sameNameRelay.frames[0].frame, expectedCounter: 9,
            now: now, material: phone), .message(.projects(requestId: "unchanged-name", projects: [])))
        try await waitUntil("reopened outbox drained") { storage.outboxIsEmpty(linkID) }
        sameName.disconnectFixture()

        setting = "Renamed while offline"
        let renamedRelay = ComputerNameRelay(binding: binding)
        let renamed = NativeDeviceLinkHost(storage: storage,
            names: NativeDeviceLinkNames(readComputerName: { setting }), now: { self.now })
        defer { renamed.disconnectFixture() }
        try renamed.useFixture(relay: renamedRelay, projects: { [] },
                               start: { _, _ in throw NativePhoneRunAdmissionError(.deviceOff) })
        renamedRelay.emit(.ready)
        try await waitUntil("offline rename announced on relaunch") { renamedRelay.frames.count == 1 }
        XCTAssertEqual(try NativeDeviceLinkEnvelope.open(renamedRelay.frames[0].frame, expectedCounter: 10,
            now: now, material: phone), .message(.computerName(name: "Renamed while offline")))
        XCTAssertEqual(renamedRelay.offerCalls, 0)
    }

    private func legacyProjects(_ frame: String, nextCounter: inout UInt64,
                                phone: NativeDeviceLinkMaterial) throws -> [String]? {
        // Model the 496 reader's authenticated counter check without calling the
        // current body parser, which knows about computerName.
        let bytes = try NativeDeviceLinkCrypto.decodeBase64url(frame)
        var bigEndian = nextCounter.bigEndian
        var nonceBytes = Data(repeating: 0, count: 4)
        withUnsafeBytes(of: &bigEndian) { nonceBytes.append(contentsOf: $0) }
        let box = try ChaChaPoly.SealedBox(nonce: ChaChaPoly.Nonce(data: nonceBytes),
            ciphertext: bytes.dropLast(16), tag: bytes.suffix(16))
        let aadFields = ["fusion-device-link-envelope-v1", phone.origin, phone.accountBinding,
                         phone.linkId, phone.peerPublicKey, phone.localPublicKey]
        let aad = Data(("[" + aadFields.map(NativeDeviceLinkWire.quoted).joined(separator: ",") + "]").utf8)
        let plaintext = try ChaChaPoly.open(box, using: SymmetricKey(data: phone.receiveKey), authenticating: aad)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: plaintext) as? [String: Any])
        XCTAssertEqual(object["counter"] as? String, String(nextCounter))
        nextCounter += 1
        let body = try XCTUnwrap(object["body"] as? [String: Any])
        guard body["type"] as? String == "projects" else { return nil }
        let rows = try XCTUnwrap(body["projects"] as? [[String: Any]])
        return rows.compactMap { $0["name"] as? String }
    }

    private func assertRelayFramesHideName(_ frames: [(linkID: String, frame: String)], names: [String],
                                           file: StaticString = #filePath, line: UInt = #line) {
        for item in frames {
            let visible = "{\"linkId\":\"\(item.linkID)\",\"frame\":\"\(item.frame)\"}"
            for name in names { XCTAssertFalse(visible.contains(name), file: file, line: line) }
            let object = try? NativeDeviceLinkWire.parseObject(Data(visible.utf8))
            XCTAssertEqual(Set(object?.keys.map { $0 } ?? []), ["linkId", "frame"], file: file, line: line)
        }
    }

    private func makeBinding() throws -> NativeDeviceLinkBinding {
        let issuer = try NativeIssuer("https://fusion-name-test.example.test")
        let digest = Data(SHA256.hash(data: Data("synthetic-owner".utf8)))
        return .init(issuer: issuer, sessionID: UUID(),
            accountBinding: "fdla1_" + NativeDeviceLinkCrypto.base64url(digest))
    }

    private func waitUntil(_ description: String, condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !condition() {
            if Date() >= deadline { XCTFail("Timed out waiting for \(description)"); return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private final class ComputerNameStorage: NativeDeviceLinkSecretStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    func load() throws -> Data? { lock.withLock { data } }
    func save(_ data: Data) throws { lock.withLock { self.data = data } }
    func replace(_ data: Data, expected: Data?) throws { lock.withLock { self.data = data } }
    func delete() throws { lock.withLock { data = nil } }

    func outboxIsEmpty(_ linkID: String) -> Bool {
        lock.withLock {
            guard let data, let state = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let links = state["links"] as? [String: [String: Any]],
                  let outbox = links[linkID]?["outbox"] as? [String] else { return false }
            return outbox.isEmpty
        }
    }
}

@MainActor
private final class ComputerNameRelay: NativeDeviceLinkRelaying {
    let binding: NativeDeviceLinkBinding
    private var continuation: AsyncThrowingStream<NativeDeviceLinkEvent, any Error>.Continuation?
    private var queued: [NativeDeviceLinkEvent] = []
    var nextOffer: NativeDeviceLinkOffer?
    private(set) var confirmCalls = 0
    private(set) var offerCalls = 0
    private(set) var frames: [(linkID: String, frame: String)] = []

    init(binding: NativeDeviceLinkBinding) { self.binding = binding }
    func emit(_ event: NativeDeviceLinkEvent) {
        if let continuation { continuation.yield(event) }
        else { queued.append(event) }
    }
    func receive(_ event: @escaping @Sendable (NativeDeviceLinkEvent) async throws -> Void) async throws {
        let stream = AsyncThrowingStream<NativeDeviceLinkEvent, any Error> { next in
            continuation = next
            for item in queued { next.yield(item) }
            queued.removeAll()
        }
        for try await item in stream { try await event(item) }
    }
    func offer() async throws -> NativeDeviceLinkOffer {
        offerCalls += 1
        guard let nextOffer else { throw NativeDeviceLinkRelayError.invalidResponse }
        return nextOffer
    }
    func links() async throws -> [NativeDeviceLinkRelayLink] { [] }
    func send(linkID: String, frame: String) async throws { frames.append((linkID, frame)) }
    func confirm(linkID: String) async throws -> Bool {
        confirmCalls += 1
        return false
    }
    func attach(linkID: String, identity: Curve25519.Signing.PrivateKey) async throws {}
    func attach(linkID: String, identity: Curve25519.Signing.PrivateKey, role: String) async throws {}
    func acknowledge(id: String) async throws {}
    func revoke(linkID: String) async throws {}
}
