import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeAccountRavenControllerTests: XCTestCase {
    private let agent = NativeAccountRavenAgent(id: "synthetic-raven", name: "Studio Raven", status: .online,
        models: [.init(id: "explicit", name: "Explicit model", provider: "fixture"),
                 .init(id: "default", name: "Default model", provider: "fixture")],
        defaultModelID: "default")

    func testResumeKeepsRunAndSequenceWithoutCreatingAnAdditionalRun() async throws {
        let client = ControlledAccountRaven([agent])
        let controller = makeController()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        let start = try await send("Review the synthetic workspace.", through: controller, client: client)
        await client.event(start.runID, 1, .started)
        await client.event(start.runID, 2, .reply("First "))
        await client.closeStream(start.runID)
        try await wait("resume after delivered sequence") { await client.resumes.count == 1 }
        let resumes = await client.resumes
        XCTAssertEqual(resumes, [.init(runID: start.runID, after: 2)])
        await client.event(start.runID, 3, .reply("reply."))
        await client.event(start.runID, 4, .finished(.complete))
        try await wait("completed replay") { !controller.isRunActive }
        XCTAssertEqual(controller.messages.map(\.text), ["Review the synthetic workspace.", "First reply."])
        let starts = await client.starts
        XCTAssertEqual(starts.count, 1)
    }

    func testAmbiguousStartOnlyResumesItsOriginalIdentifier() async throws {
        let client = ControlledAccountRaven([agent], failFirstStart: true)
        let controller = makeController()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        let start = try await send("Use the same request.", through: controller, client: client)
        try await wait("ambiguous acknowledgement recovered") { await client.resumes == [.init(runID: start.runID, after: 0)] }
        await client.event(start.runID, 1, .started)
        await client.event(start.runID, 2, .finished(.complete))
        try await wait("run finishes") { !controller.isRunActive }
        let starts = await client.starts
        XCTAssertEqual(starts.map(\.runID), [start.runID])
    }

    func testExplicitStaleModelNeverFallsBackToDefault() async throws {
        let client = ControlledAccountRaven([agent])
        let controller = makeController()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        try await wait("models available") { controller.canSend }
        controller.selectModel("explicit")
        await client.setAgents([.init(id: agent.id, name: agent.name, status: .online,
            models: [try XCTUnwrap(agent.models.last)], defaultModelID: "default")])
        try await wait("model disappearance") { controller.models.count == 1 }
        controller.draft = "Use the explicit selection."
        controller.sendDraft()
        XCTAssertEqual(controller.modelSelectionLabel, "Model unavailable")
        XCTAssertFalse(controller.canSend)
        XCTAssertEqual(controller.draft, "Use the explicit selection.")
        let refusedStarts = await client.starts
        XCTAssertTrue(refusedStarts.isEmpty)
        controller.resetModelSelection()
        controller.sendDraft()
        try await wait("explicit reset admits a request") { await client.starts.count == 1 }
        let starts = await client.starts
        XCTAssertNil(starts.first?.modelID)
    }

    func testExpiredStartKeepsDraftAndOnlyManualRetryUsesFreshID() async throws {
        let client = ControlledAccountRaven([agent])
        let controller = makeController()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        let first = try await send("Keep this draft.", through: controller, client: client)
        await client.event(first.runID, 1, .error("start_expired"))
        try await wait("restored draft") { controller.lastStartExpiredPrompt != nil }
        XCTAssertEqual(controller.draft, "Keep this draft.")
        let originalStarts = await client.starts
        XCTAssertEqual(originalStarts.count, 1)
        controller.retryExpiredPrompt()
        try await wait("explicit retry") { await client.starts.count == 2 }
        let starts = await client.starts
        let retry = try XCTUnwrap(starts.last)
        XCTAssertNotEqual(retry.runID, first.runID)
        XCTAssertEqual(retry.chatID, first.chatID)
        XCTAssertEqual(retry.text, first.text)
        XCTAssertGreaterThanOrEqual(retry.sentAt, first.sentAt)
    }

    func testApprovalWinnerIsAuthoritativeInEitherOrder() async throws {
        let client = ControlledAccountRaven([agent], decisionResult: false)
        let controller = makeController()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        let start = try await send("Review two requests.", through: controller, client: client)
        let deadline = Date().addingTimeInterval(60)
        await client.event(start.runID, 1, .started)
        await client.event(start.runID, 2, .approval(id: "worker-first", summary: "First", deadline: deadline))
        await client.event(start.runID, 3, .approvalResult(id: "worker-first", allow: true))
        try await wait("worker authority arrives first") { self.approval("worker-first", controller) == true }
        controller.decide(approvalID: "worker-first", allow: false)
        XCTAssertEqual(approval("worker-first", controller), true)
        await client.event(start.runID, 4, .approval(id: "client-first", summary: "Second", deadline: deadline))
        try await wait("second approval is pending") { controller.hasPendingApproval }
        controller.decide(approvalID: "client-first", allow: true)
        try await wait("Cloud reply returns the committed winner") { self.approval("client-first", controller) == false }
        await client.event(start.runID, 5, .approvalResult(id: "client-first", allow: false))
        await client.event(start.runID, 6, .finished(.complete))
        try await wait("run ended") { !controller.isRunActive }
        let requests = await client.decisions
        XCTAssertEqual(requests, [.init(runID: start.runID, id: "client-first", allow: true)])
        XCTAssertEqual(approval("client-first", controller), false)
    }

    func testStopSurvivesGrantRotationAndUsesSameRun() async throws {
        let original = ControlledAccountRaven([agent], holdStop: true)
        let replacement = ControlledAccountRaven([agent])
        let controller = makeController()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        let identity = try scope()
        controller.bind(scope: identity, grantID: UUID(), client: original)
        let start = try await send("Stop this synthetic run.", through: controller, client: original)
        await original.event(start.runID, 1, .started)
        try await wait("first event consumed") { !controller.messages.isEmpty }
        controller.stop()
        try await wait("original Stop is pending") { await original.stops == [start.runID] }
        controller.bind(scope: identity, grantID: UUID(), client: replacement)
        try await wait("new lease reissues Stop and resumes the run") {
            let stops = await replacement.stops
            let resumes = await replacement.resumes
            return stops == [start.runID] && resumes == [.init(runID: start.runID, after: 1)]
        }
        await replacement.event(start.runID, 2, .finished(.stopped))
        try await wait("authoritative stopped frame") { !controller.isRunActive }
        let replacementStarts = await replacement.starts
        XCTAssertTrue(replacementStarts.isEmpty)
        XCTAssertEqual(controller.messages.last?.text, "Reply stopped.")
    }

    func testStopBeforeDispatchNeverCreatesARun() async throws {
        let client = ControlledAccountRaven([agent])
        let controller = makeController()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        try await wait("Raven is ready") { controller.canSend }
        controller.draft = "Cancel before sending."
        controller.sendDraft()
        controller.stop()
        try await Task.sleep(for: .milliseconds(25))
        let starts = await client.starts
        let stops = await client.stops
        XCTAssertTrue(starts.isEmpty)
        XCTAssertTrue(stops.isEmpty)
        XCTAssertEqual(controller.draft, "Cancel before sending.")
        XCTAssertFalse(controller.isRunActive)
    }

    func testRavenOffDuringRunAndAccountSwitchClearTheRightState() async throws {
        let client = ControlledAccountRaven([agent])
        let controller = makeController()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        let start = try await send("Old account conversation.", through: controller, client: client)
        await client.event(start.runID, 1, .started)
        try await wait("old account run started") { !controller.messages.isEmpty }
        await client.setAgents([])
        try await wait("Raven Off ends the current run") { controller.availability == .unavailable && !controller.isRunActive }
        XCTAssertFalse(controller.canSend)
        await client.revokeDirectory()
        try await wait("Cloud revoked the session") { controller.availability == .revoked }
        XCTAssertFalse(controller.canSend)
        XCTAssertTrue(controller.messages.isEmpty)
        controller.bind(scope: nil, grantID: nil, client: nil)
        XCTAssertEqual(controller.availability, .signedOut)
        XCTAssertTrue(controller.messages.isEmpty)
        XCTAssertEqual(controller.draft, "")
        let other = ControlledAccountRaven([])
        controller.bind(scope: try scope(owner: "fixture-other-owner"), grantID: UUID(), client: other)
        await client.event(start.runID, 2, .reply("Late old-account data."))
        try await wait("other account has no agents") { controller.availability == .noAgent }
        XCTAssertTrue(controller.agents.isEmpty)
        XCTAssertTrue(controller.messages.isEmpty)
        XCTAssertFalse(controller.canSend)
    }

    private func makeController() -> NativeAccountRavenController {
        NativeAccountRavenController(sleep: { duration in
            try await Task.sleep(for: duration >= .seconds(12) ? .milliseconds(70) : .milliseconds(5))
        })
    }

    private func scope(owner: String = "fixture-owner") throws -> NativeCredentialKey {
        NativeCredentialKey(account: .init(issuer: try NativeIssuer("https://cloud.example.test"), ownerId: owner),
                            sessionId: UUID())
    }

    private func send(_ draft: String, through controller: NativeAccountRavenController,
                      client: ControlledAccountRaven) async throws -> NativeAccountRavenStart {
        try await wait("Raven is ready") { controller.canSend }
        controller.draft = draft
        controller.sendDraft()
        try await wait("first request captured") { await client.starts.count == 1 }
        let starts = await client.starts
        return try XCTUnwrap(starts.first)
    }

    private func wait(_ description: String, until condition: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !(await condition()) {
            if Date() >= deadline {
                XCTFail("Timed out waiting for \(description)")
                throw URLError(.timedOut)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func approval(_ id: String, _ controller: NativeAccountRavenController) -> Bool? {
        for message in controller.messages {
            if case .approval(let key, _, let result) = message.kind, key == id { return result }
        }
        return nil
    }
}

private actor ControlledAccountRaven: NativeAccountRavenServing {
    struct Resume: Equatable {
        let runID: UUID
        let after: Int
    }
    struct Decision: Equatable {
        let runID: UUID
        let id: String
        let allow: Bool
    }

    private var directory: [NativeAccountRavenAgent]
    private var directoryRevoked = false
    private var streams: [UUID: AsyncThrowingStream<NativeAccountRavenEvent, Error>.Continuation] = [:]
    private(set) var starts: [NativeAccountRavenStart] = []
    private(set) var resumes: [Resume] = []
    private(set) var decisions: [Decision] = []
    private(set) var stops: [UUID] = []
    private let decisionResult: Bool
    private let holdStop: Bool
    private let failFirstStart: Bool

    init(_ directory: [NativeAccountRavenAgent], decisionResult: Bool = true,
         holdStop: Bool = false, failFirstStart: Bool = false) {
        self.directory = directory
        self.decisionResult = decisionResult
        self.holdStop = holdStop
        self.failFirstStart = failFirstStart
    }

    func agents() async throws -> [NativeAccountRavenAgent] {
        if directoryRevoked { throw NativeAccountRavenError.server(status: 401, code: "session_revoked") }
        return directory
    }
    func setAgents(_ agents: [NativeAccountRavenAgent]) { directory = agents }
    func revokeDirectory() { directoryRevoked = true }

    func start(_ request: NativeAccountRavenStart) async throws -> AsyncThrowingStream<NativeAccountRavenEvent, Error> {
        starts.append(request)
        if failFirstStart && starts.count == 1 { throw URLError(.networkConnectionLost) }
        return stream(request.runID)
    }

    func resume(runID: UUID, after: Int) async throws -> AsyncThrowingStream<NativeAccountRavenEvent, Error> {
        resumes.append(.init(runID: runID, after: after))
        return stream(runID)
    }

    private func stream(_ id: UUID) -> AsyncThrowingStream<NativeAccountRavenEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<NativeAccountRavenEvent, Error>.makeStream()
        streams[id] = continuation
        return stream
    }

    func event(_ runID: UUID, _ sequence: Int, _ kind: NativeAccountRavenEvent.Kind) {
        streams[runID]?.yield(.init(runID: runID, seq: sequence, kind: kind))
    }

    func closeStream(_ runID: UUID) { streams.removeValue(forKey: runID)?.finish() }

    func decide(runID: UUID, approvalID: String, allow: Bool) async throws -> Bool {
        decisions.append(.init(runID: runID, id: approvalID, allow: allow))
        return decisionResult
    }

    func stop(runID: UUID) async throws {
        stops.append(runID)
        if holdStop { try await Task.sleep(for: .seconds(30)) }
    }
}
