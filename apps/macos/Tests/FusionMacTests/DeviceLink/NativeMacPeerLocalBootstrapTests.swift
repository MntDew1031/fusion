#if DEBUG && !FUSION_RELEASE_BUILD
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeMacPeerLocalBootstrapTests: XCTestCase {
    func testRejectsRealIssuerBeforeOpeningListener() async throws {
        let issuer = try NativeIssuer("https://fusion.example.com")
        let binding = NativeDeviceLinkBinding(issuer: issuer, sessionID: UUID(), accountBinding: "fixture")
        do {
            _ = try await NativeMacPeerLocalBootstrap.host(binding: binding)
            XCTFail("A local fixture must never stand in for an authenticated Web relay")
        } catch let error as NativeDeviceLinkRelayError {
            XCTAssertEqual(error, .sessionUnavailable)
        }
    }

    func testTwoEndpointsPairOnlyAfterBothComparisonApprovalsAndExchangeReplies() async throws {
        let host = try await NativeMacPeerLocalBootstrap.host(binding: binding())
        defer { host.close() }
        let join = try await NativeMacPeerLocalBootstrap.connect(port: host.port, binding: binding())
        defer { join.close() }
        var hostRequests = 0, joinReplies = 0
        let left = try XCTUnwrap(NativeMacPeerLink(enabled: true, relay: host,
            host: { _ in hostRequests += 1 }, controller: { _ in XCTFail("Unexpected host reply") }))
        let right = try XCTUnwrap(NativeMacPeerLink(enabled: true, relay: join,
            host: { _ in XCTFail("Unexpected join request") }, controller: { _ in joinReplies += 1 }))
        let leftReader = Task { try await left.listen() }
        let rightReader = Task { try await right.listen() }
        defer { leftReader.cancel(); rightReader.cancel() }
        let offer = try await left.beginOffer()
        try await right.claim(linkID: offer.linkID, code: offer.code)
        try await eventually { !left.comparisonWords.isEmpty && !right.comparisonWords.isEmpty }
        XCTAssertEqual(left.comparisonWords, right.comparisonWords)
        XCTAssertNil(left.linkedID)
        XCTAssertNil(right.linkedID)
        try await left.approveComparison()
        XCTAssertNil(left.linkedID)
        XCTAssertNil(right.linkedID)
        try await right.approveComparison()
        try await eventually { left.linkedID == offer.linkID && right.linkedID == offer.linkID }
        try await right.send(.listProjects(requestId: "local-request"))
        try await eventually { hostRequests == 1 }
        try await left.send(.projects(requestId: "local-request", projects: []))
        try await eventually { joinReplies == 1 }
        let hostLinks = try await host.links()
        let joinLinks = try await join.links()
        XCTAssertEqual(hostLinks.map(\.linkID), [offer.linkID])
        XCTAssertEqual(joinLinks.map(\.linkID), [offer.linkID])
    }

    func testQueueReceiptFailsWhenReceiverQueueIsFull() async throws {
        let host = try await NativeMacPeerLocalBootstrap.host(binding: binding())
        defer { host.close() }
        let join = try await NativeMacPeerLocalBootstrap.connect(port: host.port, binding: binding())
        defer { join.close() }
        let offer = try await host.offerMacPeer()
        _ = try await join.claim(linkID: offer.linkID)
        // No consumer: each receipt accounts for one bounded in-memory queue slot.
        for _ in 0..<64 { try await host.send(linkID: offer.linkID, frame: "opaque-fixture-frame") }
        do {
            try await host.send(linkID: offer.linkID, frame: "must-not-report-success")
            XCTFail("A dropped frame must never produce a successful send")
        } catch { }
    }

    private func binding() throws -> NativeDeviceLinkBinding {
        let issuer = try NativeIssuer(NativeMacPeerLocalBootstrap.fixtureOrigin)
        return .init(issuer: issuer, sessionID: UUID(),
                     accountBinding: NativeDeviceLinkCrypto.accountBinding(issuer: issuer.rawValue, ownerID: "local-bootstrap-fixture"))
    }

    private func eventually(_ check: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !check() {
            guard Date() < deadline else { XCTFail("Local peer did not reach the expected state"); throw NativeDeviceLinkRelayError.streamInterrupted }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
#endif
