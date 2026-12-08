import Foundation
import XCTest
@testable import FusionMac

final class NativeSubscriptionSuccessfulSettlementTests: XCTestCase {
    func testRealReadSuccessfulFinishAndDeinitKeepOriginalFenceForFinalDelivery() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        var session: NativeSubscriptionToolSession? = try fixture.session()
        let observed = WeakSession(session)
        try await session!.submit(fixture.call())
        let receipts = fixture.receipts.snapshot
        XCTAssertEqual(receipts.outputs.count, 1)
        XCTAssertTrue(receipts.outputs[0].contains("synthetic source"))
        let ticket = try XCTUnwrap(receipts.admissions.first)
        XCTAssertTrue(ticket.wasUsed)

        try await session!.finishVendorTurn()
        XCTAssertTrue(fixture.authorizes, "Normal native settlement must permit delivery of the verified final answer")
        XCTAssertThrowsError(try ticket.perform { XCTFail("Settled receipt was published twice") })
        XCTAssertTrue(fixture.authorizes)

        session = nil
        XCTAssertNil(observed.value, "The native session must actually deinitialize for this regression")
        let drained = await fixture.drained.wait()
        XCTAssertTrue(drained, "Session destructor did not finish publisher drain within five seconds")
        XCTAssertTrue(fixture.authorizes, "Normal destruction must not invalidate the final event waiting in the consumer queue")
        let current = await fixture.binding.isCurrent(); XCTAssertTrue(current)
    }

    func testExplicitCancellationAfterSuccessfulNativeFinishStillRevokesOriginalFence() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let session = try fixture.session()
        try await session.submit(fixture.call())
        try await session.finishVendorTurn()
        XCTAssertTrue(fixture.authorizes)

        session.cancelAdmission()
        XCTAssertFalse(fixture.authorizes, "Explicit Stop must revoke even after successful native settlement")
        let settled = await session.cancelAndDrain()
        XCTAssertEqual(settled, .settled)
        XCTAssertFalse(fixture.authorizes)
    }

    func testAbandonedUnfinishedNativeSessionDeinitRevokesOriginalFence() async throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        var session: NativeSubscriptionToolSession? = try fixture.session()
        let observed = WeakSession(session)
        try await session!.submit(fixture.call())
        XCTAssertTrue(fixture.authorizes)
        session = nil
        XCTAssertNil(observed.value)
        let drained = await fixture.drained.wait()
        XCTAssertTrue(drained, "Session destructor did not finish publisher drain within five seconds")
        XCTAssertFalse(fixture.authorizes, "Only verified normal finish may preserve final-delivery currentness")
    }

    func testClosingPublicationInvalidatesUnusedTicketWithoutRevokingProjectFence() throws {
        let fence = try NativeWorkspacePublicationFence(grantID: UUID().uuidString.lowercased())
        let admission = NativeSubscriptionCancellationAdmission(fence: fence, deadline: ContinuousClock.now.advanced(by: .seconds(10)))
        let unused = NativeSubscriptionPublicationAdmission(cancellation: admission)
        admission.closePublication()
        XCTAssertThrowsError(try unused.perform { XCTFail("Closed publication admitted a new write") })
        XCTAssertFalse(unused.wasUsed)
        XCTAssertTrue(fence.authorize(grantID: fence.grantID))
        admission.cancel()
        XCTAssertFalse(fence.authorize(grantID: fence.grantID))
    }
}

private struct Fixture {
    let root: URL
    let binding: NativeSubscriptionRunBinding
    let scope: NativeSubscriptionVendorScope
    let receipts = Receipts()
    let drained = DrainNotice()
    var authorizes: Bool { binding.workspace.publicationFence.authorize(grantID: binding.workspace.configuration.grantId) }
    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/fusion-successful-native-settlement-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data("synthetic source\n".utf8).write(to: root.appendingPathComponent("source.txt"))
        let host = try NativeAgentWorkspaceHost(rootURL: root)
        let config = try NativeWorkspaceConfiguration(grantID: host.grantID, tools: ["readFile"])
        let workspace = try NativeWorkspaceRunBinding(configuration: config) { call, _ in await host.execute(call) }
        binding = .init(requestID: UUID().uuidString.lowercased(), subscriptionConnectionID: UUID().uuidString.lowercased(),
            workspace: workspace, isCurrent: { workspace.publicationFence.authorize(grantID: config.grantId) })
        scope = .codex(session: UUID(), thread: try .init("thread"), turn: try .init("turn"))
    }
    func session() throws -> NativeSubscriptionToolSession {
        let receipts = receipts, drained = drained
        return try .init(binding: binding, scope: scope,
            capability: .init(provider: .codex, verifiedVersion: NativeCodexProtocol.supportedVersion, transfer: .init(frameBytes: 4_194_304,
                replyBytesPerTurn: 16_777_216, maximumProjectedTextUTF16Units: 2_097_152)),
            publisher: .init(prepare: { try .encode(identity: $0, projection: $1) }, publish: { reply, admission in
                try admission.perform { receipts.append(reply, admission) }
            }, cancelAndDrain: { await drained.signal(); return true }), deadline: .init(remaining: .seconds(10)))
    }
    func call() throws -> NativeSubscriptionVendorCall {
        .init(identity: .init(scope: scope, rpc: .integer(1), call: try .init("call"), message: nil, outerControl: nil),
            nativeToolName: "readFile", argumentsJSON: Data(#"{"path":"source.txt"}"#.utf8))
    }
    func remove() { binding.workspace.publicationFence.revoke(); try? FileManager.default.removeItem(at: root) }
}

private final class Receipts: @unchecked Sendable {
    private let lock = NSLock()
    private var outputs = [String]()
    private var admissions = [NativeSubscriptionPublicationAdmission]()
    var snapshot: (outputs: [String], admissions: [NativeSubscriptionPublicationAdmission]) { lock.withLock { (outputs, admissions) } }
    func append(_ reply: NativeSubscriptionPreparedReply, _ admission: NativeSubscriptionPublicationAdmission) {
        lock.withLock { outputs.append(String(decoding: reply.bytes, as: UTF8.self)); admissions.append(admission) }
    }
}
private actor DrainNotice {
    private var signalled = false
    func signal() { signalled = true }
    func wait() async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !signalled, ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(5)) } catch { return false }
        }
        return signalled
    }
}
private final class WeakSession {
    weak var value: NativeSubscriptionToolSession?
    init(_ value: NativeSubscriptionToolSession?) { self.value = value }
}
