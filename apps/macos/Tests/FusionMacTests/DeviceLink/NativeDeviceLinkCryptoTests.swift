import CryptoKit
import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeDeviceLinkCryptoTests: XCTestCase {
    func testRetainedDeliveryRepairCountsOnlyDistinctFramesOrBackedOffStreams() {
        let first = UUID(), second = UUID(), third = UUID()
        let digest = Data([1])
        var failures = NativeDeviceLinkReceiveFailures()
        failures.record("original", digest: digest, in: first, at: 1_000)
        XCTAssertTrue(failures.previouslyFailed("original", digest: digest, in: first, at: 601_000))
        XCTAssertTrue(failures.previouslyFailed("duplicate", digest: digest, in: second, at: 1_100))
        XCTAssertFalse(failures.needsPairing)
        XCTAssertTrue(failures.previouslyFailed("original", digest: digest, in: second, at: 6_000))
        XCTAssertFalse(failures.needsPairing)
        XCTAssertTrue(failures.previouslyFailed("original", digest: digest, in: third, at: 11_000))
        XCTAssertTrue(failures.needsPairing)
        XCTAssertTrue(failures.superseded(in: third, skipped: 0).isEmpty)
        XCTAssertEqual(failures.superseded(in: third, skipped: 1), ["original"])
        XCTAssertEqual(failures.superseded(in: second, skipped: 1), ["duplicate"])
    }

    func testSupersededCountsDistinctBytesAndIgnoresPassedRows() throws {
        let stream = UUID()
        var failures = NativeDeviceLinkReceiveFailures()
        failures.record("old", digest: Data([9]), in: stream, at: 1_000, passed: true)
        failures.record("first", digest: Data([1]), in: stream, at: 1_000)
        XCTAssertTrue(failures.previouslyFailed("first-again", digest: Data([1]), in: stream, at: 1_000))
        XCTAssertEqual(failures.superseded(in: stream, skipped: 0), [])
        XCTAssertEqual(failures.superseded(in: stream, skipped: 1), ["first", "first-again"])
        failures.record("second", digest: Data([2]), in: stream, at: 1_000)
        XCTAssertEqual(failures.superseded(in: stream, skipped: 1), [], "Two distinct frames need two counters")
        XCTAssertEqual(failures.superseded(in: stream, skipped: 2), ["first", "first-again", "second"])
        XCTAssertFalse(failures.needsPairing)

        // Links saved by build 503 have no passed rows.
        var recovery = try JSONDecoder().decode(NativeDeviceLinkReceiveRecovery.self,
            from: Data(#"{"needsPairing":true,"discardedIDs":["a"]}"#.utf8))
        XCTAssertFalse(recovery.hasPassed(Data([1])))
        recovery.progressed(discarding: ["b"], failed: [Data([1]), Data([1]), Data([2])])
        XCTAssertFalse(recovery.needsPairing)
        XCTAssertEqual(recovery.discardedIDs, ["a", "b"])
        XCTAssertEqual(recovery.passedDigests, [Data([1]), Data([2])])
        recovery.progressed(discarding: [], failed: (0..<70).map { Data([UInt8($0)]) })
        XCTAssertEqual(recovery.passedDigests?.count, 64)
    }

    func testQRTranscriptProofAndKeysMatchNodeVector() async throws {
        let pairing = try makePairing()
        let offer = try begin(pairing, id: Vector.qrOffer)
        let qr = try NativeDeviceLinkWire.parseObject(Data(offer.qrPayload.utf8))
        XCTAssertEqual(Set(qr.keys), ["version", "mode", "origin", "offerId", "devicePublicKey", "secret"])
        XCTAssertTrue(qr["secret"] as? String == Vector.qrSecret)
        XCTAssertTrue(qr["devicePublicKey"] as? String == Vector.deviceKey)
        XCTAssertTrue(NativeDeviceLinkCrypto.accountBinding(issuer: Vector.origin, ownerID: "synthetic-owner-78j")
                      == Vector.accountBinding)

        let transcript = try NativeDeviceLinkCrypto.transcript(mode: "qr", origin: Vector.origin,
            accountBinding: Vector.accountBinding, offerId: Vector.qrOffer,
            deviceKey: bytes(Vector.deviceKey), phoneKey: bytes(Vector.phoneKey))
        XCTAssertTrue(transcript == (try bytes(Vector.qrTranscript)))

        let result = try pairing.receive(Vector.qrPhoneFrame, offerId: offer.offerId, now: Vector.now)
        guard case .completed(let response, let material) = result else {
            return XCTFail("Expected completion after the verified QR proof")
        }
        try checkProof(response, expected: Vector.qrDeviceMAC, type: "qr-device-proof", offer: offer.offerId)
        XCTAssertTrue(material.sendKey == (try bytes(Vector.qrSendKey)))
        XCTAssertTrue(material.receiveKey == (try bytes(Vector.qrReceiveKey)))
        XCTAssertNil(pairing.activeOfferID)
        XCTAssertThrowsError(try pairing.receive(Vector.qrPhoneFrame, offerId: offer.offerId, now: Vector.now))
        XCTAssertThrowsError(try begin(pairing, id: offer.offerId))
    }

    func testQRKeySubstitutionWithUnchangedProofFailsClosed() async throws {
        let pairing = try makePairing()
        let offer = try begin(pairing, id: Vector.qrOffer)
        XCTAssertThrowsError(try pairing.receive(Vector.qrWrongKeyFrame, offerId: offer.offerId, now: Vector.now))
        XCTAssertEqual(pairing.failureCount, 1)
        XCTAssertNil(pairing.activeOfferID)
        XCTAssertThrowsError(try pairing.receive(Vector.qrPhoneFrame, offerId: offer.offerId, now: Vector.now))
    }

    func testTypedTranscriptWordsAndProofMatchNodeInBothApprovalOrders() async throws {
        let transcript = try NativeDeviceLinkCrypto.transcript(mode: "typed", origin: Vector.origin,
            accountBinding: Vector.accountBinding, offerId: Vector.typedOffer,
            deviceKey: bytes(Vector.deviceKey), phoneKey: bytes(Vector.phoneKey),
            typedFields: [bytes(Vector.typedPhoneNonce), bytes(Vector.typedCommitted), bytes(Vector.deviceNonce)])
        XCTAssertTrue(transcript == (try bytes(Vector.typedTranscript)))
        XCTAssertTrue(NativeDeviceLinkCrypto.comparisonWords(transcript) == Vector.words)

        for localFirst in [true, false] {
            let pairing = try makePairing()
            try revealTypedWords(pairing)
            let result: NativeDeviceLinkPairing.Step
            if localFirst {
                let pending = try pairing.approveWords(now: Vector.now)
                XCTAssertEqual(pending, .waiting)
                result = try pairing.receive(Vector.typedApprovalFrame, offerId: Vector.typedOffer, now: Vector.now)
            } else {
                let pending = try pairing.receive(Vector.typedApprovalFrame, offerId: Vector.typedOffer, now: Vector.now)
                XCTAssertEqual(pending, .waiting)
                result = try pairing.approveWords(now: Vector.now)
            }
            guard case .completed(let response, let material) = result else {
                return XCTFail("Expected completion only after both approval decisions")
            }
            try checkProof(response, expected: Vector.typedDeviceMAC, type: "typed-device-proof", offer: Vector.typedOffer)
            XCTAssertTrue(material.sendKey == (try bytes(Vector.typedSendKey)))
            XCTAssertTrue(material.receiveKey == (try bytes(Vector.typedReceiveKey)))
            XCTAssertNil(pairing.activeOfferID)
        }
    }

    func testWrongTypedCodeConsumesAttemptAndFifthFailureLocksUntilRestart() async throws {
        let pairing = try makePairing()
        let firstCode = try revealTypedWords(pairing)
        _ = try pairing.approveWords(now: Vector.now)
        XCTAssertThrowsError(try pairing.receive(Vector.typedBadCodeFrame, offerId: Vector.typedOffer, now: Vector.now))
        XCTAssertEqual(pairing.failureCount, 1)
        XCTAssertThrowsError(try begin(pairing, id: Vector.typedOffer))

        for number in 2...5 {
            let freshID = NativeDeviceLinkCrypto.base64url(Data(repeating: UInt8(number), count: 24))
            let offer = try begin(pairing, id: freshID)
            XCTAssertTrue(offer.code != firstCode)
            let invalid = Data("{\"type\":\"typed-reveal\",\"offerId\":\"\(freshID)\"}".utf8)
            XCTAssertThrowsError(try pairing.receive(NativeDeviceLinkCrypto.base64url(invalid),
                                                      offerId: freshID, now: Vector.now))
            XCTAssertEqual(pairing.failureCount, number)
        }
        XCTAssertTrue(pairing.isLocked)
        pairing.cancel()
        let newID = NativeDeviceLinkCrypto.base64url(Data(repeating: 6, count: 24))
        XCTAssertThrowsError(try begin(pairing, id: newID))
        pairing.resetFailures()
        XCTAssertFalse(pairing.isLocked)
        XCTAssertNoThrow(try begin(pairing, id: newID))
    }

    func testTypedRejectionAndExpiredAdmittedAttemptCannotComplete() async throws {
        let rejected = try makePairing()
        _ = try revealTypedWords(rejected)
        XCTAssertThrowsError(try rejected.receive(Vector.typedRejectionFrame, offerId: Vector.typedOffer, now: Vector.now))
        XCTAssertEqual(rejected.failureCount, 1)
        XCTAssertNil(rejected.activeOfferID)

        let expired = try makePairing()
        let offer = try begin(expired, id: Vector.typedOffer)
        _ = try expired.receive(Vector.typedCommitFrame, offerId: offer.offerId, now: Vector.now)
        XCTAssertTrue(expired.hasAdmittedAttempt)
        XCTAssertTrue(expired.expire(now: offer.expiresAt))
        XCTAssertEqual(expired.failureCount, 1)
        XCTAssertThrowsError(try expired.receive(Vector.typedRevealFrame, offerId: offer.offerId, now: offer.expiresAt))
    }

    func testEnvelopeBytesAndFreshnessMatchReference() async throws {
        let material = try qrMaterial()
        let message = NativeDeviceLinkBody.projects(requestId: "vector-list",
            projects: [.init(id: "ridge_project", name: "Ridge / estuary ∑")])
        let sent = try NativeDeviceLinkEnvelope.seal(message, counter: 1, timestamp: Vector.now, material: material)
        XCTAssertTrue(sent == Vector.sendEnvelope)

        let boundary = try NativeDeviceLinkEnvelope.open(Vector.receiveEnvelope, expectedCounter: 1,
            now: Vector.now + 120_000, material: material)
        XCTAssertEqual(boundary, .message(.listProjects(requestId: "vector-list")))
        let stale = try NativeDeviceLinkEnvelope.open(Vector.receiveEnvelope, expectedCounter: 1,
            now: Vector.now + 120_001, material: material)
        XCTAssertEqual(stale, .stale)
        let tooFarAhead = try NativeDeviceLinkEnvelope.open(Vector.receiveEnvelope, expectedCounter: 1,
            now: Vector.now - 30_001, material: material)
        XCTAssertEqual(tooFarAhead, .stale)
        XCTAssertThrowsError(try NativeDeviceLinkEnvelope.open(Vector.receiveEnvelope, expectedCounter: 2,
                                                               now: Vector.now, material: material))
    }

    func testAuthenticatedStartUsesInclusiveThirtySecondAndFiveSecondReceiptWindow() throws {
        let material = try qrMaterial()
        let peer = NativeDeviceLinkMaterial(origin: material.origin, accountBinding: material.accountBinding,
            linkId: material.linkId, localPublicKey: material.peerPublicKey,
            peerPublicKey: material.localPublicKey, sendKey: material.receiveKey,
            receiveKey: material.sendKey)
        let body = NativeDeviceLinkBody.start(runId: "window-run", chatId: "chat", projectId: "project",
                                              mode: .askForApproval, prompt: "fixture")
        for (age, expected) in [
            (Int64(0), NativeDeviceLinkEnvelope.Opened.message(body)),
            (30_000, .message(body)),
            (-5_000, .message(body)),
            (30_001, .startExpired(runId: "window-run")),
            (-5_001, .startExpired(runId: "window-run"))
        ] {
            let frame = try NativeDeviceLinkEnvelope.seal(body, counter: 1,
                timestamp: Vector.now - age, material: peer)
            XCTAssertEqual(try NativeDeviceLinkEnvelope.open(frame, expectedCounter: 1,
                now: Vector.now, material: material), expected, "age: \(age)")
        }
    }

    func testForwardEnvelopeRecoveryStopsAtTheBoundAndNeverOpensBackward() throws {
        let material = try qrMaterial()
        let peer = NativeDeviceLinkMaterial(origin: material.origin, accountBinding: material.accountBinding,
            linkId: material.linkId, localPublicKey: material.peerPublicKey,
            peerPublicKey: material.localPublicKey, sendKey: material.receiveKey,
            receiveKey: material.sendKey)
        let body = NativeDeviceLinkBody.listProjects(requestId: "forward-fixture")
        let expected: UInt64 = 7
        let boundary = expected + NativeDeviceLinkEnvelope.maximumCounterGap
        let frame = try NativeDeviceLinkEnvelope.seal(body, counter: boundary, timestamp: Vector.now, material: peer)
        let recovered = try NativeDeviceLinkEnvelope.openForward(frame, expectedCounter: expected,
                                                                   now: Vector.now, material: material)
        XCTAssertEqual(recovered.counter, boundary)
        XCTAssertEqual(recovered.opened, .message(body))
        XCTAssertThrowsError(try NativeDeviceLinkEnvelope.open(frame, expectedCounter: expected,
                                                               now: Vector.now, material: material))
        XCTAssertThrowsError(try NativeDeviceLinkEnvelope.openForward(frame, expectedCounter: expected - 1,
                                                                      now: Vector.now, material: material))
        XCTAssertThrowsError(try NativeDeviceLinkEnvelope.openForward(frame, expectedCounter: boundary + 1,
                                                                      now: Vector.now, material: material))
        XCTAssertThrowsError(try NativeDeviceLinkEnvelope.openForward(frame, expectedCounter: .max,
                                                                      now: Vector.now, material: material))
    }

    func testModelsBodiesMatchTheReferenceVectors() async throws {
        let marker = "models-v1_00000000-0000-4000-8000-000000000078"
        let catalog = [
            NativeDeviceLinkBody.Model(id: "fixture-codex", name: "Fixture Codex", provider: "codex"),
            .init(id: "fixture-local", name: "Fixture Local", provider: "custom")
        ]
        let vectors: [(NativeDeviceLinkBody, String)] = [
            (.listProjects(requestId: marker),
             #"{"type":"listProjects","requestId":"models-v1_00000000-0000-4000-8000-000000000078"}"#),
            (.projects(requestId: marker, projects: [.init(id: "project", name: "Fixture")], supportsModels: true),
             #"{"type":"projects","requestId":"models-v1_00000000-0000-4000-8000-000000000078","projects":[{"id":"project","name":"Fixture"}],"features":["models"]}"#),
            (.listModels(requestId: "models-78o"),
             #"{"type":"listModels","requestId":"models-78o"}"#),
            (.models(requestId: "models-78o", models: catalog, defaultModelId: "fixture-codex"),
             #"{"type":"models","requestId":"models-78o","models":[{"id":"fixture-codex","name":"Fixture Codex","provider":"codex"},{"id":"fixture-local","name":"Fixture Local","provider":"custom"}],"defaultModelId":"fixture-codex"}"#),
            (.start(runId: "run-model", chatId: "chat", projectId: "project", mode: .askForApproval,
                    prompt: "fixture", modelId: "fixture-codex"),
             #"{"type":"start","runId":"run-model","chatId":"chat","projectId":"project","mode":"askForApproval","prompt":"fixture","modelId":"fixture-codex"}"#),
            (.error(runId: "run-model", code: .modelUnavailable),
             #"{"type":"error","runId":"run-model","code":"model_unavailable"}"#),
        ]
        for (body, json) in vectors {
            let object = try NativeDeviceLinkWire.parseObject(Data(json.utf8))
            XCTAssertEqual(try body.json(), json)
            XCTAssertEqual(try NativeDeviceLinkBody.parse(object), body)
        }
    }

    func testModelsWireRejectsInvalidNegotiationAndCatalogShapes() async throws {
        let invalid = [
            #"{"type":"projects","requestId":"legacy","projects":[],"features":["models"]}"#,
            #"{"type":"projects","requestId":"models-v1_00000000-0000-5000-8000-000000000078","projects":[],"features":["models"]}"#,
            #"{"type":"projects","requestId":"models-v1_00000000-0000-4000-8000-000000000078","projects":[],"features":["other","models"]}"#,
            #"{"type":"start","runId":"run","chatId":"chat","projectId":"project","mode":"askForApproval","prompt":"fixture","modelId":null}"#,
            #"{"type":"models","requestId":"list","models":[],"defaultModelId":"missing"}"#,
            #"{"type":"models","requestId":"list","models":[],"modelKey":"synthetic-not-a-key","defaultModelId":null}"#,
        ]
        for json in invalid {
            XCTAssertThrowsError(try NativeDeviceLinkBody.parse(NativeDeviceLinkWire.parseObject(Data(json.utf8))))
        }
        let oversized = NativeDeviceLinkBody.Model(id: "oversized", name: String(repeating: "é", count: 101), provider: "custom")
        XCTAssertThrowsError(try NativeDeviceLinkBody.models(requestId: "list", models: [oversized], defaultModelId: nil).json())
        let duplicate = NativeDeviceLinkBody.Model(id: "same", name: "Fixture", provider: "custom")
        XCTAssertThrowsError(try NativeDeviceLinkBody.models(requestId: "list", models: [duplicate, duplicate], defaultModelId: nil).json())
        let empty = NativeDeviceLinkBody.models(requestId: "list", models: [], defaultModelId: nil)
        XCTAssertEqual(try empty.json(), #"{"type":"models","requestId":"list","models":[],"defaultModelId":null}"#)
    }

    func testModelCatalogFitsTheEncryptedFrameWithTheDefaultRetained() async throws {
        let models = (0..<201).map {
            NativeDeviceLinkBody.Model(id: "fixture-\($0)", name: String(repeating: "\"", count: 200), provider: "custom")
        }
        XCTAssertThrowsError(try NativeDeviceLinkBody.models(requestId: "list", models: models, defaultModelId: nil).json())
        XCTAssertThrowsError(try NativeDeviceLinkBody.models(requestId: "list", models: Array(models.prefix(200)),
                                                            defaultModelId: nil).json())
        let preferred = try XCTUnwrap(models.last?.id)
        let catalog = NativeDeviceLinkHost.ModelCatalog(models: models, defaultModelID: preferred)
        XCTAssertEqual(catalog.defaultModelID, preferred)
        XCTAssertEqual(catalog.models.first?.id, preferred)
        XCTAssertLessThan(catalog.models.count, 200)
        let body = NativeDeviceLinkBody.models(requestId: String(repeating: "r", count: 64),
                                               models: catalog.models, defaultModelId: catalog.defaultModelID)
        XCTAssertLessThanOrEqual(try body.json().utf8.count, NativeDeviceLinkWire.maximumModelsBodyBytes)
        XCTAssertLessThan(try NativeDeviceLinkEnvelope.seal(body, counter: 1, timestamp: Vector.now,
                                                            material: qrMaterial()).utf8.count, 90_000)
    }

    func testEnvelopeRejectsWrongContextAndAuthenticatedInvalidBodyShapes() async throws {
        let material = try qrMaterial()
        let wrongOrigin = NativeDeviceLinkMaterial(origin: "http://127.0.0.1:3411",
            accountBinding: material.accountBinding, linkId: material.linkId,
            localPublicKey: material.localPublicKey, peerPublicKey: material.peerPublicKey,
            sendKey: material.sendKey, receiveKey: material.receiveKey)
        XCTAssertThrowsError(try NativeDeviceLinkEnvelope.open(Vector.receiveEnvelope, expectedCounter: 1,
                                                               now: Vector.now, material: wrongOrigin))
        let invalid: [(String, UInt64)] = [
            (Vector.duplicateFieldEnvelope, 4), (Vector.extraFieldEnvelope, 5), (Vector.numericBooleanEnvelope, 6)
        ]
        for (frame, counter) in invalid {
            XCTAssertThrowsError(try NativeDeviceLinkEnvelope.open(frame, expectedCounter: counter,
                                                                   now: Vector.now, material: material))
        }
        XCTAssertThrowsError(try NativeDeviceLinkEnvelope.open(Vector.receiveEnvelope + "=", expectedCounter: 1,
                                                               now: Vector.now, material: material))
    }

    private func makePairing() throws -> NativeDeviceLinkPairing {
        var codeGeneration: UInt8 = 0
        let vectorOfferKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: bytes(Vector.devicePrivate))
        return try NativeDeviceLinkPairing(identity: Curve25519.KeyAgreement.PrivateKey().rawRepresentation, randomBytes: { count in
            switch count {
            case 6:
                let next = codeGeneration
                codeGeneration += 1
                return Data((0..<6).map { UInt8($0) + next })
            case 16: return try self.bytes(Vector.qrSecret)
            case 32: return try self.bytes(Vector.deviceNonce)
            default: throw NativeDeviceLinkWireError.invalidPairing
            }
        }, makeOfferKey: { vectorOfferKey })
    }

    private func begin(_ pairing: NativeDeviceLinkPairing, id: String) throws -> NativeDeviceLinkPairing.Display {
        try pairing.begin(origin: Vector.origin, accountBinding: Vector.accountBinding, offerId: id,
                          expiresAt: Vector.now + 300_000, now: Vector.now)
    }

    @discardableResult
    private func revealTypedWords(_ pairing: NativeDeviceLinkPairing) throws -> String {
        let offer = try begin(pairing, id: Vector.typedOffer)
        let frozen = try pairing.receive(Vector.typedCommitFrame, offerId: offer.offerId, now: Vector.now)
        guard case .send(let frame) = frozen else {
            XCTFail("Expected frozen device contribution")
            return offer.code
        }
        let raw = try NativeDeviceLinkWire.parseObject(bytes(frame))
        XCTAssertTrue(raw["deviceNonce"] as? String == Vector.deviceNonce)
        XCTAssertTrue(raw["devicePublicKey"] as? String == Vector.deviceKey)
        let reveal = try pairing.receive(Vector.typedRevealFrame, offerId: offer.offerId, now: Vector.now)
        XCTAssertTrue(reveal == .words(Vector.words))
        return offer.code
    }

    private func checkProof(_ frame: String, expected: String, type: String, offer: String) throws {
        let object = try NativeDeviceLinkWire.parseObject(bytes(frame))
        XCTAssertEqual(Set(object.keys), ["type", "offerId", "mac"])
        XCTAssertTrue(object["type"] as? String == type)
        XCTAssertTrue(object["offerId"] as? String == offer)
        XCTAssertTrue(object["mac"] as? String == expected)
    }

    private func bytes(_ value: String) throws -> Data {
        try NativeDeviceLinkCrypto.decodeBase64url(value)
    }

    private func qrMaterial() throws -> NativeDeviceLinkMaterial {
        try NativeDeviceLinkMaterial(origin: Vector.origin, accountBinding: Vector.accountBinding,
            linkId: Vector.qrOffer, localPublicKey: Vector.deviceKey, peerPublicKey: Vector.phoneKey,
            sendKey: bytes(Vector.qrSendKey), receiveKey: bytes(Vector.qrReceiveKey))
    }
}

// Deterministic synthetic vectors generated independently with Node crypto and the pinned peer algorithm.
private enum Vector {
    static let origin = "http://127.0.0.1:3410"
    static let accountBinding = "fdla1_5ONvFe8cO79FRZKPbQpC4stmwD6aSwlVn2LKkq_64-E"
    static let qrOffer = "gIGCg4SFhoeIiYqLjI2Oj5CRkpOUlZaX"
    static let typedOffer = "kJGSk5SVlpeYmZqbnJ2en6ChoqOkpaan"
    static let now: Int64 = 1730000000123
    static let devicePrivate = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
    static let qrSecret = "oKGio6SlpqeoqaqrrK2urw"
    static let deviceNonce = "YGFiY2RlZmdoaWprbG1ub3BxcnN0dXZ3eHl6e3x9fn8"
    static let deviceKey = "j0DFrbaPJWJK5bIU6nZ6bslNgp09e14a0bpvPiE4KF8"
    static let phoneKey = "NYBy1jZYgNGu6jKa35EhODhR7SGijjt16WXQ0s0WYlQ"
    static let qrTranscript = "AAAAFWZ1c2lvbi1kZXZpY2UtbGluay12MQAAAAJxcgAAABVodHRwOi8vMTI3LjAuMC4xOjM0MTAAAAAxZmRsYTFfNU9OdkZlOGNPNzlGUlpLUGJRcEM0c3Rtd0Q2YVN3bFZuMkxLa3FfNjQtRQAAACBnSUdDZzRTRmhvZUlpWXFMakkyT2o1Q1JrcE9VbFphWAAAACCPQMWtto8lYkrlshTqdnpuyU2CnT17XhrRum8-ITgoXwAAACA1gHLWNliA0a7qMprfkSE4OFHtIaKOO3XpZdDSzRZiVA"
    static let typedTranscript = "AAAAFWZ1c2lvbi1kZXZpY2UtbGluay12MQAAAAV0eXBlZAAAABVodHRwOi8vMTI3LjAuMC4xOjM0MTAAAAAxZmRsYTFfNU9OdkZlOGNPNzlGUlpLUGJRcEM0c3Rtd0Q2YVN3bFZuMkxLa3FfNjQtRQAAACBrSkdTazVTVmxwZVltWnFibkoyZW42Q2hvcU9rcGFhbgAAACCPQMWtto8lYkrlshTqdnpuyU2CnT17XhrRum8-ITgoXwAAACA1gHLWNliA0a7qMprfkSE4OFHtIaKOO3XpZdDSzRZiVAAAACBAQUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVpbXF1eXwAAACCSLDR9IOKBTYGwanOSWKocTF45-zg7AULVYBRhMyI1yQAAACBgYWJjZGVmZ2hpamtsbW5vcHFyc3R1dnd4eXp7fH1-fw"
    static let typedPhoneNonce = "QEFCQ0RFRkdISUpLTE1OT1BRUlNUVVZXWFlaW1xdXl8"
    static let typedCommitted = "kiw0fSDigU2BsGpzkliqHExeOfs4OwFC1WAUYTMiNck"
    static let words = ["lakehill", "coralbrook", "rubymoon", "navygrove"]
    static let qrPhoneFrame = "eyJ0eXBlIjoicXItcGhvbmUtcHJvb2YiLCJvZmZlcklkIjoiZ0lHQ2c0U0Zob2VJaVlxTGpJMk9qNUNSa3BPVWxaYVgiLCJwaG9uZVB1YmxpY0tleSI6Ik5ZQnkxalpZZ05HdTZqS2EzNUVoT0RoUjdTR2lqanQxNldYUTBzMFdZbFEiLCJtYWMiOiJGM21GVjZKdUFUaTBkVHVrdjhzaWtXUDE5TC0xZDhkQjVhX2ZSc3dEV2tBIn0"
    static let qrWrongKeyFrame = "eyJ0eXBlIjoicXItcGhvbmUtcHJvb2YiLCJvZmZlcklkIjoiZ0lHQ2c0U0Zob2VJaVlxTGpJMk9qNUNSa3BPVWxaYVgiLCJwaG9uZVB1YmxpY0tleSI6IlB6NWZiWWFTYkp3U2pQaEZnVmRQbG9RTm1PNWF0VHNldzdkdUs3SmJsRjQiLCJtYWMiOiJGM21GVjZKdUFUaTBkVHVrdjhzaWtXUDE5TC0xZDhkQjVhX2ZSc3dEV2tBIn0"
    static let qrDeviceMAC = "7IMVtk-nLqYzR3P7XdzXYjpSHQYU2dbKP7vrAn7YML8"
    static let qrSendKey = "EgkaGc6_OFCpIPzoYwkfmVS9QpI_NhceMBDgpf0lvYE"
    static let qrReceiveKey = "RBYOZxHN8xyZPmxhL3yMi-IG-bxGk737sZI3uV4mQRU"
    static let typedCommitFrame = "eyJ0eXBlIjoidHlwZWQtY29tbWl0Iiwib2ZmZXJJZCI6ImtKR1NrNVNWbHBlWW1acWJuSjJlbjZDaG9xT2twYWFuIiwiY29tbWl0bWVudCI6ImtpdzBmU0RpZ1UyQnNHcHprbGlxSEV4ZU9mczRPd0ZDMVdBVVlUTWlOY2sifQ"
    static let typedRevealFrame = "eyJ0eXBlIjoidHlwZWQtcmV2ZWFsIiwib2ZmZXJJZCI6ImtKR1NrNVNWbHBlWW1acWJuSjJlbjZDaG9xT2twYWFuIiwicGhvbmVQdWJsaWNLZXkiOiJOWUJ5MWpaWWdOR3U2akthMzVFaE9EaFI3U0dpamp0MTZXWFEwczBXWWxRIiwibm9uY2UiOiJRRUZDUTBSRlJrZElTVXBMVEUxT1QxQlJVbE5VVlZaWFdGbGFXMXhkWGw4In0"
    static let typedApprovalFrame = "eyJ0eXBlIjoidHlwZWQtcGhvbmUtYXBwcm92YWwiLCJvZmZlcklkIjoia0pHU2s1U1ZscGVZbVpxYm5KMmVuNkNob3FPa3BhYW4iLCJub25jZSI6IkFBRUNBd1FGQmdjSUNRb0wiLCJjaXBoZXJ0ZXh0IjoiYy1vckM3SW0iLCJ0YWciOiJiVFQ2X0tDbHZmQTN1bFBHWG5rOGV3In0"
    static let typedBadCodeFrame = "eyJ0eXBlIjoidHlwZWQtcGhvbmUtYXBwcm92YWwiLCJvZmZlcklkIjoia0pHU2s1U1ZscGVZbVpxYm5KMmVuNkNob3FPa3BhYW4iLCJub25jZSI6IkRBME9EeEFSRWhNVUZSWVgiLCJjaXBoZXJ0ZXh0IjoiZzVSbjlJSDAiLCJ0YWciOiJsLWJmbFFRV3NWX3A2UEFhT1N5dnRnIn0"
    static let typedRejectionFrame = "eyJ0eXBlIjoidHlwZWQtcGhvbmUtcmVqZWN0aW9uIiwib2ZmZXJJZCI6ImtKR1NrNVNWbHBlWW1acWJuSjJlbjZDaG9xT2twYWFuIiwibWFjIjoiNVM0aF9Yak14elVwZV9oSUcyS1pNeTRoX256cTdsZWJ3Sl9PRHRCYUdQWSJ9"
    static let typedDeviceMAC = "m09lqDltjZ5aH0GBT-s69LgDyXaFvKoRg3M-zIYgK5s"
    static let typedSendKey = "QlOv0-0ujY9Cw5p2ZECEmriJdYTqtkfWvPUnobRnKic"
    static let typedReceiveKey = "1mPCApHaIZeempaSta6Jr7SKPeqjrkG5asfVqQkAQ9k"
    static let sendEnvelope = "NYArbz6rqlvUOXV1DuK4gjxttdGwT-GM4MT1jiHXBgpHAX8bO8saZUJoNkb6JV52CMt02CUx6iWj10rpvR14jb6h_X4KM7EB4qqOYtIQ_-tUHJKY76sJ_OpEvGT7RZJnKhymsZk6LV68HvSLs2OqpSiG77E6biAMbCoXesHsl6SboeRGSBN9eQ5wFlAsVQ4K5V6s_DjqihDkWhvtMfdSKS5LJ3X7kNSgiJosuH4jvg"
    static let receiveEnvelope = "gZLRN1ZKTgSXikB4WfJdAyu4KQ0BJiBXWxh2maP5Jlyv4zg08_u6OGCvERrPxh30017k5uXpzR2mLTdgw-1hFvlwsHxJjfDc7u1coMQz3ZvfGmRDJQcZYbyA84zjjtJ3vscG6MTdfZTbm_ZbNlWC17AM"
    static let duplicateFieldEnvelope = "WpPBbeBPkYP77SCcVHXbxjFU1l9YoRl5x-r7v7ZO6wSm2egN88HS0y6Ix1kUmI1SVoAf0wnGbjmjR5JlStIHpYFS9xcpHhyeq3_45j281QxEKnPGbkwOx4AzH1UENMfEft2h5yrxJo37yff7jJrpsA--q5_BG6NAl3W9jMBWf2Pq"
    static let extraFieldEnvelope = "mY2t-3js1i1hpofyz5d_dWa69EYln_iQ14BE3T_dIeRoxU_YyHh7vXnCiYJ7WXGvxotxbTVFTX8O82gFxxU8X3cpHpcgPcEGzu1R7SaJh5fhDPdJLRqiLoMBOz43EbB33vA2-lKAGezDbtnMRHfIjw"
    static let numericBooleanEnvelope = "Qo9Yr952IRX3k0bZTOlkxC7k38BCV3xWNHz13-gPz9ojZMyLvu78MlkYzX5CPIDGg_1BubbkbHAmAiuBeI94nlRxXOUWJIH4tdK613rDYfAGuv9xGSLLElUxMbsuqioN6kx9_Ez1RtHU9V1AfiOgDVbD_0MmVITXJjDr"
}
