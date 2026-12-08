import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeCodexRealCatalogDiagnosticTests: XCTestCase {
    func testExistingAccountCatalogCountsOnly() async throws {
        guard ProcessInfo.processInfo.environment["FUSION_CODEX_REAL_CATALOG_DIAGNOSTIC"] == "1" else {
            throw XCTSkip("Explicitly coordinated account catalog diagnostic is disabled")
        }
        // Coordinate app quit first; the production launcher owns the original account lock.
        do {
            let root = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Fusion/Subscriptions/Codex", isDirectory: true)
            let launch = try NativeCodexAccountLaunch.prepare(stateRoot: root)
            let transport = CatalogDiagnosticTransport(base: NativeCodexOwnedAccountTransport())
            let owner = NativeCodexAccountClient(launch: launch, transportFactory: { transport })
            let receipt = try await CatalogDiagnosticReceipt.capture(owner: owner, transport: transport, lease: launch.lease)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let output = try encoder.encode(receipt)
            let line = "FUSION_CODEX_CATALOG_DIAGNOSTIC " + String(decoding: output, as: UTF8.self)
            guard !Task.isCancelled else { throw CatalogDiagnosticFailure.cancelled }
            print(line)
        } catch {
            // Never interpolate vendor errors, account data, state paths or frames.
            XCTFail("Catalog diagnostic did not produce a complete, settled receipt")
        }
    }
}

final class NativeCodexCatalogDiagnosticTests: XCTestCase {
    func testCompletePaginationCountsOnlyReceiptAndOriginalLease() async throws {
        let marker = "PRIVATE-DIAGNOSTIC-MARKER"
        var hidden = Self.row(marker + "-hidden"); hidden["hidden"] = true
        hidden["supportedReasoningEfforts"] = [["reasoningEffort": "high", "description": marker]]
        var nonText = Self.row(marker + "-image"); nonText["inputModalities"] = ["image", marker]
        nonText["hidden"] = true
        let fixture = CatalogDiagnosticFixtureTransport(pages: [
            try Self.page([hidden, nonText], cursor: marker), try Self.page([Self.row(marker + "-last")])
        ])
        let (launch, transport, owner) = try fixtureOwner(fixture)
        let receipt = try await CatalogDiagnosticReceipt.capture(owner: owner, transport: transport, lease: launch.lease)
        XCTAssertEqual(receipt.pageCount, 2)
        XCTAssertEqual(receipt.pagesWithNextCursor, 1)
        XCTAssertEqual(receipt.rawCount, 3)
        XCTAssertEqual(receipt.acceptedCount, 2)
        XCTAssertEqual(receipt.hiddenRawCount, 2)
        XCTAssertEqual(receipt.hiddenAcceptedCount, 1)
        XCTAssertEqual(receipt.nonTextCount, 1)
        XCTAssertFalse(launch.lease.isHeld)
        let methods = await fixture.methods, lease = await fixture.receivedLease
        XCTAssertEqual(methods, ["account/read", "model/list", "model/list"])
        XCTAssertEqual(lease, ObjectIdentifier(launch.lease))
        let data = try JSONEncoder().encode(receipt)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains(marker))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["observedAtUTC", "clientVersion", "clientName", "clientIdentityVersion",
            "includeHidden", "pageCount", "pagesWithNextCursor", "rawCount", "acceptedCount", "hiddenRawCount",
            "hiddenAcceptedCount", "nonTextCount", "displayEvidence", "catalogFreshness", "outcome", "cleanup"])
        XCTAssertEqual(object["displayEvidence"] as? String, "not-observed")
        XCTAssertEqual(object["catalogFreshness"] as? String, "not-exposed-by-protocol")
    }

    func testDecoratorRefusesLoginAndEveryGenerationRouteBeforeForwarding() async throws {
        let fixture = CatalogDiagnosticFixtureTransport(pages: [])
        let transport = CatalogDiagnosticTransport(base: fixture)
        let forbidden: [NativeCodexProtocol.Request] = [
            .initialize, .loginChatGPT, .cancelLogin(loginID: "login"), .startThread,
            .textThread(model: "model"), .startTurn(threadID: "thread", prompt: "prompt"),
            .textTurn(threadID: "thread", prompt: "prompt"), .unloadTextThread(threadID: "thread"),
            .interrupt(threadID: "thread", turnID: "turn")
        ]
        for request in forbidden {
            do { _ = try await transport.request(request, timeout: .seconds(1)); XCTFail("Forbidden request was admitted") }
            catch { XCTAssertEqual(error as? CatalogDiagnosticFailure, .forbiddenRequest) }
        }
        let admission = NativeCodexAccountTextAdmission(slotID: UUID(), transportIdentity: ObjectIdentifier(transport))
        do {
            _ = try await transport.textEvents(model: "model", reasoningEffort: nil, transcript: "prompt",
                timeout: .seconds(1), admission: admission)
            XCTFail("Text dispatch was admitted")
        } catch { XCTAssertEqual(error as? CatalogDiagnosticFailure, .forbiddenRequest) }
        let methods = await fixture.methods, textCalls = await fixture.textCalls
        XCTAssertEqual(methods, []); XCTAssertEqual(textCalls, 0)
    }

    func testMalformedLaterPageDuplicateAndCursorCycleNeverProduceReceipt() async throws {
        let first = try Self.page([Self.row("first")], cursor: "next")
        let scenarios = [
            [first, Data(#"{"data":[{}]}"#.utf8)],
            [first, try Self.page([Self.row("first")])],
            [first, try Self.page([Self.row("second")], cursor: "next")]
        ]
        for pages in scenarios {
            let fixture = CatalogDiagnosticFixtureTransport(pages: pages)
            let (launch, transport, owner) = try fixtureOwner(fixture)
            await assertFailure(.requestFailed, owner: owner, transport: transport, lease: launch.lease)
            let drainCount = await fixture.drainCount
            XCTAssertEqual(drainCount, 1); XCTAssertFalse(launch.lease.isHeld)
        }
    }

    func testCancelledLookupDrainsWithoutReceipt() async throws {
        let started = expectation(description: "catalog request started")
        let fixture = CatalogDiagnosticFixtureTransport(pages: [try Self.page([Self.row("a")])],
            modelStarted: started, holdModel: true)
        let (launch, transport, owner) = try fixtureOwner(fixture)
        let task = Task { try await CatalogDiagnosticReceipt.capture(owner: owner, transport: transport, lease: launch.lease) }
        await fulfillment(of: [started], timeout: 1)
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled lookup produced a receipt") }
        catch { XCTAssertEqual(error as? CatalogDiagnosticFailure, .cancelled) }
        XCTAssertFalse(launch.lease.isHeld)
        let methods = await fixture.methods
        XCTAssertEqual(methods, ["account/read", "model/list"])
    }

    func testPendingAndUnknownCleanupNeverProduceReceiptOrReleaseLease() async throws {
        for state in [NativeRuntimeCleanupState.pending, .ownershipUnknown] {
            let fixture = CatalogDiagnosticFixtureTransport(pages: [try Self.page([Self.row("a")])], drainState: state)
            let (launch, transport, owner) = try fixtureOwner(fixture)
            await assertFailure(.cleanupUnsettled, owner: owner, transport: transport, lease: launch.lease)
            XCTAssertTrue(launch.lease.isHeld)
            let drainCount = await fixture.drainCount
            XCTAssertEqual(drainCount, 1)
        }
    }

    func testCancellationAtFinalReceiptHopDoesNotReturnSuccess() async throws {
        let entered = expectation(description: "final receipt hop reached")
        let gate = CatalogDiagnosticGate(entered: entered)
        addTeardownBlock { await gate.release() }
        let fixture = CatalogDiagnosticFixtureTransport(pages: [try Self.page([Self.row("a")])])
        let (launch, transport, owner) = try fixtureOwner(fixture)
        let task = Task {
            try await CatalogDiagnosticReceipt.capture(owner: owner, transport: transport,
                lease: launch.lease, receiptGate: gate)
        }
        await fulfillment(of: [entered], timeout: 1)
        XCTAssertFalse(launch.lease.isHeld)
        task.cancel()
        await gate.release()
        do { _ = try await task.value; XCTFail("Cancelled final receipt hop returned success") }
        catch { XCTAssertEqual(error as? CatalogDiagnosticFailure, .cancelled) }
        let drainCount = await fixture.drainCount
        XCTAssertEqual(drainCount, 1)
    }

    func testReceiptWaitsForTypedSettlement() async throws {
        let entered = expectation(description: "drain entered")
        let gate = CatalogDiagnosticGate()
        addTeardownBlock { await gate.release() }
        let fixture = CatalogDiagnosticFixtureTransport(pages: [try Self.page([Self.row("a")])],
            drainEntered: entered, drainGate: gate)
        let (launch, transport, owner) = try fixtureOwner(fixture)
        let task = Task {
            let receipt = try await CatalogDiagnosticReceipt.capture(owner: owner, transport: transport, lease: launch.lease)
            await gate.noteReceiptReturned()
            return receipt
        }
        await fulfillment(of: [entered], timeout: 1)
        let returned = await gate.receiptReturned
        XCTAssertFalse(returned)
        XCTAssertTrue(launch.lease.isHeld)
        await gate.release()
        let receipt = try await task.value
        XCTAssertEqual(receipt.cleanup, "settled"); XCTAssertFalse(launch.lease.isHeld)
    }

    func testForeignAccountChangeInvalidatesSuccessfulCatalog() async throws {
        let fixture = CatalogDiagnosticFixtureTransport(pages: [try Self.page([Self.row("a")])], accountChange: true)
        let (launch, transport, owner) = try fixtureOwner(fixture)
        await assertFailure(.accountChanged, owner: owner, transport: transport, lease: launch.lease)
        XCTAssertFalse(launch.lease.isHeld)
    }

    func testAbsentAccountDoesNotRequestCatalogOrLogin() async throws {
        let fixture = CatalogDiagnosticFixtureTransport(pages: [], accountPresent: false)
        let (launch, transport, owner) = try fixtureOwner(fixture)
        await assertFailure(.accountUnavailable, owner: owner, transport: transport, lease: launch.lease)
        let methods = await fixture.methods
        XCTAssertEqual(methods, ["account/read"]); XCTAssertFalse(launch.lease.isHeld)
    }

    private func fixtureOwner(_ fixture: CatalogDiagnosticFixtureTransport) throws
        -> (NativeCodexAccountLaunch, CatalogDiagnosticTransport, NativeCodexAccountClient) {
        let descriptor = Darwin.open("/dev/null", O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw CatalogDiagnosticFailure.requestFailed }
        let launch = NativeCodexAccountLaunch(arguments: [], directory: URL(fileURLWithPath: "/private/tmp"),
            environment: [:], lease: NativeCodexStateLease(descriptor))
        // Only synthetic descriptors need forced teardown after simulated unknown ownership.
        addTeardownBlock { launch.lease.releaseAfterOwnedDrain() }
        let transport = CatalogDiagnosticTransport(base: fixture)
        return (launch, transport, NativeCodexAccountClient(launch: launch, transportFactory: { transport }))
    }
    private func assertFailure(_ expected: CatalogDiagnosticFailure, owner: NativeCodexAccountClient,
        transport: CatalogDiagnosticTransport, lease: NativeCodexStateLease) async {
        do {
            _ = try await CatalogDiagnosticReceipt.capture(owner: owner, transport: transport, lease: lease)
            XCTFail("Failed diagnostic produced a receipt")
        } catch { XCTAssertEqual(error as? CatalogDiagnosticFailure, expected) }
    }
    private static func row(_ id: String) -> [String: Any] {
        ["id": id, "model": id, "displayName": "PRIVATE-DIAGNOSTIC-MARKER"]
    }
    private static func page(_ rows: [[String: Any]], cursor: String? = nil) throws -> Data {
        var object: [String: Any] = ["data": rows]
        if let cursor { object["nextCursor"] = cursor }
        return try JSONSerialization.data(withJSONObject: object)
    }
}

private enum CatalogDiagnosticFailure: Error, Equatable {
    case forbiddenRequest, requestFailed, accountUnavailable, accountChanged, cancelled, cleanupUnsettled
}

private struct CatalogDiagnosticReceipt: Encodable, Sendable {
    let observedAtUTC: String
    let clientVersion = NativeCodexProtocol.supportedVersion
    let clientName = "fusion"
    let clientIdentityVersion = "subscription-stage"
    let includeHidden = true
    let pageCount: Int
    let pagesWithNextCursor: Int
    let rawCount: Int
    let acceptedCount: Int
    let hiddenRawCount: Int
    let hiddenAcceptedCount: Int
    let nonTextCount: Int
    let displayEvidence = "not-observed"
    let catalogFreshness = "not-exposed-by-protocol"
    let outcome = "complete"
    let cleanup = "settled"

    static func capture(owner: NativeCodexAccountClient, transport: CatalogDiagnosticTransport,
        lease: NativeCodexStateLease, receiptGate: CatalogDiagnosticGate? = nil) async throws -> Self {
        let result: Result<[NativeCodexModel], CatalogDiagnosticFailure>
        do {
            try await owner.prepare()
            guard try await owner.readAccount() != nil else { throw CatalogDiagnosticFailure.accountUnavailable }
            result = .success(try await owner.models())
        } catch {
            result = .failure(Task.isCancelled ? .cancelled : (error as? CatalogDiagnosticFailure ?? .requestFailed))
        }
        let state = await owner.disconnectState()
        let finalState = await owner.cleanupState
        guard state == .settled, finalState == .settled, !lease.isHeld else {
            throw CatalogDiagnosticFailure.cleanupUnsettled
        }
        guard !Task.isCancelled else { throw CatalogDiagnosticFailure.cancelled }
        let models = try result.get()
        // The offline gate exposes cancellation after settlement, before the final actor hop.
        await receiptGate?.wait()
        let receipt = try await transport.receipt(accepted: models)
        guard !Task.isCancelled else { throw CatalogDiagnosticFailure.cancelled }
        return receipt
    }
}

private actor CatalogDiagnosticTransport: NativeCodexAccountTransporting {
    private let base: any NativeCodexAccountTransporting
    private let relay = AsyncStream<NativeCodexAccountEvent>.makeStream(bufferingPolicy: .bufferingOldest(16))
    private var pump: Task<Void, Never>?
    private var accountChanged = false
    private var drainState: NativeRuntimeCleanupState = .pending
    private var pageCount = 0, cursorPages = 0, rawCount = 0, acceptedCount = 0, hiddenRawCount = 0, hiddenAcceptedCount = 0

    init(base: any NativeCodexAccountTransporting) { self.base = base }
    func prepare(launch: NativeCodexAccountLaunch) async throws {
        try await base.prepare(launch: launch)
        let source = await base.events()
        pump = Task { [weak self] in
            for await event in source { await self?.record(event) }
            await self?.finishEvents()
        }
    }
    private func record(_ event: NativeCodexAccountEvent) {
        accountChanged = true
        relay.continuation.yield(event)
    }
    private func finishEvents() { relay.continuation.finish() }
    func events() async -> AsyncStream<NativeCodexAccountEvent> { relay.stream }
    func request(_ request: NativeCodexProtocol.Request, timeout: Duration) async throws -> Data {
        switch request {
        case .accountRead: return try await base.request(request, timeout: timeout)
        case .models:
            guard pageCount < 10 else { throw CatalogDiagnosticFailure.requestFailed }
            let data = try await base.request(request, timeout: timeout)
            let page = try NativeCodexModel.parsePage(data)
            guard rawCount + page.identifiers.count <= 1000,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = object["data"] as? [[String: Any]] else { throw CatalogDiagnosticFailure.requestFailed }
            // The production parser validated hidden's Boolean type; only counts survive this scope.
            hiddenRawCount += rows.filter { ($0["hidden"] as? Bool) == true }.count
            pageCount += 1; cursorPages += page.nextCursor == nil ? 0 : 1
            rawCount += page.identifiers.count; acceptedCount += page.models.count
            hiddenAcceptedCount += page.models.filter(\.isHidden).count
            return data
        default: throw CatalogDiagnosticFailure.forbiddenRequest
        }
    }
    func textEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration,
        admission: NativeCodexAccountTextAdmission) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        throw CatalogDiagnosticFailure.forbiddenRequest
    }
    var cleanupState: NativeRuntimeCleanupState { get async { await base.cleanupState } }
    func cancelAndDrainState() async -> NativeRuntimeCleanupState {
        drainState = await base.cancelAndDrainState()
        if drainState != .settled { pump?.cancel() }
        await pump?.value
        relay.continuation.finish()
        return drainState
    }
    func cancelAndDrain() async -> Bool { await cancelAndDrainState() == .settled }
    func receipt(accepted: [NativeCodexModel]) throws -> CatalogDiagnosticReceipt {
        guard drainState == .settled else { throw CatalogDiagnosticFailure.cleanupUnsettled }
        guard !accountChanged else { throw CatalogDiagnosticFailure.accountChanged }
        guard pageCount > 0, accepted.count == acceptedCount,
              accepted.filter(\.isHidden).count == hiddenAcceptedCount else { throw CatalogDiagnosticFailure.requestFailed }
        return .init(observedAtUTC: ISO8601DateFormatter().string(from: Date()), pageCount: pageCount,
            pagesWithNextCursor: cursorPages, rawCount: rawCount, acceptedCount: acceptedCount,
            hiddenRawCount: hiddenRawCount, hiddenAcceptedCount: hiddenAcceptedCount, nonTextCount: rawCount - acceptedCount)
    }
}

private actor CatalogDiagnosticFixtureTransport: NativeCodexAccountTransporting {
    private let pair = AsyncStream<NativeCodexAccountEvent>.makeStream()
    private var pages: [Data]
    private let accountPresent: Bool
    private let accountChange: Bool
    private let drainResult: NativeRuntimeCleanupState
    private let modelStarted: XCTestExpectation?
    private let holdModel: Bool
    private let drainEntered: XCTestExpectation?
    private let drainGate: CatalogDiagnosticGate?
    private(set) var methods: [String] = []
    private(set) var receivedLease: ObjectIdentifier?
    private(set) var textCalls = 0, drainCount = 0
    private var state: NativeRuntimeCleanupState = .pending
    init(pages: [Data], accountPresent: Bool = true, accountChange: Bool = false,
        drainState: NativeRuntimeCleanupState = .settled, modelStarted: XCTestExpectation? = nil,
        holdModel: Bool = false, drainEntered: XCTestExpectation? = nil, drainGate: CatalogDiagnosticGate? = nil) {
        self.pages = pages; self.accountPresent = accountPresent; self.accountChange = accountChange
        drainResult = drainState; self.modelStarted = modelStarted; self.holdModel = holdModel
        self.drainEntered = drainEntered; self.drainGate = drainGate
    }
    func prepare(launch: NativeCodexAccountLaunch) async throws { receivedLease = ObjectIdentifier(launch.lease) }
    func events() async -> AsyncStream<NativeCodexAccountEvent> { pair.stream }
    func request(_ request: NativeCodexProtocol.Request, timeout: Duration) async throws -> Data {
        switch request {
        case .accountRead:
            methods.append("account/read")
            return Data((accountPresent
                ? #"{"account":{"type":"chatgpt","planType":"pro","email":"PRIVATE-DIAGNOSTIC-MARKER","id":"PRIVATE-DIAGNOSTIC-MARKER"}}"#
                : #"{"account":null}"#).utf8)
        case .models:
            methods.append("model/list"); modelStarted?.fulfill()
            if holdModel { try await Task.sleep(for: .seconds(5)) }
            if accountChange { pair.continuation.yield(.accountChanged) }
            guard !pages.isEmpty else { throw CatalogDiagnosticFailure.requestFailed }
            return pages.removeFirst()
        default:
            methods.append("forbidden"); throw CatalogDiagnosticFailure.forbiddenRequest
        }
    }
    func textEvents(model: String, reasoningEffort: String?, transcript: String, timeout: Duration,
        admission: NativeCodexAccountTextAdmission) async throws -> AsyncThrowingStream<NativeCodexTextEvent, Error> {
        textCalls += 1; throw CatalogDiagnosticFailure.forbiddenRequest
    }
    var cleanupState: NativeRuntimeCleanupState { state }
    func cancelAndDrainState() async -> NativeRuntimeCleanupState {
        drainCount += 1; drainEntered?.fulfill()
        await drainGate?.wait()
        state = drainResult; pair.continuation.finish()
        return state
    }
    func cancelAndDrain() async -> Bool { await cancelAndDrainState() == .settled }
}

private actor CatalogDiagnosticGate {
    private let entered: XCTestExpectation?
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var receiptReturned = false
    init(entered: XCTestExpectation? = nil) { self.entered = entered }
    func noteReceiptReturned() { receiptReturned = true }
    func wait() async {
        entered?.fulfill()
        guard !released else { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func release() { released = true; waiter?.resume(); waiter = nil }
}
