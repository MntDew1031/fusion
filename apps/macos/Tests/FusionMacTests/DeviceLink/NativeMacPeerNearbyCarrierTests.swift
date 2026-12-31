#if DEBUG && !FUSION_RELEASE_BUILD
import Foundation
import Network
import XCTest
@testable import FusionMac

@MainActor
final class NativeMacPeerNearbyCarrierTests: XCTestCase {
    func testBonjourHintsCarryOnlyAnOpaqueIdentifier() throws {
        let id = UUID()
        let service = NativeMacPeerNearbyDiscovery.service(for: id)
        XCTAssertEqual(service.name, id.uuidString.lowercased())
        XCTAssertEqual(service.type, "_fusion-peer._tcp")
        XCTAssertEqual(service.domain, "local.")
        let pairing = NativeMacPeerNearbyDiscovery.service(for: id, slot: "6T")
        XCTAssertEqual(pairing.name, service.name)
        XCTAssertEqual(pairing.type, "_fusion-pair._tcp")
        XCTAssertNotEqual(pairing.type, service.type)
        XCTAssertEqual(pairing.txtRecordObject?["slot"], "6T")
        let nearby = NativeMacPeerDirectSignal.Address(advertisement: id, port: 12345)
        XCTAssertTrue(nearby.isNearby)
        XCTAssertFalse(nearby.isLoopback)
        XCTAssertEqual(nearby.contextParts, ["bonjour", id.uuidString.lowercased(), "12345"])
        XCTAssertTrue(NativeMacPeerDirectSignal(.allow, requestID: UUID(), address: nearby).isValid)
        XCTAssertFalse(NativeMacPeerDirectSignal(.allow, requestID: UUID(), address: .init(host: "fixture.invalid", port: 12)).isValid)
        XCTAssertFalse(NativeMacPeerDirectSignal(.address, requestID: UUID(), address: .init(advertisement: id, port: 0)).isValid)
        XCTAssertFalse(NativeMacPeerDirectTransport.loopback.accepts(nearby))
    }

    func testFiveDiscoveredOffersKeepSavedPartnerEvenWhenItSortsLast() async throws {
        let offers = try (1...5).map { number in
            let id = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-00000000000\(number)"))
            return NativeMacPeerNearbyDiscovery.Match(id: id, endpoint: .service(name: id.uuidString,
                type: NativeMacPeerNearbyDiscovery.serviceType, domain: "local.", interface: nil))
        }
        let partner = try XCTUnwrap(offers.last)
        let candidates = NativeMacPeerNearbyDiscovery.orderedCandidates(Array(offers.reversed()))
        XCTAssertEqual(candidates.map(\.id), offers.map(\.id))
        XCTAssertEqual(candidates.last?.id, partner.id)
        var attempted: [UUID] = []
        let (found, _) = try await NativeMacPeerNearbyDiscovery.trySavedOffers(candidates, isCurrent: { true }) { match in
            attempted.append(match.id)
            guard match.id == partner.id else { throw NativeMacPeerNearbyDiscovery.Failure.unavailable }
            return true
        }
        XCTAssertEqual(found.id, partner.id)
        XCTAssertEqual(attempted, offers.map(\.id))
        XCTAssertEqual(NativeMacPeerNearbyDiscovery.orderedCandidates(candidates, preferred: partner.id).first?.id, partner.id)
    }

    func testStalledSavedOfferDoesNotHoldUpLaterPartner() async throws {
        let first = NativeMacPeerNearbyDiscovery.Match(id: UUID(), endpoint: .hostPort(host: "127.0.0.1", port: 8011))
        let partner = NativeMacPeerNearbyDiscovery.Match(id: UUID(), endpoint: .hostPort(host: "127.0.0.1", port: 8012))
        let (match, value) = try await NativeMacPeerNearbyDiscovery.trySavedOffers(
            [first, partner], preferred: first.id, budget: .seconds(2), perOffer: .milliseconds(80), isCurrent: { true }
        ) { candidate in
            if candidate.id == first.id { try await Task.sleep(for: .seconds(10)) }
            return "ready"
        }
        XCTAssertEqual(match.id, partner.id)
        XCTAssertEqual(value, "ready")
    }

    func testLoopbackCarrierWillNotDialAnAdvertisedServiceOrOtherHost() async throws {
        let endpoint = NWEndpoint.hostPort(host: "fixture.invalid", port: 30101)
        do {
            _ = try await NativeMacPeerSocket.connect(to: endpoint, using: .loopback)
            XCTFail("Fixture carrier tried to use an external address")
        } catch NativeMacPeerSocketError.invalidEndpoint {}
        let service = NWEndpoint.service(name: UUID().uuidString, type: "_fusion-peer._tcp", domain: "local.", interface: nil)
        XCTAssertFalse(NativeMacPeerSocketBinding.loopback.canDial(service))
    }

    func testProtectedWitnessRejectsOlderEnvelopeAndRetainsItsTombstone() throws {
        let root = try disposablePath("peer-witness")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        let installation = UUID()
        let protectedKey = ProtectedWitnessFixtureKey()
        let witness = try NativeMacPeerProtectedWitness(directory: root, installation: installation, keyStorage: protectedKey)
        let first = Data("first witness".utf8), second = Data("second witness".utf8)
        try witness.replace(first, expected: nil)
        let item = root.appendingPathComponent("witness.envelope")
        let stale = try Data(contentsOf: item)
        XCTAssertNil(stale.range(of: first))
        try witness.replace(second, expected: first)
        XCTAssertEqual(try witness.load(), second)
        let current = try Data(contentsOf: item)
        try stale.write(to: item)
        XCTAssertThrowsError(try witness.load())
        try current.write(to: item)
        XCTAssertEqual(try witness.load(), second)
        try witness.delete()
        XCTAssertNil(try witness.load())
        try current.write(to: item)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: item.path)
        XCTAssertThrowsError(try witness.load())
    }

    func testPreparedProtectedWitnessRecoversTheExactReplacement() throws {
        let root = try disposablePath("peer-witness-restart")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        let installation = UUID()
        let key = ProtectedWitnessFixtureKey()
        let writer = try NativeMacPeerProtectedWitness(directory: root, installation: installation, keyStorage: key)
        let old = Data("previous".utf8), next = Data("prepared replacement".utf8)
        try writer.save(old)
        key.interruptAfterNextReplace()
        XCTAssertThrowsError(try writer.replace(next, expected: old))

        let reopened = try NativeMacPeerProtectedWitness(directory: root, installation: installation, keyStorage: key)
        XCTAssertEqual(try reopened.load(), next)
        XCTAssertThrowsError(try reopened.replace(old, expected: old)) { error in
            XCTAssertEqual(error as? NativeDeviceLinkStorageError, .recordChanged)
        }
        XCTAssertEqual(try reopened.load(), next)
    }

    func testBootstrapPacketsAreBoundToOneAuthenticatedSessionAndSequence() throws {
        let outbound = Data(repeating: 0x41, count: 32)
        let inbound = Data(repeating: 0x42, count: 32)
        let left = NativeDeviceLinkMaterial(origin: "https://fixture.invalid", accountBinding: "sample",
            linkId: "fixture", localPublicKey: "left", peerPublicKey: "right", sendKey: outbound, receiveKey: inbound)
        let right = NativeDeviceLinkMaterial(origin: left.origin, accountBinding: left.accountBinding,
            linkId: left.linkId, localPublicKey: "right", peerPublicKey: "left", sendKey: inbound, receiveKey: outbound)
        let context = Data("synthetic advertisement".utf8)
        let client = NativeMacPeerBootstrapChannel(material: left, context: context, local: Data([1]), remote: Data([2]))
        let server = NativeMacPeerBootstrapChannel(material: right, context: context, local: Data([2]), remote: Data([1]))
        let restarted = NativeMacPeerBootstrapChannel(material: right, context: context, local: Data([3]), remote: Data([1]))
        let message = Data("synthetic relay metadata".utf8)
        let packet = try client.seal(message)
        XCTAssertThrowsError(try restarted.open(packet))
        XCTAssertEqual(try server.open(packet), message)
        XCTAssertThrowsError(try server.open(packet))
        XCTAssertEqual(try server.open(client.seal(message)), message)
    }

    func testProtectedWitnessRejectsSymlinkDirectoryAndOverLimitWrite() throws {
        let root = try disposablePath("peer-witness")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        let alias = try disposablePath("peer-witness-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let protectedKey = ProtectedWitnessFixtureKey()
        XCTAssertThrowsError(try NativeMacPeerProtectedWitness(directory: alias, installation: UUID(), keyStorage: protectedKey))
        let witness = try NativeMacPeerProtectedWitness(directory: root, installation: UUID(), keyStorage: protectedKey)
        XCTAssertThrowsError(try witness.save(Data(count: NativeMacPeerProtectedWitness.maximumBytes + 1)))
        XCTAssertNil(try protectedKey.load())
    }
}

final class ProtectedWitnessFixtureKey: NativeDeviceLinkSecretStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var value: Data?
    private var interrupt = false

    func interruptAfterNextReplace() { lock.withLock { interrupt = true } }

    func load() throws -> Data? { lock.withLock { value } }
    func save(_ data: Data) throws { lock.withLock { value = data } }
    func delete() throws { lock.withLock { value = nil } }
    func replace(_ data: Data, expected: Data?) throws {
        try lock.withLock {
            guard value == expected else { throw NativeDeviceLinkStorageError.recordChanged }
            value = data
            if interrupt {
                interrupt = false
                throw NativeDeviceLinkStorageError.unavailable
            }
        }
    }
}
#endif
