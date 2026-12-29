import AppKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeAccountRavenControllerTests: XCTestCase {
    private let agent = NativeAccountRavenAgent(id: "synthetic-raven", name: "Studio Raven", status: .online,
        models: [.init(id: "explicit", name: "Explicit model", provider: "fixture"),
                 .init(id: "default", name: "Default model", provider: "fixture")],
        defaultModelID: "default", localityByModelID: ["explicit": "local", "default": "local"])

    func testIdentityCacheOffersColdOfflineChatWithoutTakingPriorityOverThePairedFallback() async throws {
        let controller = makeController()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        XCTAssertFalse(controller.offersAccountChat(pairedRavenIsLinked: false, hasCachedIdentity: false))
        XCTAssertTrue(controller.offersAccountChat(pairedRavenIsLinked: false, hasCachedIdentity: true))
        let legacy = ControlledAccountRaven([], supportsPrivacy: false)
        await legacy.failThreads([NativeAccountRavenError.server(status: 404, code: "request_failed")])
        controller.bind(scope: try scope(), grantID: UUID(), client: legacy)
        try await wait("no agent or shared history") { controller.availability == .noAgent && controller.showsLegacyChat }
        XCTAssertFalse(controller.offersAccountChat(pairedRavenIsLinked: false, hasCachedIdentity: true))
        XCTAssertFalse(controller.offersAccountChat(pairedRavenIsLinked: true, hasCachedIdentity: true))
    }

    func testAccountRavenStartsOffEvenWithAnAdvertisedClient() async throws {
        let client = ControlledAccountRaven([agent])
        let controller = NativeAccountRavenController()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        controller.refreshThread()
        try await Task.sleep(for: .milliseconds(100))
        let directoryReads = await client.directoryReads
        let threadReads = await client.threadReads
        XCTAssertFalse(controller.ravenVisibilityEnabled)
        XCTAssertFalse(controller.shouldShowInSidebar)
        XCTAssertEqual(directoryReads, 0)
        XCTAssertEqual(threadReads, 0)
    }

    func testEmptyAdvertisedAccountStaysHiddenUntilANodeAppears() async throws {
        let client = ControlledAccountRaven([])
        let controller = makeController()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        try await wait("empty catalog and shared thread") {
            controller.availability == .noAgent && controller.transcriptGeneration == "original"
        }
        XCTAssertFalse(controller.shouldShowInSidebar)
        XCTAssertFalse(controller.offersAccountChat(pairedRavenIsLinked: false, hasCachedIdentity: false))
        await client.setAgents([agent])
        try await wait("new Raven becomes available") { controller.shouldShowInSidebar && controller.availability == .online }
    }

    func testDeviceVisibilityPausesOwnReadsAndKeepsDraftAndRunningReply() async throws {
        let client = ControlledAccountRaven([agent])
        let controller = makeController()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.setRavenVisibilityEnabled(false)
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        controller.draft = "Keep this draft."
        controller.refreshThread()
        try await Task.sleep(for: .milliseconds(100))
        let coldDirectoryReads = await client.directoryReads
        let coldThreadReads = await client.threadReads
        XCTAssertEqual(coldDirectoryReads, 0)
        XCTAssertEqual(coldThreadReads, 0)
        XCTAssertFalse(controller.offersAccountChat(pairedRavenIsLinked: false, hasCachedIdentity: true))

        controller.setRavenVisibilityEnabled(true)
        try await wait("Raven is ready after showing it") { controller.canSend }
        XCTAssertEqual(controller.draft, "Keep this draft.")
        let start = try await send("A reply already running.", through: controller, client: client)
        await client.event(start.runID, 1, .started)
        try await wait("the submitted message") { controller.messages.contains { $0.text == start.text } }
        controller.draft = "Next draft."
        controller.setRavenVisibilityEnabled(false)
        let directoryReads = await client.directoryReads
        let threadReads = await client.threadReads
        XCTAssertFalse(controller.shouldShowInSidebar)
        XCTAssertTrue(controller.isRunActive)
        await client.event(start.runID, 2, .reply("The reply completed while hidden."))
        await client.event(start.runID, 3, .finished(.complete))
        try await wait("the existing reply finishes") { !controller.isRunActive }
        controller.refreshThread()
        try await Task.sleep(for: .milliseconds(140))
        let finalDirectoryReads = await client.directoryReads
        let finalThreadReads = await client.threadReads
        let finalStops = await client.stops
        XCTAssertEqual(finalDirectoryReads, directoryReads)
        XCTAssertEqual(finalThreadReads, threadReads)
        XCTAssertTrue(finalStops.isEmpty)
        XCTAssertTrue(controller.messages.contains { $0.text == "The reply completed while hidden." })
        controller.setRavenVisibilityEnabled(true)
        try await wait("read resumes") { await client.directoryReads > directoryReads }
        XCTAssertEqual(controller.draft, "Next draft.")
    }

    func testCloudNoticeChoiceIsAccountScopedAndNewExternalDestinationStillShows() async throws {
        let suite = "fusion.test.raven-notice.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let routedAgent = NativeAccountRavenAgent(id: "notice-raven", name: "Raven", status: .online,
            models: [.init(id: "local", name: "Local", provider: "fixture"),
                     .init(id: "remote-a", name: "Remote A", provider: "fixture"),
                     .init(id: "remote-b", name: "Remote B", provider: "fixture")],
            defaultModelID: "local", localityByModelID: ["local": "local", "remote-a": "remote", "remote-b": "remote"])
        let controller = NativeAccountRavenController(ravenVisibilityEnabled: true, noticeDefaults: defaults)
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        let activeScope = try scope()
        controller.bind(scope: activeScope, grantID: UUID(), client: ControlledAccountRaven([routedAgent]))
        try await wait("notice route loads") { controller.selectedRecipient != nil }
        XCTAssertTrue(controller.showsCloudNotice)
        controller.dismissCloudNotice()
        XCTAssertFalse(controller.showsCloudNotice)
        controller.bind(scope: activeScope, grantID: UUID(), client: ControlledAccountRaven([routedAgent]))
        XCTAssertFalse(controller.showsCloudNotice)
        controller.neverShowCloudNotice()
        XCTAssertTrue(controller.cloudNoticeSavedForCurrentAccount)
        controller.selectModel("remote-a")
        XCTAssertTrue(controller.showsCloudNotice)
        controller.dismissCloudNotice()
        XCTAssertTrue(controller.showsCloudNotice)
        controller.selectModel("remote-b")
        XCTAssertTrue(controller.showsCloudNotice)
        controller.selectModel("local")
        XCTAssertFalse(controller.showsCloudNotice)

        controller.bind(scope: try scope(), grantID: UUID(), client: ControlledAccountRaven([routedAgent]))
        try await wait("same account reloads") { controller.selectedRecipient != nil }
        XCTAssertFalse(controller.showsCloudNotice)
        controller.bind(scope: try scope(owner: "other-owner"), grantID: UUID(), client: ControlledAccountRaven([routedAgent]))
        try await wait("other account loads") { controller.selectedRecipient != nil }
        XCTAssertTrue(controller.showsCloudNotice)
        let otherIssuer = NativeCredentialKey(account: .init(issuer: try NativeIssuer("https://another.example.test"),
            ownerId: "fixture-owner"), sessionId: UUID())
        controller.bind(scope: otherIssuer, grantID: UUID(), client: ControlledAccountRaven([routedAgent]))
        try await wait("other server loads") { controller.selectedRecipient != nil }
        XCTAssertTrue(controller.showsCloudNotice)
    }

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

    func testContextWithdrawalDropsRenderedAndReplayedReplyAcrossRefreshAndNewSession() async throws {
        let suite = "fusion.test.raven-withdrawal.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = ControlledAccountRaven([agent]), chat = UUID(), earlierRun = UUID()
        let earlier = contextWithdrawalRows(earlierRun: earlierRun, withdrawnRun: nil)
        await client.setSharedPage(contextWithdrawalPage(chat, rows: earlier, head: 2))
        let controller = makeController(defaults: defaults)
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        let start = try await send("Review synced context.", through: controller, client: client)
        XCTAssertEqual(start.privacyReview?.review.context.revision, 1)
        await client.event(start.runID, 1, .started)
        await client.event(start.runID, 2, .reply("Withdrawn partial"))
        try await wait("withdrawn partial was rendered before permission changed") {
            controller.messages.contains { $0.text == "Withdrawn partial" }
        }

        await client.closeStream(start.runID)
        try await wait("resume uses the delivered partial's cursor") {
            await client.resumes == [.init(runID: start.runID, after: 2)]
        }
        // Simulate an older Cloud committing the withheld reply and replaying queued bytes.
        let oldRows = contextWithdrawalRows(earlierRun: earlierRun, withdrawnRun: start.runID,
                                            withdrawnReply: "Withdrawn partial queued secret")
        await client.setSharedPage(contextWithdrawalPage(chat, rows: oldRows, head: 4))
        await client.setPrivacyContext(enabled: false, revision: 2)
        await client.event(start.runID, 3, .reply(" queued secret"))
        await client.event(start.runID, 4, .error("context_changed"))
        try await wait("withdrawal terminal and old-server thread refresh settle") {
            !controller.isRunActive && controller.canSend && controller.historyRows.count >= 3
        }
        controller.refreshThread()
        XCTAssertEqual(controller.messages.map(\.text), ["Earlier user.", "Earlier answer.", start.text],
                       "The old replay and committed assistant row must not restore withdrawn text.")
        XCTAssertEqual(controller.historyRows.map(\.text), ["Earlier user.", "Earlier answer.", start.text])

        let reopened = makeController(defaults: defaults)
        defer { reopened.bind(scope: nil, grantID: nil, client: nil) }
        reopened.bind(scope: try scope(), grantID: UUID(), client: client)
        try await wait("a new session reads the same account's old-server thread") { reopened.canSend }
        XCTAssertEqual(reopened.messages.map(\.text), ["Earlier user.", "Earlier answer.", start.text])
        XCTAssertEqual(reopened.historyRows.map(\.text), ["Earlier user.", "Earlier answer.", start.text])

        reopened.bind(scope: try scope(owner: "different-synthetic-owner"), grantID: UUID(), client: client)
        try await wait("another account has its own history") { reopened.canSend }
        XCTAssertEqual(reopened.historyRows.last?.runId, start.runID)
        XCTAssertEqual(reopened.historyRows.last?.role, .assistant)
    }

    func testContextWithdrawalDropsAssistantAlreadyReadBeforeTerminal() async throws {
        let client = ControlledAccountRaven([agent]), controller = makeController(), chat = UUID(), earlierRun = UUID()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        await client.setSharedPage(contextWithdrawalPage(chat,
            rows: contextWithdrawalRows(earlierRun: earlierRun, withdrawnRun: nil), head: 2))
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        let start = try await send("Review synced context.", through: controller, client: client)
        await client.event(start.runID, 1, .started)
        await client.event(start.runID, 2, .reply("Withdrawn partial"))
        await client.event(start.runID, 3, .approval(id: "synthetic-approval", summary: "Withdrawn approval summary",
            deadline: Date().addingTimeInterval(60)))
        await client.event(start.runID, 4, .approvalResult(id: "synthetic-approval", allow: true))
        try await wait("in-flight reply is rendered") { controller.messages.contains { $0.text == "Withdrawn partial" } }
        try await wait("resolved approval summary is present") { self.approval("synthetic-approval", controller) == true }
        await client.setSharedPage(contextWithdrawalPage(chat,
            rows: contextWithdrawalRows(earlierRun: earlierRun, withdrawnRun: start.runID,
                                        withdrawnReply: "Withdrawn committed answer"), head: 4))
        controller.refreshThread()
        try await wait("the assistant row arrived in an earlier thread read") {
            controller.historyRows.contains { $0.runId == start.runID && $0.role == .assistant }
        }
        await client.setPrivacyContext(enabled: false, revision: 2)
        await client.event(start.runID, 5, .error("context_changed"))
        try await wait("withdrawal terminal settled") { !controller.isRunActive }
        XCTAssertEqual(controller.messages.map(\.text), ["Earlier user.", "Earlier answer.", start.text])
        XCTAssertEqual(controller.historyRows.map(\.text), ["Earlier user.", "Earlier answer.", start.text])
    }

    func testContextWithdrawalPayloadFreeReplayKeepsCursorAndReviewedThread() async throws {
        let client = ControlledAccountRaven([agent]), controller = makeController(), chat = UUID(), earlierRun = UUID()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        await client.setSharedPage(contextWithdrawalPage(chat,
            rows: contextWithdrawalRows(earlierRun: earlierRun, withdrawnRun: nil), head: 2))
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        let start = try await send("Review synced context.", through: controller, client: client)
        await client.event(start.runID, 1, .started)
        await client.event(start.runID, 2, .reply("Withdrawn partial"))
        try await wait("partial rendered before fixed-server replay") {
            controller.messages.contains { $0.text == "Withdrawn partial" }
        }
        await client.closeStream(start.runID)
        try await wait("fixed-server replay resumes after the same cursor") {
            await client.resumes == [.init(runID: start.runID, after: 2)]
        }
        // The fixed server emits payload-free, idempotent started frames for retired positions.
        await client.setSharedPage(contextWithdrawalPage(chat,
            rows: contextWithdrawalRows(earlierRun: earlierRun, withdrawnRun: start.runID), head: 3))
        await client.setPrivacyContext(enabled: false, revision: 2)
        await client.event(start.runID, 3, .started)
        await client.event(start.runID, 4, .error("context_changed"))
        try await wait("fixed-server terminal and review settle") { !controller.isRunActive && controller.canSend }
        XCTAssertEqual(controller.lastFailedRun?.lastSequence, 4)
        XCTAssertEqual(controller.lastFailedRun?.code, "context_changed")
        XCTAssertEqual(controller.messages.map(\.text), ["Earlier user.", "Earlier answer.", start.text])
        XCTAssertEqual(controller.historyRows.map(\.text), ["Earlier user.", "Earlier answer.", start.text])
        controller.draft = "Normal next request."
        controller.sendDraft()
        try await wait("same reviewed thread accepts the next request") { await client.starts.count == 2 }
        let starts = await client.starts
        XCTAssertEqual(starts[1].privacyReview?.review.thread.headSequence, 3)
        XCTAssertNotEqual(starts[0].runID, starts[1].runID)
    }

    private func contextWithdrawalRows(earlierRun: UUID, withdrawnRun: UUID?,
                                       withdrawnReply: String? = nil) -> [NativeAccountRavenThread.Message] {
        var rows: [NativeAccountRavenThread.Message] = [
            .init(sequence: 1, runId: earlierRun, createdAt: 1, role: .user, text: "Earlier user.", model: nil),
            .init(sequence: 2, runId: earlierRun, createdAt: 2, role: .assistant, text: "Earlier answer.", model: nil),
        ]
        if let withdrawnRun {
            rows.append(.init(sequence: 3, runId: withdrawnRun, createdAt: 3, role: .user,
                              text: "Review synced context.", model: nil))
            if let withdrawnReply {
                rows.append(.init(sequence: 4, runId: withdrawnRun, createdAt: 4, role: .assistant,
                                  text: withdrawnReply, model: nil))
            }
        }
        return rows
    }

    private func contextWithdrawalPage(_ chat: UUID, rows: [NativeAccountRavenThread.Message],
                                       head: Int) -> NativeAccountRavenThread {
        .init(chatId: chat, generation: "withdrawal", messages: rows, headSequence: head,
              hasOlder: false, hasMore: false, reset: false, activeRunId: nil)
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

    func testReplayPressurePreservesCursorAndStopDuringBackoff() async throws {
        let client = ControlledAccountRaven([agent])
        let controller = NativeAccountRavenController(ravenVisibilityEnabled: true, sleep: { duration in
            try await Task.sleep(for: duration == .seconds(2) ? duration : .milliseconds(20))
        })
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        let start = try await send("One accepted prompt.", through: controller, client: client)
        await client.event(start.runID, 1, .started)
        await client.event(start.runID, 2, .reply("Incomplete"))
        try await wait("stream advances through the partial reply") { controller.messages.count == 2 }
        await client.setReplayFailures([.temporary(status: 429, retryAfter: 2)])
        await client.closeStream(start.runID, throwing: URLError(.networkConnectionLost))
        try await wait("pressure is shown while retaining the original run") { controller.connectionNotice != nil }
        XCTAssertFalse(controller.canSend)
        controller.stop()
        try await wait("acknowledged Stop during replay backoff") { !controller.isRunActive }
        let starts = await client.starts
        let resumes = await client.resumes
        let stops = await client.stops
        XCTAssertEqual(starts.map(\.runID), [start.runID])
        XCTAssertEqual(resumes, [.init(runID: start.runID, after: 2)])
        XCTAssertEqual(stops, [start.runID])
        XCTAssertEqual(controller.messages.map(\.text), ["One accepted prompt."])
    }

    func testMalformedStartReconcilesTheOriginalRunBeforeGivingUp() async throws {
        let client = ControlledAccountRaven([agent])
        let controller = makeController()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        let start = try await send("An accepted prompt with a damaged response.", through: controller, client: client)
        await client.closeStream(start.runID, throwing: NativeAccountRavenError.invalidResponse)
        try await wait("same run is reconciled") {
            await client.resumes == [.init(runID: start.runID, after: 0)]
        }
        XCTAssertEqual(controller.draft, "")
        await client.event(start.runID, 1, .started)
        await client.event(start.runID, 2, .reply("Recovered once."))
        await client.event(start.runID, 3, .finished(.complete))
        try await wait("one reply from the same run") { !controller.isRunActive }
        let starts = await client.starts
        XCTAssertEqual(starts.map(\.runID), [start.runID])
        XCTAssertEqual(controller.messages.map(\.text), [start.text, "Recovered once."])
    }

    func testColdSharedRunBlocksSendAndOffersStopWithoutTakingOverApprovals() async throws {
        let client = ControlledAccountRaven([agent], stopFailures: [.temporary(status: 429, retryAfter: 2)])
        let controller = makeController()
        let id = UUID(), chat = UUID()
        await client.setSharedPage(thread(chat, generation: "original", runID: id))
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        try await wait("cold run is shown") { controller.isRunActive && controller.availability == .online }
        XCTAssertFalse(controller.hasPendingApproval)
        XCTAssertFalse(controller.canSend)
        controller.draft = "A new  unsent draft\non another device."
        controller.sendDraft()
        controller.decide(approvalID: "another-session", allow: true)

        controller.stop()
        try await wait("rejected Stop is reported") { controller.chatError?.contains("couldn't confirm") == true }
        XCTAssertTrue(controller.isRunActive)
        XCTAssertFalse(controller.canSend)
        controller.stop()
        try await wait("retry and thread acknowledgement settled") { controller.canSend }
        let starts = await client.starts
        let resumes = await client.resumes
        let decisions = await client.decisions
        let stops = await client.stops
        XCTAssertTrue(starts.isEmpty)
        XCTAssertTrue(resumes.isEmpty)
        XCTAssertTrue(decisions.isEmpty)
        XCTAssertEqual(stops, [id, id])
        XCTAssertEqual(controller.draft, "A new  unsent draft\non another device.")
    }

    func testExternalReviewResetsOnRecipientContextDraftAndSuccessiveSends() async throws {
        let catalog = NativeAccountRavenAgent(id: agent.id, name: agent.name, status: .online,
            models: [agent.models[1], .init(id: "a", name: "Same name", provider: "Fixture A"),
                     .init(id: "b", name: "Same name", provider: "Fixture B")],
            defaultModelID: "default", localityByModelID: ["default": "local", "a": "remote", "b": "remote"])
        let client = ControlledAccountRaven([catalog])
        let controller = makeController()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        try await wait("verified local default") { controller.canSend }
        XCTAssertEqual(controller.selectedRecipient, "Your server")
        controller.draft = "Exact  unsent text\nfor the selected recipient"
        controller.selectModel("a")
        XCTAssertEqual(controller.selectedRecipient, "Third-party · Fixture A")
        controller.choosePrivacy(\.priorLocal, include: true)
        controller.selectModel("b")
        XCTAssertEqual(controller.privacyChoices, .init())
        controller.selectModel("a")
        XCTAssertEqual(controller.privacyChoices, .init())
        controller.choosePrivacy(\.syncedContext, include: true)
        await client.setPrivacyContext(enabled: false, revision: 2)
        try await wait("permission change arrives") { !controller.accountAllowsSyncedContext }
        XCTAssertEqual(controller.privacyChoices, .init())
        controller.choosePrivacy(\.syncedContext, include: true)
        XCTAssertFalse(controller.privacyChoices.syncedContext)

        await client.changeRoute("a", revision: "changed-same-label")
        try await wait("same name no longer authorizes the changed route") { controller.routeRequiresSelection }
        controller.sendDraft()
        XCTAssertEqual(controller.draft, "Exact  unsent text\nfor the selected recipient")
        controller.selectModel("a")
        controller.choosePrivacy(\.priorOtherProviders, include: true)
        controller.draft += "!"
        XCTAssertEqual(controller.privacyChoices, .init())
        controller.choosePrivacy(\.priorOtherProviders, include: true)
        controller.sendDraft()
        try await wait("reviewed private Start") { await client.starts.count == 1 }
        let firstStarts = await client.starts
        let first = try XCTUnwrap(firstStarts.first)
        XCTAssertEqual(first.privacyReview?.route.routeRevision, "changed-same-label")
        XCTAssertEqual(first.privacyReview?.choices, .init(priorOtherProviders: true))
        XCTAssertEqual(first.privacyReview?.review.context.revision, 2)
        await client.event(first.runID, 1, .started)
        await client.event(first.runID, 2, .finished(.complete))
        try await wait("first send settles") { controller.canSend }
        controller.draft = "A second message has independent choices."
        controller.sendDraft()
        try await wait("second Start") { await client.starts.count == 2 }
        let secondStarts = await client.starts
        XCTAssertEqual(secondStarts.last?.privacyReview?.choices, .init())
        XCTAssertNotEqual(first.runID, secondStarts.last?.runID)
    }

    func testSharedClearBeforeFirstEventNeverRestoresAnAttemptedSubmission() async throws {
        for newDraft in ["", "Fresh\nunsent  edit"] {
            let controller = makeController()
            let client = ControlledAccountRaven([agent])
            let chat = UUID()
            await client.setSharedPage(thread(chat, generation: "first", runID: nil))
            defer { controller.bind(scope: nil, grantID: nil, client: nil) }
            controller.bind(scope: try scope(), grantID: UUID(), client: client)
            let start = try await send("Already submitted before Clear.", through: controller, client: client)
            XCTAssertTrue(controller.messages.isEmpty)
            controller.draft = newDraft
            await client.setSharedPage(thread(chat, generation: "second", runID: nil))
            controller.refreshThread()
            try await wait("new generation has no in-flight run") {
                controller.transcriptGeneration == "second" && !controller.isRunActive
            }
            await client.event(start.runID, 1, .started)
            await client.event(start.runID, 2, .reply("Late old-generation reply."))
            XCTAssertEqual(controller.draft, newDraft)
            XCTAssertNil(controller.recoverableDraft)
            XCTAssertTrue(controller.messages.isEmpty)
        }
    }

    func testUnseenHeadBlocksPrivateStartUntilExactDraftAndHistoryAreReviewed() async throws {
        let client = ControlledAccountRaven([agent])
        let controller = makeController()
        let chat = UUID()
        await client.setSharedPage(thread(chat, generation: "reviewed", runID: nil))
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        try await wait("empty thread reviewed") { controller.canSend }
        controller.draft = "Exact unsent  text\nfor a reviewed head."

        await client.setSharedPage(.init(chatId: chat, generation: "reviewed", messages: [],
            headSequence: 1, hasOlder: false, hasMore: false, reset: false, activeRunId: nil))
        controller.refreshThread()
        try await wait("unseen head blocks sending") { !controller.canSend }
        controller.sendDraft()
        let blockedStarts = await client.starts
        XCTAssertTrue(blockedStarts.isEmpty)
        XCTAssertEqual(controller.draft, "Exact unsent  text\nfor a reviewed head.")

        let row = NativeAccountRavenThread.Message(sequence: 1, runId: UUID(), createdAt: 1,
                                                   role: .user, text: "New on the other device", model: nil)
        await client.setSharedPage(.init(chatId: chat, generation: "reviewed", messages: [row],
            headSequence: 1, hasOlder: false, hasMore: false, reset: false, activeRunId: nil))
        controller.refreshThread()
        try await wait("new head is visible and reviewed") { controller.canSend && controller.messages.first?.text == row.text }
        controller.sendDraft()
        try await wait("one reviewed request") { await client.starts.count == 1 }
        let starts = await client.starts
        XCTAssertEqual(starts.first?.privacyReview?.review.thread.headSequence, 1)
        XCTAssertEqual(starts.first?.text, "Exact unsent  text\nfor a reviewed head.")
    }

    func testStopAcknowledgedWithAnOpenStreamSettlesFromSharedHead() async throws {
        let client = ControlledAccountRaven([agent])
        let controller = makeController()
        let chat = UUID()
        await client.setSharedPage(thread(chat, generation: "shared", runID: nil))
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        let start = try await send("Hold this run open.", through: controller, client: client)
        await client.setSharedPage(thread(chat, generation: "shared", runID: start.runID))
        await client.event(start.runID, 1, .started)
        try await wait("run visible") { controller.messages.first?.text == start.text }
        controller.stop()
        try await wait("acknowledged Stop ends the run without its stream") { !controller.isRunActive }
        let stops = await client.stops
        XCTAssertEqual(stops, [start.runID])
        XCTAssertEqual(controller.draft, "")
    }

    /// The old conversation and the old review still match each other when a run ends.
    func testSendStaysOffAfterEveryKindOfRunEndUntilTheConversationIsCurrent() async throws {
        enum End: CaseIterable { case complete, stopped, failed, refused, streamClosed }
        for end in End.allCases {
            let client = ControlledAccountRaven([agent]), controller = makeController(), chat = UUID()
            defer { controller.bind(scope: nil, grantID: nil, client: nil) }
            await client.setSharedPage(thread(chat, generation: "g", runID: nil))
            controller.bind(scope: try scope(), grantID: UUID(), client: client)
            if end == .refused { await client.refuseNextStart(code: "run_busy") }
            if end == .streamClosed { await client.setReplayFailures([.server(status: 404, code: "run_not_found")]) }
            try await wait("ready") { controller.canSend }
            // A read that began before the run ended cannot show how it ended.
            await client.holdThreads()
            controller.refreshThread()
            try await wait("\(end): early read held") { await client.heldThreads == 1 }
            controller.draft = "First."
            controller.sendDraft()
            try await wait("\(end): started") { await client.starts.count == 1 }
            let run = await client.starts[0].runID
            // Cloud already has the finished conversation. This Mac has read neither it nor a new review.
            await client.holdPrivacy()
            await client.setSharedPage(finished(chat, run: run))
            switch end {
            case .complete, .stopped, .failed:
                await client.event(run, 1, .started)
                controller.draft = "Typed during the reply."
                await client.event(run, 2, .finished(end == .complete ? .complete : end == .stopped ? .stopped : .failed))
            case .refused: break
            case .streamClosed: await client.closeStream(run)
            }
            try await wait("\(end): run ended") { !controller.isRunActive }
            XCTAssertFalse(controller.canSend, "\(end)")
            controller.draft = "Next."
            controller.sendDraft()
            XCTAssertEqual(controller.draft, "Next.", "\(end): typing still works and nothing is sent.")
            await client.releaseThread()
            try await wait("\(end): second read held") { await client.heldThreads == 1 }
            XCTAssertFalse(controller.canSend, "\(end): the early read does not count.")
            await client.releasePrivacy()
            await client.releaseThreads()
            try await wait("\(end): current again") { controller.canSend }
            let before = await client.starts.count
            XCTAssertEqual(before, 1, "\(end): nothing was sent by itself.")
            controller.sendDraft()
            try await wait("\(end): next message") { await client.starts.count == 2 }
            let next = await client.starts[1]
            XCTAssertEqual(next.text, "Next.")
            XCTAssertEqual(next.privacyReview?.review.thread.headSequence, 2)
        }
    }

    /// No window is open here, so nothing but the controller itself can ask again.
    func testSendRecoversByItselfAfterAFailedOrCancelledRefresh() async throws {
        let failures: [any Error] = [URLError(.timedOut), CancellationError(),
                                     NativeAccountRavenError.temporary(status: 429, retryAfter: 1),
                                     NativeAccountRavenError.server(status: 409, code: "thread_changed")]
        for failure in failures {
            let client = ControlledAccountRaven([agent]), controller = makeController(), chat = UUID()
            defer { controller.bind(scope: nil, grantID: nil, client: nil) }
            await client.setSharedPage(thread(chat, generation: "g", runID: nil))
            controller.bind(scope: try scope(), grantID: UUID(), client: client)
            let run = try await send("First.", through: controller, client: client).runID
            await client.setSharedPage(finished(chat, run: run))
            await client.holdPrivacy()
            await client.failThreads([failure, failure])
            await client.event(run, 1, .started)
            await client.event(run, 2, .finished(.complete))
            try await wait("ended") { !controller.isRunActive }
            XCTAssertFalse(controller.canSend)
            await client.releasePrivacy()
            try await wait("recovered from \(failure)") { controller.canSend }
            let left = await client.threadFailures.count
            XCTAssertEqual(left, 0)
        }
    }

    func testARenewedSignInDuringTheRefreshStillWaitsForIt() async throws {
        let first = ControlledAccountRaven([agent]), controller = makeController(), chat = UUID(), scope = try scope()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        await first.setSharedPage(thread(chat, generation: "g", runID: nil))
        controller.bind(scope: scope, grantID: UUID(), client: first)
        let run = try await send("First.", through: controller, client: first).runID
        await first.holdThreads()
        await first.event(run, 1, .started)
        await first.event(run, 2, .finished(.complete))
        try await wait("held") { await first.heldThreads == 1 }
        let second = ControlledAccountRaven([agent])
        await second.setSharedPage(finished(chat, run: run))
        controller.bind(scope: scope, grantID: UUID(), client: second)
        await first.releaseThreads()
        try await wait("current on the new sign-in") { controller.canSend }
        XCTAssertEqual(controller.messages.count, 2)
    }

    func testAnotherDevicesRunEndingWaitsForItsReplyAndReview() async throws {
        let client = ControlledAccountRaven([agent]), controller = makeController(), chat = UUID(), run = UUID()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        await client.setSharedPage(thread(chat, generation: "g", runID: run))
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        try await wait("their run is shown") { controller.isRunActive && controller.isPeerOnline }
        await client.holdPrivacy()
        await client.setSharedPage(finished(chat, run: run))
        controller.refreshThread()
        try await wait("their reply is shown") { controller.messages.count == 2 && !controller.isRunActive }
        XCTAssertFalse(controller.canSend)
        await client.releasePrivacy()
        try await wait("reviewed") { controller.canSend }
    }

    private func finished(_ chat: UUID, run: UUID) -> NativeAccountRavenThread {
        .init(chatId: chat, generation: "g", messages: [
            .init(sequence: 1, runId: run, createdAt: 1, role: .user, text: "First.", model: nil),
            .init(sequence: 2, runId: run, createdAt: 2, role: .assistant, text: "Reply.", model: nil)
        ], headSequence: 2, hasOlder: false, hasMore: false, reset: false, activeRunId: nil)
    }

    private func thread(_ chat: UUID, generation: String, runID: UUID?) -> NativeAccountRavenThread {
        .init(chatId: chat, generation: generation, messages: [], headSequence: 0, hasOlder: false,
              hasMore: false, reset: false, activeRunId: runID)
    }

    func testExplicitStaleModelNeverFallsBackToDefault() async throws {
        let client = ControlledAccountRaven([agent])
        let controller = makeController()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        try await wait("models available") { controller.canSend }
        controller.selectModel("explicit")
        await client.setAgents([.init(id: agent.id, name: agent.name, status: .online,
            models: [try XCTUnwrap(agent.models.last)], defaultModelID: "default",
            localityByModelID: ["default": "local"])])
        try await wait("model disappearance") { controller.models.count == 1 }
        controller.draft = "Use the explicit selection."
        controller.sendDraft()
        XCTAssertEqual(controller.modelSelectionLabel, "Review model")
        XCTAssertFalse(controller.canSend)
        XCTAssertEqual(controller.draft, "Use the explicit selection.")
        let refusedStarts = await client.starts
        XCTAssertTrue(refusedStarts.isEmpty)
        controller.resetModelSelection()
        controller.sendDraft()
        try await wait("explicit reset admits a request") { await client.starts.count == 1 }
        let starts = await client.starts
        XCTAssertEqual(starts.first?.modelID, "default")
    }

    func testExpiredStartKeepsDraftAndOnlyManualRetryUsesFreshID() async throws {
        let client = ControlledAccountRaven([agent])
        let controller = makeController()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        let first = try await send("Keep this draft.", through: controller, client: client)
        await client.closeStream(first.runID, throwing: NativeAccountRavenError.server(status: 409, code: "start_expired"))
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

    func testCloudRunFailuresIdentifyTheProblemAndRestoreDraftAndModel() async throws {
        let cases: [(NativeAccountRavenEvent.Kind, String)] = [
            (.error("start_expired"), "That prompt took too long to reach Raven. Send it again."),
            (.error("model_unavailable"), "The selected model is unavailable. Choose a model to send again."),
            (.error("agent_unavailable"), "This Raven node is unavailable. Check that it's linked and online."),
            (.error("run_busy"), "Raven is busy with another message."),
            (.error("run_failed"), "Raven couldn't complete the model run. Try again, or pick another model."),
            (.error("run_expired"), "This Raven run expired. Send your message again."),
            (.error("reply_too_large"), "Raven's reply was too large for Cloud. Try asking for a shorter reply."),
            (.error("future_failure"), "Raven couldn't finish the reply (code: future_failure)"),
            (.finished(.failed), "Raven's model run failed on Studio Raven. Try again, or pick another model."),
        ]
        for (event, expected) in cases {
            let client = ControlledAccountRaven([agent])
            let controller = makeController()
            defer { controller.bind(scope: nil, grantID: nil, client: nil) }
            controller.bind(scope: try scope(), grantID: UUID(), client: client)
            try await wait("Raven catalog is ready") { controller.canSend }
            controller.selectModel("explicit")
            let start = try await send("Keep this synthetic draft.", through: controller, client: client)
            await client.event(start.runID, 1, .started)
            await client.event(start.runID, 2, event)
            try await wait("failed run has ended") { !controller.isRunActive }
            XCTAssertEqual(controller.chatError, expected)
            XCTAssertEqual(controller.draft, "", expected)
            XCTAssertEqual(controller.selectedModel?.id, "explicit", expected)
            let record = try XCTUnwrap(controller.lastFailedRun)
            XCTAssertEqual(record.runSuffix, String(start.runID.uuidString.suffix(4)))
            XCTAssertEqual(record.modelID, "explicit")
            XCTAssertEqual(record.lastFrameType, event.frameType)
            XCTAssertEqual(record.lastSequence, 2)
            XCTAssertNil(record.httpStatus)
            if case .error(let code) = event { XCTAssertEqual(record.code, code) }
            if case .finished = event { XCTAssertEqual(record.code, "run_failed") }
        }
    }

    func testFailureRecordCopiesOnlyMetadataAndFollowsAccountScope() async throws {
        let time = Date(timeIntervalSince1970: 1_800_000_000)
        let controller = NativeAccountRavenController(ravenVisibilityEnabled: true, now: { time })
        let client = ControlledAccountRaven([agent])
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        let identity = try scope()
        controller.bind(scope: identity, grantID: UUID(), client: client)
        XCTAssertNil(controller.lastFailedRun)
        let start = try await send("Synthetic private prompt", through: controller, client: client)
        XCTAssertEqual(start.modelID, "default")
        controller.draft = "Newer synthetic private draft"
        await client.event(start.runID, 1, .started)
        await client.event(start.runID, 2, .reply("Synthetic private reply"))
        await client.closeStream(start.runID, throwing: NativeAccountRavenError.server(status: 409, code: "run_conflict"))
        try await wait("HTTP failure finishes the run") { !controller.isRunActive }
        let record = try XCTUnwrap(controller.lastFailedRun)
        XCTAssertEqual(record.time, time)
        XCTAssertEqual(record.runSuffix, String(start.runID.uuidString.suffix(4)))
        XCTAssertEqual(record.modelID, "default")
        XCTAssertEqual(record.lastFrameType, "reply")
        XCTAssertEqual(record.lastSequence, 2)
        XCTAssertEqual(record.httpStatus, 409)
        XCTAssertEqual(record.code, "run_conflict")
        XCTAssertEqual(controller.draft, "Newer synthetic private draft")
        XCTAssertEqual(controller.selectedModel?.id, "default")

        let pasteboard = NSPasteboard.forOneTest()
        defer { pasteboard.releaseGlobally() }
        NativeLinkedAgentsSettingsView.copyRavenError(record.details, to: pasteboard)
        let copied = try XCTUnwrap(pasteboard.string(forType: .string))
        XCTAssertEqual(copied, record.details)
        for expected in [record.runSuffix, "Model ID default", "Last frame reply (seq 2)", "HTTP 409, run_conflict"] {
            XCTAssertTrue(copied.contains(expected))
        }
        for privateValue in [start.runID.uuidString, start.text, controller.draft, "Synthetic private reply"] {
            XCTAssertFalse(copied.contains(privateValue))
        }

        let rotated = ControlledAccountRaven([agent])
        controller.bind(scope: identity, grantID: UUID(), client: rotated)
        try await wait("rotated grant ready") { controller.canSend }
        XCTAssertEqual(controller.lastFailedRun, record)
        let second = try await send("Synthetic success", through: controller, client: rotated)
        await rotated.event(second.runID, 1, .started)
        await rotated.event(second.runID, 2, .finished(.complete))
        try await wait("successful run finishes") { !controller.isRunActive }
        XCTAssertEqual(controller.lastFailedRun, record)

        controller.bind(scope: try scope(owner: "different-fixture-owner"), grantID: UUID(), client: client)
        XCTAssertNil(controller.lastFailedRun)
        XCTAssertEqual(controller.draft, "")
    }

    func testFailedRunOmittedUntrustedCodeAndModelText() async throws {
        let modelID = "bad model with private text"
        let client = ControlledAccountRaven([.init(id: agent.id, name: agent.name, status: .online,
            models: [.init(id: modelID, name: "Synthetic fixture model", provider: "fixture")], defaultModelID: modelID,
            localityByModelID: [modelID: "local"])])
        let controller = makeController()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        let start = try await send("Synthetic private prompt", through: controller, client: client)
        await client.event(start.runID, 1, .error("bad code with private text"))
        try await wait("invalid diagnostic inputs failed safely") { !controller.isRunActive }
        let record = try XCTUnwrap(controller.lastFailedRun)
        XCTAssertEqual(record.code, "request_failed")
        XCTAssertNil(record.modelID)
        XCTAssertFalse(record.details.contains("private text"))
        XCTAssertEqual(controller.chatError, "Raven couldn't finish the reply (code: request_failed)")
        XCTAssertEqual(controller.draft, "")
    }

    func testCodedHTTPFailureStopsImmediatelyAndRetainsDiagnostics() async throws {
        let failure = NativeAccountRavenError.server(status: 503, code: "fixture_node_fault")
        let client = ControlledAccountRaven([agent], resumeFailure: failure)
        let controller = makeController()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.bind(scope: try scope(), grantID: UUID(), client: client)
        let start = try await send("Synthetic prompt", through: controller, client: client)
        await client.closeStream(start.runID, throwing: failure)
        try await wait("coded refusal ends the run") { !controller.isRunActive }
        XCTAssertEqual(controller.chatError, "Raven couldn't finish the reply (code: fixture_node_fault)")
        XCTAssertEqual(controller.lastFailedRun?.httpStatus, 503)
        XCTAssertNil(controller.lastFailedRun?.lastFrameType)
        XCTAssertEqual(controller.lastFailedRun?.lastSequence, 0)
        XCTAssertEqual(controller.draft, "")
        XCTAssertEqual(controller.recoverableDraft, start.text)
        let starts = await client.starts
        XCTAssertEqual(starts.count, 1)
        let resumes = await client.resumes
        XCTAssertTrue(resumes.isEmpty)
    }

    func testFailureCodesOmitCredentialShapedValues() {
        for prefix in ["sk_", "org_", "acct_", "proj_", "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_",
                       "xoxa_", "xoxb_", "xoxp_", "xoxr_", "xoxs_"] {
            XCTAssertEqual(NativeAccountRavenError.safeCode(prefix + "synthetic"), "request_failed")
        }
        XCTAssertEqual(NativeAccountRavenError.safeCode("future_failure"), "future_failure")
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
        let replacement = ControlledAccountRaven([agent], holdStop: true)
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
        XCTAssertEqual(controller.messages.last?.text, start.text)
    }

    func testDifferentReviewSessionCannotInheritAnExistingApproval() async throws {
        let original = ControlledAccountRaven([agent], privacyScope: "originating-session")
        let replacement = ControlledAccountRaven([agent], privacyScope: "different-session")
        let controller = makeController()
        let identity = try scope()
        defer { controller.bind(scope: nil, grantID: nil, client: nil) }
        controller.bind(scope: identity, grantID: UUID(), client: original)
        let start = try await send("Start under the original review.", through: controller, client: original)
        await original.event(start.runID, 1, .started)
        await original.event(start.runID, 2, .approval(id: "original-approval", summary: "Synthetic review",
                                                      deadline: Date().addingTimeInterval(60)))
        try await wait("originating session sees its approval") { controller.hasPendingApproval }
        controller.decide(approvalID: "original-approval", allow: true)
        controller.bind(scope: identity, grantID: UUID(), client: replacement)
        try await wait("same run resumes without approval") {
            await replacement.resumes == [.init(runID: start.runID, after: 2)]
        }
        XCTAssertFalse(controller.hasPendingApproval)
        XCTAssertEqual(controller.messages.map(\.text), [start.text])
        controller.decide(approvalID: "original-approval", allow: true)
        let decisions = await replacement.decisions
        XCTAssertTrue(decisions.isEmpty)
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
        XCTAssertEqual(controller.lastFailedRun?.code, "agent_unavailable")
        await client.revokeDirectory()
        try await wait("Cloud revoked the session") { controller.availability == .revoked }
        XCTAssertFalse(controller.canSend)
        XCTAssertTrue(controller.messages.isEmpty)
        XCTAssertNil(controller.lastFailedRun)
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

    private func makeController(defaults: UserDefaults = .standard) -> NativeAccountRavenController {
        NativeAccountRavenController(ravenVisibilityEnabled: true, noticeDefaults: defaults, sleep: { duration in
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
    private(set) var directoryReads = 0
    private(set) var threadReads = 0
    private(set) var starts: [NativeAccountRavenStart] = []
    private(set) var resumes: [Resume] = []
    private(set) var decisions: [Decision] = []
    private(set) var stops: [UUID] = []
    private let decisionResult: Bool
    private let holdStop: Bool
    private let failFirstStart: Bool
    private let resumeFailure: NativeAccountRavenError?
    private var sharedPage: NativeAccountRavenThread?
    private var stopFailures: [NativeAccountRavenError]
    private var context = NativeAccountRavenPrivacyReview.Context(enabled: true, revision: 1)
    private var revisionByModel: [String: String] = [:]
    private var replayFailures: [NativeAccountRavenError] = []
    private var holdsThreads = false
    private var threadsToRelease = 0
    private(set) var heldThreads = 0
    private(set) var threadFailures: [any Error] = []
    private var holdsPrivacy = false
    private var startRefusal: String?
    private let privacyScope: String
    nonisolated let supportsPrivacy: Bool
    private static let sharedID = UUID()

    init(_ directory: [NativeAccountRavenAgent], decisionResult: Bool = true,
         holdStop: Bool = false, failFirstStart: Bool = false, resumeFailure: NativeAccountRavenError? = nil,
         stopFailures: [NativeAccountRavenError] = [], supportsPrivacy: Bool = true, privacyScope: String = "owner-session") {
        self.directory = directory
        self.decisionResult = decisionResult
        self.holdStop = holdStop
        self.failFirstStart = failFirstStart
        self.resumeFailure = resumeFailure
        self.stopFailures = stopFailures
        self.supportsPrivacy = supportsPrivacy
        self.privacyScope = privacyScope
    }

    func agents() async throws -> [NativeAccountRavenAgent] {
        directoryReads += 1
        if directoryRevoked { throw NativeAccountRavenError.server(status: 401, code: "session_revoked") }
        return directory
    }
    func setAgents(_ agents: [NativeAccountRavenAgent]) { directory = agents }
    func revokeDirectory() { directoryRevoked = true }
    func setSharedPage(_ value: NativeAccountRavenThread) { sharedPage = value }
    func setPrivacyContext(enabled: Bool, revision: Int) { context = .init(enabled: enabled, revision: revision) }
    func changeRoute(_ model: String, revision: String) { revisionByModel[model] = revision }
    func setReplayFailures(_ failures: [NativeAccountRavenError]) { replayFailures = failures }

    func holdThreads() { holdsThreads = true }
    /// Lets the reads held now go, and still holds later ones.
    func releaseThread() { threadsToRelease = heldThreads }
    func releaseThreads() { holdsThreads = false }
    func failThreads(_ failures: [any Error]) { threadFailures = failures }
    func holdPrivacy() { holdsPrivacy = true }
    func releasePrivacy() { holdsPrivacy = false }
    func refuseNextStart(code: String) { startRefusal = code }

    func privacy() async throws -> NativeAccountRavenPrivacyReview {
        while holdsPrivacy { try await Task.sleep(for: .milliseconds(5)) }
        let catalog = try await agents()
        let rows = catalog.map { agent in
            let routes = agent.models.compactMap { model -> NativeAccountRavenPrivacyRoute? in
                guard let token = agent.localityByModelID[model.id],
                      let locality = NativeAccountRavenPrivacyLocality(rawValue: token) else { return nil }
                return .init(agentID: agent.id, id: model.id, label: model.name, provider: model.provider,
                             locality: locality, destinationId: "destination-" + model.id,
                             routeRevision: revisionByModel[model.id] ?? "route-" + model.id)
            }
            return NativeAccountRavenPrivacyAgent(id: agent.id, name: agent.name, status: agent.status,
                                                  models: routes, defaultModelId: agent.defaultModelID)
        }
        let page = currentPage
        return .init(sessionScope: privacyScope, thread: .init(chatId: page.chatId, generation: page.generation,
                                                              headSequence: page.headSequence),
                     context: context, agents: rows)
    }

    func thread(generation: String?, after: Int?, before: Int?) async throws -> NativeAccountRavenThread {
        threadReads += 1
        if !threadFailures.isEmpty { throw threadFailures.removeFirst() }
        let page = currentPage
        if holdsThreads {
            heldThreads += 1
            defer { heldThreads -= 1 }
            while holdsThreads {
                if threadsToRelease > 0 { threadsToRelease -= 1; break }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        return page
    }

    private var currentPage: NativeAccountRavenThread {
        sharedPage ?? .init(chatId: Self.sharedID, generation: "original",
                            messages: [], headSequence: 0, hasOlder: false, hasMore: false,
                            reset: false, activeRunId: nil)
    }

    func start(_ request: NativeAccountRavenStart) async throws -> AsyncThrowingStream<NativeAccountRavenEvent, Error> {
        starts.append(request)
        if let code = startRefusal { startRefusal = nil; throw NativeAccountRavenError.server(status: 409, code: code) }
        if failFirstStart && starts.count == 1 { throw URLError(.networkConnectionLost) }
        return stream(request.runID)
    }

    func resume(runID: UUID, after: Int, wireID: String?) async throws -> AsyncThrowingStream<NativeAccountRavenEvent, Error> {
        resumes.append(.init(runID: runID, after: after))
        if !replayFailures.isEmpty { throw replayFailures.removeFirst() }
        if let resumeFailure { throw resumeFailure }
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

    func closeStream(_ runID: UUID, throwing error: (any Error)? = nil) {
        streams.removeValue(forKey: runID)?.finish(throwing: error)
    }

    func decide(runID: UUID, approvalID: String, allow: Bool, wireID: String?) async throws -> Bool {
        decisions.append(.init(runID: runID, id: approvalID, allow: allow))
        return decisionResult
    }

    func stop(runID: UUID, wireID: String?) async throws {
        stops.append(runID)
        if !stopFailures.isEmpty { throw stopFailures.removeFirst() }
        if holdStop { try await Task.sleep(for: .seconds(30)) }
        if let page = sharedPage, page.activeRunId == runID {
            sharedPage = .init(chatId: page.chatId, generation: page.generation, messages: page.messages,
                               headSequence: page.headSequence, hasOlder: page.hasOlder, hasMore: page.hasMore,
                               reset: page.reset, activeRunId: nil)
        }
    }
}

extension NSPasteboard {
    /// `withUniqueName` builds its name from the clock, so test processes side by side can share one.
    static func forOneTest() -> NSPasteboard { .init(name: .init("fusion-test-" + UUID().uuidString)) }
}
