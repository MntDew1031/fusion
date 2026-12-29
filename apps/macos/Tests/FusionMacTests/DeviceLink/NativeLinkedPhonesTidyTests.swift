import AppKit
import CryptoKit
import Foundation
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class NativeLinkedPhonesTidyTests: XCTestCase {
    private static let testOrigin = "https://fusion-tidy-test.example.test"

    private func makeBinding(sessionID: UUID = UUID()) throws -> NativeDeviceLinkBinding {
        let issuer = try NativeIssuer(Self.testOrigin)
        let digest = Data(SHA256.hash(data: Data("tidy-test-owner".utf8)))
        return NativeDeviceLinkBinding(
            issuer: issuer,
            sessionID: sessionID,
            accountBinding: "fdla1_" + NativeDeviceLinkCrypto.base64url(digest)
        )
    }

    private func makeOfferID() -> String {
        NativeDeviceLinkCrypto.base64url(Data((0..<24).map { _ in UInt8.random(in: 0...255) }))
    }

    private func makeKey() -> String {
        NativeDeviceLinkCrypto.base64url(Data((0..<32).map { _ in UInt8.random(in: 0...255) }))
    }

    private func makeRawMaterial(
        linkID: String,
        binding: NativeDeviceLinkBinding,
        peerPublicKey: String,
        sendKey: Data = Data((0..<32).map { _ in UInt8.random(in: 0...255) }),
        receiveKey: Data = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
    ) -> [String: Any] {
        [
            "origin": binding.issuer.rawValue,
            "accountBinding": binding.accountBinding,
            "linkId": linkID,
            "localPublicKey": makeKey(),
            "peerPublicKey": peerPublicKey,
            "sendKey": sendKey.base64EncodedString(),
            "receiveKey": receiveKey.base64EncodedString(),
        ]
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 2.5,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for: \(description)", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - 1. Duplicate merge on re-pair

    func testRePairSameDeviceIdentityMergesPreservesNameClearsOldKeysAndRevokesOld() async throws {
        let binding = try makeBinding()
        let firstOfferID = makeOfferID()
        let secondOfferID = makeOfferID()
        let clock = LockedClock(ms: 1_760_000_000_000)
        let storage = TidyMemoryStorage()
        let relay = TidyMockRelay(binding: binding)
        relay.confirmReturnsLinked = true

        let host = NativeDeviceLinkHost(
            storage: storage,
            now: { clock.ms },
            sleep: { _ in try await Task.sleep(for: .milliseconds(20)) }
        )
        try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in fatalError("unused") })
        relay.emit(.ready)
        try await Task.sleep(for: .milliseconds(40))

        let phoneIdentity = Curve25519.KeyAgreement.PrivateKey()

        func pair(offerID: String) async throws {
            let expiresAt = Date(timeIntervalSince1970: Double(clock.ms) / 1_000 + 180)
            relay.nextOffer = NativeDeviceLinkOffer(linkID: offerID, accountBinding: binding.accountBinding, expiresAt: expiresAt)
            host.beginPairing()
            try await waitUntil("offer \(offerID) ready") {
                if case .offer(let p) = host.pairingState { return p.id == offerID }
                return false
            }
            guard case .offer(let presentation) = host.pairingState, let qrText = presentation.qrPayload else {
                return XCTFail("Missing QR payload")
            }
            let qr = try NativeRavenControllerCrypto.parseQR(qrText, signedInOrigin: Self.testOrigin)
            let phone = try NativeRavenQRController(
                qr: qr, accountBinding: binding.accountBinding, identity: phoneIdentity,
                expiresAt: expiresAt, now: { Date(timeIntervalSince1970: Double(clock.ms) / 1_000) }
            )
            let proof = try phone.start()
            relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: offerID, frame: proof))
            try await waitUntil("linked \(offerID)") { host.pairingState == .linked }
        }

        try await pair(offerID: firstOfferID)
        XCTAssertEqual(host.phones.map(\.id), [firstOfferID])
        host.renamePhone(firstOfferID, name: "example Phone")
        XCTAssertEqual(host.phones.first?.name, "example Phone")

        // Advance clock and pair the SAME phoneIdentity again.
        clock.ms += 60_000
        try await pair(offerID: secondOfferID)

        XCTAssertEqual(host.phones.count, 1)
        XCTAssertEqual(host.phones.first?.id, secondOfferID)
        XCTAssertEqual(host.phones.first?.name, "example Phone")
        XCTAssertEqual(host.phones.first?.displayName, "example Phone")
        try await waitUntil("old link revoked on relay") { relay.revoked.contains(firstOfferID) }

        let persistedText = String(decoding: try XCTUnwrap(try storage.load()), as: UTF8.self)
        XCTAssertTrue(persistedText.contains(secondOfferID))
        let persistedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(try storage.load())) as? [String: Any])
        let storedLinks = try XCTUnwrap(persistedJSON["links"] as? [String: Any])
        XCTAssertEqual(Array(storedLinks.keys), [secondOfferID])
    }

    // MARK: - 2. Launch cleanup collapses duplicates keeping newest working link

    func testLaunchCleanupCollapsesDuplicatesKeepingNewestWorkingLink() async throws {
        let binding = try makeBinding()
        let sharedPeer = makeKey()
        let otherPeer = makeKey()
        let oldWorkingID = makeOfferID()
        let newestWorkingID = makeOfferID()
        let newestQuarantinedID = makeOfferID()
        let otherPhoneID = makeOfferID()
        let baseRef = Date(timeIntervalSince1970: 1_760_000_000).timeIntervalSinceReferenceDate
        let macIdentity = Curve25519.KeyAgreement.PrivateKey().rawRepresentation
        let macSigning = Curve25519.Signing.PrivateKey().rawRepresentation

        func entry(id: String, peer: String, offset: Double, name: String, quarantined: Bool = false) -> [String: Any] {
            var dict: [String: Any] = [
                "material": makeRawMaterial(linkID: id, binding: binding, peerPublicKey: peer),
                "session": binding.sessionID.uuidString,
                "date": baseRef + offset,
                "name": name,
                "confirmed": true,
                "proofSent": false,
                "sendCounter": 1,
                "receiveCounter": 1,
                "receivedDigests": [],
                "outbox": [],
                "admittedRuns": [],
                "threads": [:] as [String: String],
            ]
            if quarantined { dict["quarantined"] = true }
            return dict
        }

        let rawState: [String: Any] = [
            "identity": macIdentity.base64EncodedString(),
            "signingIdentity": macSigning.base64EncodedString(),
            "enabled": true,
            "ceiling": "askForApproval",
            "projects": [],
            "links": [
                oldWorkingID: entry(id: oldWorkingID, peer: sharedPeer, offset: -200, name: "Work Phone"),
                newestWorkingID: entry(id: newestWorkingID, peer: sharedPeer, offset: -50, name: "Phone"),
                newestQuarantinedID: entry(id: newestQuarantinedID, peer: sharedPeer, offset: -10, name: "Broken", quarantined: true),
                otherPhoneID: entry(id: otherPhoneID, peer: otherPeer, offset: -100, name: "iPad"),
            ],
            "revocations": [],
            "approvals": [],
        ]
        let storage = TidyMemoryStorage()
        try storage.save(JSONSerialization.data(withJSONObject: rawState))

        let relay = TidyMockRelay(binding: binding)
        relay.listedLinks = [
            .init(linkID: newestWorkingID, createdAt: Date()),
            .init(linkID: otherPhoneID, createdAt: Date()),
        ]
        let host = NativeDeviceLinkHost(
            storage: storage,
            now: { 1_760_000_000_000 },
            sleep: { _ in try await Task.sleep(for: .milliseconds(20)) }
        )
        try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in fatalError("unused") })

        XCTAssertEqual(Set(host.phones.map(\.id)), Set([newestWorkingID, otherPhoneID]))
        XCTAssertEqual(host.phones.first { $0.id == newestWorkingID }?.name, "Work Phone")

        relay.emit(.ready)
        try await waitUntil("both dropped duplicates revoked") {
            relay.revoked.contains(oldWorkingID) && relay.revoked.contains(newestQuarantinedID)
        }

        let storedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(try storage.load())) as? [String: Any])
        let storedLinks = try XCTUnwrap(storedJSON["links"] as? [String: Any])
        XCTAssertEqual(Set(storedLinks.keys), Set([newestWorkingID, otherPhoneID]))
    }

    // MARK: - 3. Forget revokes on relay and clears keys (phone + Raven)

    func testForgetPhoneRevokesAndClearsKeys() async throws {
        let binding = try makeBinding()
        let linkID = makeOfferID()
        let sendKey = Data((0..<32).map { _ in UInt8.random(in: 1...254) })
        let rawState: [String: Any] = [
            "identity": Curve25519.KeyAgreement.PrivateKey().rawRepresentation.base64EncodedString(),
            "signingIdentity": Curve25519.Signing.PrivateKey().rawRepresentation.base64EncodedString(),
            "enabled": true,
            "links": [
                linkID: [
                    "material": makeRawMaterial(linkID: linkID, binding: binding, peerPublicKey: makeKey(), sendKey: sendKey),
                    "session": binding.sessionID.uuidString,
                    "date": Date().timeIntervalSinceReferenceDate,
                    "name": "My Phone",
                    "confirmed": true,
                ] as [String: Any],
            ],
        ]
        let storage = TidyMemoryStorage()
        try storage.save(JSONSerialization.data(withJSONObject: rawState))
        let relay = TidyMockRelay(binding: binding)
        relay.listedLinks = [.init(linkID: linkID, createdAt: Date())]

        let host = NativeDeviceLinkHost(storage: storage, now: { Int64(Date().timeIntervalSince1970 * 1_000) })
        try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in fatalError("unused") })
        relay.emit(.ready)
        try await waitUntil("phone visible") { host.phones.map(\.id) == [linkID] }

        host.forgetPhone(linkID)
        XCTAssertTrue(host.phones.isEmpty)
        try await waitUntil("relay revoked") { relay.revoked.contains(linkID) }

        let savedText = String(decoding: try XCTUnwrap(try storage.load()), as: UTF8.self)
        XCTAssertFalse(savedText.contains(sendKey.base64EncodedString()))
        let storedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(try storage.load())) as? [String: Any])
        XCTAssertTrue((storedJSON["links"] as? [String: Any])?.isEmpty == true)
    }

    func testForgetRavenRevokesAndClearsKeys() async throws {
        let binding = try makeBinding()
        let offerID = makeOfferID()
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let expiresAt = now.addingTimeInterval(180)
        let ravenPairing = try NativeDeviceLinkPairing(identity: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        let display = try ravenPairing.begin(
            origin: Self.testOrigin, accountBinding: binding.accountBinding,
            offerId: offerID, expiresAt: Int64(expiresAt.timeIntervalSince1970 * 1_000),
            now: Int64(now.timeIntervalSince1970 * 1_000)
        )
        let relay = TidyMockRelay(binding: binding)
        relay.confirmReturnsLinked = true
        relay.offerToClaim = NativeDeviceLinkOffer(linkID: offerID, accountBinding: binding.accountBinding, expiresAt: expiresAt)
        let storage = TidyMemoryStorage()
        let suite = "fusion.test.raven.forget.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let raven = NativeRavenController(storage: storage, defaults: defaults, now: { now }, sleep: { _ in try await Task.sleep(for: .seconds(60)) })
        raven.ravenVisibilityEnabled = true
        raven.attachRelayForTesting(relay)
        relay.emit(.ready)
        try await waitUntil("raven connected") { raven.isConnected }
        raven.submitQRText(display.qrPayload)
        try await waitUntil("proof sent") { relay.sentFrames.count == 1 }
        guard case .completed(let deviceProof, _) = try ravenPairing.receive(
            relay.sentFrames[0].frame, offerId: offerID, now: Int64(now.timeIntervalSince1970 * 1_000)
        ) else { return XCTFail("Expected completed") }
        relay.emit(.frame(id: UUID().uuidString.lowercased(), linkID: offerID, frame: deviceProof))
        try await waitUntil("raven linked") { raven.isLinked }

        raven.forget()
        XCTAssertFalse(raven.isLinked)
        try await waitUntil("raven revoked on relay") { relay.revoked.contains(offerID) }
        let savedText = String(decoding: try XCTUnwrap(try storage.load()), as: UTF8.self)
        XCTAssertFalse(savedText.contains(offerID))
    }

    // MARK: - 4. Store migration from legacy JSON never drops links

    func testStoreMigrationFromLegacyJSONNeverDropsLinks() async throws {
        let binding = try makeBinding()
        let linkID = makeOfferID()
        let legacyDate = Date(timeIntervalSince1970: 1_750_000_000)
        // Minimal legacy payload omitting lastSeen and all optional/defaultable fields.
        let legacyState: [String: Any] = [
            "identity": Curve25519.KeyAgreement.PrivateKey().rawRepresentation.base64EncodedString(),
            "links": [
                linkID: [
                    "material": makeRawMaterial(linkID: linkID, binding: binding, peerPublicKey: makeKey()),
                    "session": binding.sessionID.uuidString,
                    "date": legacyDate.timeIntervalSinceReferenceDate,
                    "confirmed": true,
                ] as [String: Any],
            ],
        ]
        let storage = TidyMemoryStorage()
        try storage.save(JSONSerialization.data(withJSONObject: legacyState))

        let relay = TidyMockRelay(binding: binding)
        relay.listedLinks = [.init(linkID: linkID, createdAt: legacyDate)]
        let host = NativeDeviceLinkHost(storage: storage, now: { Int64(Date().timeIntervalSince1970 * 1_000) })
        try host.useFixture(relay: relay, projects: { [] }, start: { _, _ in fatalError("unused") })

        XCTAssertEqual(host.phones.count, 1)
        XCTAssertEqual(host.phones.first?.id, linkID)
        XCTAssertEqual(host.phones.first?.name, "Phone")
        XCTAssertNil(host.phones.first?.lastSeenAt)

        relay.emit(.ready)
        try await waitUntil("legacy link online") {
            host.phones.first?.connectionStatus == .online
        }
    }

    // MARK: - 5. Same-name suffixes & reduced-motion UI render

    func testSameNamedPhonesGetSuffixUntilOneIsForgotten() async throws {
        XCTAssertEqual(
            NativeDeviceLinkHost.displayNames(for: ["iPhone", "iPhone", "iPad", "iphone"]),
            ["iPhone", "iPhone (2)", "iPad", "iphone (3)"]
        )

        let binding = try makeBinding()
        let id1 = makeOfferID()
        let id2 = makeOfferID()
        let baseRef = Date(timeIntervalSince1970: 1_760_000_000).timeIntervalSinceReferenceDate
        let rawState: [String: Any] = [
            "identity": Curve25519.KeyAgreement.PrivateKey().rawRepresentation.base64EncodedString(),
            "signingIdentity": Curve25519.Signing.PrivateKey().rawRepresentation.base64EncodedString(),
            "links": [
                id1: [
                    "material": makeRawMaterial(linkID: id1, binding: binding, peerPublicKey: makeKey()),
                    "session": binding.sessionID.uuidString,
                    "date": baseRef,
                    "name": "iPhone",
                    "confirmed": true,
                ] as [String: Any],
                id2: [
                    "material": makeRawMaterial(linkID: id2, binding: binding, peerPublicKey: makeKey()),
                    "session": binding.sessionID.uuidString,
                    "date": baseRef + 10,
                    "name": "iPhone",
                    "confirmed": true,
                ] as [String: Any],
            ],
        ]
        let storage = TidyMemoryStorage()
        try storage.save(JSONSerialization.data(withJSONObject: rawState))
        let host = NativeDeviceLinkHost(storage: storage)
        try host.useFixture(relay: TidyMockRelay(binding: binding), projects: { [] }, start: { _, _ in fatalError("unused") })

        XCTAssertEqual(host.phones.map(\.displayName), ["iPhone", "iPhone (2)"])
        host.forgetPhone(id1)
        XCTAssertEqual(host.phones.map(\.displayName), ["iPhone"])
    }

    func testPlainWordStatusesAndReducedMotionRender() {
        XCTAssertEqual(NativeDeviceLinkHost.Phone.ConnectionStatus.online.label, "Online")
        XCTAssertEqual(NativeDeviceLinkHost.Phone.ConnectionStatus.offline.label, "Offline")
        XCTAssertEqual(NativeDeviceLinkHost.Phone.ConnectionStatus.needsPairing.label, "Needs pairing")

        let host = NativeDeviceLinkHost.preview(isEnabled: true, phones: [
            .init(id: "a", name: "iPhone", displayName: "iPhone", linkedAt: Date(), lastSeenAt: Date(), status: nil, connectionStatus: .online),
            .init(id: "b", name: "iPhone", displayName: "iPhone (2)", linkedAt: Date(), lastSeenAt: nil, status: "Pairing needs repair", connectionStatus: .needsPairing),
        ])
        let raven = NativeRavenController.preview(status: .online)
        let view = Form {
            NativeLinkedPhonesSettingsView(host: host, initialConfirmingPhoneID: "b")
            NativeLinkedAgentsSettingsView(controller: raven)
        }
        .formStyle(.grouped)
        .environment(\.fusionMotionDisabled, true)
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: 680, height: 700)
        hosting.layoutSubtreeIfNeeded()
    }
}

private final class LockedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64
    init(ms: Int64) { self.value = ms }
    var ms: Int64 {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

private final class TidyMemoryStorage: NativeDeviceLinkSecretStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    func load() throws -> Data? { lock.withLock { data } }
    func save(_ data: Data) throws { lock.withLock { self.data = data } }
    func replace(_ data: Data, expected: Data?) throws { lock.withLock { self.data = data } }
    func delete() throws { lock.withLock { data = nil } }
}

private final class TidyMockRelay: NativeDeviceLinkRelaying, @unchecked Sendable {
    let binding: NativeDeviceLinkBinding
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<NativeDeviceLinkEvent, any Error>.Continuation?
    private var queued: [NativeDeviceLinkEvent] = []

    var nextOffer: NativeDeviceLinkOffer?
    var offerToClaim: NativeDeviceLinkOffer?
    var listedLinks: [NativeDeviceLinkRelayLink] = []
    var confirmReturnsLinked = true
    var sentFrames: [(linkID: String, frame: String)] = []
    var revoked: [String] = []

    init(binding: NativeDeviceLinkBinding) { self.binding = binding }

    func emit(_ event: NativeDeviceLinkEvent) {
        lock.withLock {
            if let continuation { continuation.yield(event) }
            else { queued.append(event) }
        }
    }

    func receive(_ event: @escaping @Sendable (NativeDeviceLinkEvent) async throws -> Void) async throws {
        let stream = AsyncThrowingStream<NativeDeviceLinkEvent, any Error> { cont in
            lock.withLock {
                continuation = cont
                for item in queued { cont.yield(item) }
                queued.removeAll()
            }
        }
        for try await item in stream { try await event(item) }
    }

    func offer() async throws -> NativeDeviceLinkOffer {
        guard let nextOffer else { throw NativeDeviceLinkRelayError.invalidResponse }
        return nextOffer
    }
    func offers() async throws -> [NativeDeviceLinkOffer] { offerToClaim.map { [$0] } ?? [] }
    func claim(linkID: String) async throws -> NativeDeviceLinkOffer {
        guard let offerToClaim, offerToClaim.linkID == linkID else {
            throw NativeDeviceLinkRelayError.http(status: 404, code: .unavailable)
        }
        return offerToClaim
    }
    func links() async throws -> [NativeDeviceLinkRelayLink] { listedLinks }
    func send(linkID: String, frame: String) async throws { sentFrames.append((linkID, frame)) }
    func confirm(linkID: String) async throws -> Bool { confirmReturnsLinked }
    func attach(linkID: String, identity: Curve25519.Signing.PrivateKey) async throws {}
    func attach(linkID: String, identity: Curve25519.Signing.PrivateKey, role: String) async throws {}
    func acknowledge(id: String) async throws {}
    func revoke(linkID: String) async throws { revoked.append(linkID) }
}
