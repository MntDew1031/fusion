#if DEBUG && !FUSION_RELEASE_BUILD
import Foundation
import XCTest
@testable import FusionMac

@MainActor final class NativeMacLinkedChatClientTests: XCTestCase {
    func testReconnectDoesNotIssueASecondStartWhenTheFirstReceiptIsLost() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        fixture.loseNextStartReceipt = true

        do {
            try await fixture.client.send("One question")
            XCTFail("The test transport loses the receipt")
        } catch Fixture.Failure.receiptLost {}
        let start = try XCTUnwrap(fixture.starts.first)
        let runID = try XCTUnwrap(fixture.client.activeRun?.id)

        fixture.client.disconnected()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        do {
            try await fixture.client.send("One question")
            XCTFail("Send must remain pending for the same run")
        } catch NativeMacLinkedChatClient.Failure.runInProgress {}
        XCTAssertEqual(fixture.starts, [start])

        try await fixture.client.receive(.started(runId: runID))
        try await fixture.client.receive(.reply(runId: runID, text: "One reply"))
        XCTAssertEqual(fixture.client.activeRun?.reply, "One reply")
        try await fixture.client.receive(.finished(runId: runID, reason: .complete))
        XCTAssertEqual(fixture.client.activeRun?.finish, .complete)
        XCTAssertEqual(fixture.starts, [start])
    }

    func testInterruptedHistoryDiscoveryReturnsOfflineAndReconnectsWithoutRepeatingSend() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        try await fixture.client.send("Keep this one request")
        let runID = try XCTUnwrap(fixture.client.activeRun?.id)
        let firstStart = try XCTUnwrap(fixture.starts.first)
        fixture.afterSend = { body in
            if case .listProjects(let request) = body, NativeDeviceLinkWire.isHistoryOriginRequest(request) {
                throw NativeMacPeerRecoveryFailure.interruptedSend
            }
        }

        try await fixture.connect()
        XCTAssertEqual(fixture.client.connection, .offline)
        XCTAssertTrue(fixture.client.chats.contains(Self.chat))
        XCTAssertEqual(fixture.client.activeRun?.id, runID)

        fixture.afterSend = nil
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        XCTAssertEqual(fixture.client.connection, .online)
        XCTAssertNotNil(fixture.historyQuery)
        XCTAssertEqual(fixture.starts, [firstStart])
    }

    func testRevokedMacClearsItsRowsAndRefusesAllFurtherActions() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        try await fixture.client.send("An allowed question")
        let runID = try XCTUnwrap(fixture.client.activeRun?.id)
        try await fixture.client.receive(.started(runId: runID))
        try await fixture.client.receive(Self.approval(runID, deadline: 2_000))

        fixture.client.revoked()
        let previous = fixture.sent
        try await fixture.client.receive(.reply(runId: runID, text: "Late text"))
        try await fixture.client.receive(.catalog(.changed(.init(epoch: Self.version.epoch, from: 1, revision: 2,
                                                                  projects: [Self.project], chats: [Self.chat]))))
        for action in [
            { try await fixture.client.open(Self.thread) },
            { try await fixture.client.send("Must not go out") },
            { try await fixture.client.stop() },
            { try await fixture.client.decide(allow: true) },
            { try await fixture.client.reconnected() },
        ] {
            do {
                try await action()
                XCTFail("The revoked link must refuse this action")
            } catch NativeMacLinkedChatClient.Failure.unavailable {}
        }
        XCTAssertEqual(fixture.sent, previous)
        XCTAssertEqual(fixture.client.connection, .revoked)
        XCTAssertTrue(fixture.client.chats.isEmpty)
        XCTAssertTrue(fixture.client.history.isEmpty)
        XCTAssertNil(fixture.client.activeRun)
    }

    func testExpiredAndSecondApprovalAnswersDoNotSend() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        try await fixture.client.send("Ask for approval")
        let runID = try XCTUnwrap(fixture.client.activeRun?.id)
        try await fixture.client.receive(.started(runId: runID))
        try await fixture.client.receive(Self.approval(runID, deadline: 2_000))
        let expiring = try XCTUnwrap(fixture.client.activeRun?.approval)
        XCTAssertTrue(fixture.client.canDecide(approvalID: expiring.id))
        fixture.time = 2_000
        XCTAssertTrue(fixture.client.approvalHasExpired(expiring))
        XCTAssertFalse(fixture.client.canDecide(approvalID: expiring.id))
        do {
            try await fixture.client.decide(allow: true)
            XCTFail("A decision at its deadline is stale")
        } catch NativeMacLinkedChatClient.Failure.approvalUnavailable {}
        XCTAssertTrue(fixture.decisions.isEmpty)

        try await fixture.client.receive(.approval(runId: runID, approvalId: Self.secondApprovalID,
                                                    summary: "Another request", deadline: 4_000))
        try await fixture.client.decide(allow: false)
        try await fixture.client.receive(.approvalResult(runId: runID, approvalId: Self.secondApprovalID, allow: true))
        try await fixture.client.receive(.approvalResult(runId: runID, approvalId: Self.secondApprovalID, allow: false))
        do {
            try await fixture.client.decide(allow: false)
            XCTFail("Only the host's first answer wins")
        } catch NativeMacLinkedChatClient.Failure.approvalUnavailable {}
        XCTAssertEqual(fixture.decisions, [.decision(runId: runID, approvalId: Self.secondApprovalID, allow: false)])
        XCTAssertEqual(fixture.client.activeRun?.approval?.result, true)
    }

    func testAdmissionWithdrawalClearsItsContentBeforeACatalogChange() async throws {
        for refusal: NativeDeviceLinkBody.ErrorCode in [.chatUnavailable, .projectUnavailable] {
            let fixture = Fixture()
            try await fixture.connect()
            try await fixture.client.open(Self.thread)
            let query = try XCTUnwrap(fixture.historyQuery)
            let cursor = Self.entry.id.uuidString.lowercased()
            try await fixture.client.receive(.history(.page(query, entries: [Self.entry], next: cursor)))
            try await fixture.client.readOlder()
            let late = try XCTUnwrap(fixture.historyQuery)
            try await fixture.client.send("Keep my unsent question")
            let runID = try XCTUnwrap(fixture.client.activeRun?.id)

            try await fixture.client.receive(.error(runId: runID, code: refusal))
            XCTAssertNil(fixture.client.selectedThread)
            XCTAssertEqual(fixture.client.chats, [Self.projectless])
            XCTAssertEqual(fixture.client.projects.isEmpty, refusal == .projectUnavailable)
            XCTAssertTrue(fixture.client.history.isEmpty)
            XCTAssertEqual(fixture.client.withdrawnDraft?.text, "Keep my unsent question")
            XCTAssertEqual(fixture.client.withdrawnDraft?.threadID, Self.thread)
            let old = NativeLinkedHistoryMessage.Entry(id: UUID(), role: .user, time: 0,
                                                       text: "Earlier message", moreBefore: false, hasAttachment: false)
            try await fixture.client.receive(.history(.page(late, entries: [old], next: nil)))
            XCTAssertTrue(fixture.client.history.isEmpty)
            do {
                try await fixture.client.send("Must not send to the withdrawn chat")
                XCTFail("The withdrawn chat remained a Send target")
            } catch NativeMacLinkedChatClient.Failure.chatUnavailable { }
            XCTAssertEqual(fixture.starts.count, 1)
        }
    }

    func testComposerDraftsBelongToOneDestinationAndAreClearedOnUnlink() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        let probe = try XCTUnwrap(fixture.sent.compactMap { body -> String? in
            guard case .listProjects(let request) = body,
                  NativeDeviceLinkWire.isRequest(request, prefix: NativeDeviceLinkWire.projectlessProbe) else { return nil }
            return request
        }.last)
        try await fixture.client.receive(.catalogOffer(requestId: probe, projects: [],
            features: [NativeDeviceLinkWire.projectlessFeature]))
        let first = NativeMacLinkedChatClient.DraftDestination.thread(Self.thread)
        let second = NativeMacLinkedChatClient.DraftDestination.thread(Self.projectless.threadID)
        let newChat = NativeMacLinkedChatClient.DraftDestination.newChat(Self.project.projectID)
        fixture.client.setDraft("First draft", for: first)
        fixture.client.setDraft("Second draft", for: second)
        fixture.client.setDraft("New chat draft", for: newChat)

        for _ in 0..<2 {
            try await fixture.client.open(Self.thread)
            XCTAssertEqual(fixture.client.draft(for: first), "First draft")
            try await fixture.client.open(Self.projectless.threadID)
            XCTAssertEqual(fixture.client.draft(for: second), "Second draft")
        }
        do {
            try await fixture.client.send(fixture.client.draft(for: first), to: Self.thread)
            XCTFail("A queued click must not send into the newly selected thread")
        } catch NativeMacLinkedChatClient.Failure.chatUnavailable {}
        try await fixture.client.send(fixture.client.draft(for: second), to: Self.projectless.threadID)
        XCTAssertEqual(fixture.starts.count, 1)
        guard case .startProjectless(_, _, let target, _, let prompt, _) = try XCTUnwrap(fixture.starts.last) else {
            return XCTFail("Expected a send to the second chat")
        }
        XCTAssertEqual(target, Self.projectless.threadID)
        XCTAssertEqual(prompt, "Second draft")
        XCTAssertEqual(fixture.client.draft(for: first), "First draft")

        fixture.client.revoked()
        for destination in [first, second, newChat] {
            XCTAssertEqual(fixture.client.draft(for: destination), "")
        }
    }

    func testCatalogWithdrawalBeforeStartRefusalKeepsTheExactUnsentDraft() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        let destination = NativeMacLinkedChatClient.DraftDestination.thread(Self.thread)
        let original = "  Keep this draft exactly 👩‍💻\n"
        fixture.client.setDraft(original, for: destination)
        try await fixture.client.sendDraft(to: destination) // The transport returned its receipt.
        let runID = try XCTUnwrap(fixture.client.activeRun?.id)
        XCTAssertFalse(try XCTUnwrap(fixture.client.activeRun).started)
        XCTAssertEqual(fixture.starts.count, 1)

        try await fixture.client.receive(.catalog(.changed(.init(epoch: Self.version.epoch, from: 1, revision: 2,
            removedProjects: [Self.project.projectID]))))
        XCTAssertEqual(fixture.client.withdrawnDraft?.text, original)
        XCTAssertEqual(fixture.client.withdrawnDraft?.threadID, Self.thread)
        try await fixture.client.receive(.error(runId: runID, code: .projectUnavailable))
        XCTAssertEqual(fixture.client.withdrawnDraft?.text, original)
        XCTAssertEqual(fixture.client.chats, [Self.projectless])
        XCTAssertTrue(fixture.client.history.isEmpty)
        do {
            try await fixture.client.sendDraft(to: destination)
            XCTFail("A withdrawn thread cannot send again")
        } catch NativeMacLinkedChatClient.Failure.chatUnavailable {}
        XCTAssertEqual(fixture.starts.count, 1, "The original Start is the only Start")
    }

    func testReopeningAfterCatalogWithdrawalKeepsTheDraftWithoutANewStart() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        let destination = NativeMacLinkedChatClient.DraftDestination.thread(Self.thread)
        let original = "  Keep this question for later\n"
        fixture.client.setDraft(original, for: destination)
        try await fixture.client.sendDraft(to: destination)
        XCTAssertEqual(fixture.starts.count, 1)
        let runID = try XCTUnwrap(fixture.client.activeRun?.id)

        // Reopen after the catalog arrives, before the host can send its refusal.
        try await fixture.client.receive(.catalog(.changed(.init(epoch: Self.version.epoch, from: 1, revision: 2,
            removedProjects: [Self.project.projectID]))))
        let bytes = try JSONEncoder().encode(fixture.savedCheckpoint)
        let checkpoint = try JSONDecoder().decode(NativeMacLinkedChatClient.Checkpoint.self, from: bytes)
        let reopened = Fixture(checkpoint: checkpoint)
        XCTAssertEqual(reopened.client.withdrawnDraft?.text, original)
        XCTAssertEqual(reopened.client.withdrawnDraft?.threadID, Self.thread)
        XCTAssertNil(reopened.client.activeRun)

        // Even if the project has been shared again, the old Start cannot be retried.
        try await reopened.connect()
        try await reopened.client.receive(.error(runId: runID, code: .projectUnavailable))
        XCTAssertEqual(reopened.client.withdrawnDraft?.text, original)
        XCTAssertFalse(reopened.client.canRetryStart)
        XCTAssertTrue(reopened.starts.isEmpty)
    }

    func testTransportReceiptLeavesTheExactDraftEditableIfTheHostRefusesTheStart() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        let destination = NativeMacLinkedChatClient.DraftDestination.thread(Self.thread)
        let original = "  Keep my exact draft 👩‍💻\n"
        fixture.client.setDraft(original, for: destination)
        try await fixture.client.sendDraft(to: destination)
        let run = try XCTUnwrap(fixture.client.activeRun)
        XCTAssertFalse(run.started)
        XCTAssertEqual(fixture.client.draft(for: destination), original)
        try await fixture.client.receive(.error(runId: run.id, code: .modelUnavailable))
        XCTAssertEqual(fixture.client.draft(for: destination), original)
        XCTAssertTrue(fixture.client.localTurns(for: Self.thread).isEmpty)
        XCTAssertEqual(fixture.starts.count, 1)
    }

    func testOnlyMatchingStartedConsumesTheDraft() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        let destination = NativeMacLinkedChatClient.DraftDestination.thread(Self.thread)
        fixture.client.setDraft("Original turn", for: destination)
        try await fixture.client.sendDraft(to: destination)
        let run = try XCTUnwrap(fixture.client.activeRun)
        try await fixture.client.receive(.started(runId: UUID().uuidString.lowercased()))
        XCTAssertEqual(fixture.client.draft(for: destination), "Original turn")
        try await fixture.client.receive(.started(runId: run.id))
        XCTAssertEqual(fixture.client.draft(for: destination), "")
        XCTAssertEqual(fixture.client.localTurns(for: Self.thread).first?.prompt, "Original turn")
    }

    func testUnsharingImmediatelyPurgesTheOpenChatAndIgnoresOldPages() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        let query = try XCTUnwrap(fixture.historyQuery)
        try await fixture.client.receive(.history(.page(query, entries: [Self.entry], next: nil)))
        XCTAssertEqual(fixture.client.history, [Self.entry])

        try await fixture.client.receive(.catalog(.changed(.init(epoch: Self.version.epoch, from: 1, revision: 2,
                                                                  removedProjects: [Self.project.projectID]))))
        XCTAssertTrue(fixture.client.projects.isEmpty)
        XCTAssertEqual(fixture.client.chats, [Self.projectless])
        XCTAssertNil(fixture.client.selectedThread)
        XCTAssertTrue(fixture.client.history.isEmpty)

        try await fixture.client.receive(.history(.page(query, entries: [Self.entry], next: nil)))
        try await fixture.sendOldCatalog()
        XCTAssertEqual(fixture.client.chats, [Self.projectless])
        XCTAssertTrue(fixture.client.history.isEmpty)
        do {
            try await fixture.client.send("Must not leave this Mac")
            XCTFail("The chat is no longer shared")
        } catch NativeMacLinkedChatClient.Failure.chatUnavailable {}
        XCTAssertTrue(fixture.starts.isEmpty)
    }

    func testReopeningTheSameChatKeepsThePendingHistoryRequest() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        let query = try XCTUnwrap(fixture.historyQuery)
        let sent = fixture.sent
        try await fixture.client.open(Self.thread)
        XCTAssertEqual(fixture.sent, sent)
        try await fixture.client.receive(.history(.page(query, entries: [Self.entry], next: nil)))
        XCTAssertEqual(fixture.client.history, [Self.entry])
        XCTAssertFalse(fixture.client.isLoadingHistory)
    }

    func testContinuesTheOriginalChatAndStopsThatExactRunOnlyOnce() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        try await fixture.client.send("Continue here")
        let runID = try XCTUnwrap(fixture.client.activeRun?.id)
        XCTAssertEqual(fixture.starts, [
            .startInChat(runId: runID, chatId: Self.thread, projectId: Self.project.legacyProjectID,
                         threadId: Self.thread, mode: .askForApproval, prompt: "Continue here"),
        ])
        try await fixture.client.receive(.started(runId: runID))
        try await fixture.client.stop()
        try await fixture.client.stop()
        XCTAssertEqual(fixture.sent.filter { $0 == .stop(runId: runID) }.count, 1)
        try await fixture.client.receive(.finished(runId: runID, reason: .stopped))
        XCTAssertEqual(fixture.client.activeRun?.finish, .stopped)
    }

    func testHistoryJoinsAnOlderFragmentByItsStableMessageID() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        let latestQuery = try XCTUnwrap(fixture.historyQuery)
        let cursor = Self.entry.id.uuidString.lowercased()
        let suffix = NativeLinkedHistoryMessage.Entry(id: Self.entry.id, role: .assistant, time: 1,
                                                       text: "answer", moreBefore: true)
        try await fixture.client.receive(.history(.page(latestQuery, entries: [suffix], next: cursor)))
        try await fixture.client.readOlder()
        let olderQuery = try XCTUnwrap(fixture.historyQuery)
        XCTAssertNotEqual(olderQuery.requestID, latestQuery.requestID)
        XCTAssertEqual(fixture.sent.last, .history(.read(olderQuery, before: cursor)))

        let prefix = NativeLinkedHistoryMessage.Entry(id: Self.entry.id, role: .assistant, time: 1,
                                                       text: "Saved ", moreBefore: false)
        try await fixture.client.receive(.history(.page(olderQuery, entries: [prefix], next: nil)))
        XCTAssertEqual(fixture.client.history, [Self.entry])
        XCTAssertNil(fixture.client.olderHistory)
    }

    func testNewChatUsesSelectedModelAndRebindsOnlyToTheHostThread() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.offerModels([Self.model], defaultID: Self.model.id)
        try fixture.client.selectModel(Self.model.id)
        try await fixture.client.startNewChat(projectID: Self.project.projectID, prompt: "First question")
        let run = try XCTUnwrap(fixture.client.activeRun)
        XCTAssertNil(run.threadID)
        XCTAssertNil(fixture.client.selectedThread)
        XCTAssertEqual(fixture.starts, [.start(runId: run.id, chatId: run.linkedChatID,
            projectId: Self.project.legacyProjectID, mode: .askForApproval, prompt: "First question", modelId: Self.model.id)])
        try await fixture.client.receive(.started(runId: run.id))
        try await fixture.client.receive(.reply(runId: run.id, text: "Live "))
        try await fixture.client.receive(.reply(runId: run.id, text: "answer"))

        // An unrelated catalog update must not discard the run before its mapping arrives.
        let unrelated = NativeLinkedCatalogMessage.Chat(threadID: Self.createdThread, projectID: nil,
            title: "Other chat", updatedAt: 2, activity: .idle, linkedChatID: run.linkedChatID)
        try await fixture.client.receive(.catalog(.changed(.init(epoch: Self.version.epoch, from: 1, revision: 2,
                                                                  chats: [unrelated]))))
        XCTAssertNil(fixture.client.activeRun?.threadID)
        XCTAssertEqual(fixture.client.activeRun?.reply, "Live answer")
        let mapped = NativeLinkedCatalogMessage.Chat(threadID: Self.createdThread, projectID: Self.project.projectID,
            title: "First question", updatedAt: 3, activity: .running, linkedChatID: run.linkedChatID)
        try await fixture.client.receive(.catalog(.changed(.init(epoch: Self.version.epoch, from: 2, revision: 3,
                                                                  chats: [mapped]))))
        XCTAssertEqual(fixture.client.selectedThread, Self.createdThread)
        XCTAssertEqual(fixture.client.activeRun?.threadID, Self.createdThread)
        XCTAssertEqual(fixture.client.activeRun?.reply, "Live answer")
        try await fixture.client.receive(.finished(runId: run.id, reason: .complete))
        try fixture.client.selectModel(nil)
        try await fixture.client.send("Continue")
        let next = try XCTUnwrap(fixture.client.activeRun)
        XCTAssertEqual(fixture.starts.last, .startInChat(runId: next.id, chatId: run.linkedChatID,
            projectId: Self.project.legacyProjectID, threadId: Self.createdThread, mode: .askForApproval, prompt: "Continue"))
    }

    func testNewChatReadsItsMappingAfterFinishBeforeTheNextBroadcast() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.startNewChat(projectID: Self.project.projectID, prompt: "First question")
        let run = try XCTUnwrap(fixture.client.activeRun)
        try await fixture.client.receive(.started(runId: run.id))
        try await fixture.client.receive(.finished(runId: run.id, reason: .complete))
        guard case .catalog(.list(let request, nil, 0)) = try XCTUnwrap(fixture.sent.last) else {
            return XCTFail("Expected a fresh read for the new chat mapping")
        }
        XCTAssertNotEqual(request, fixture.catalogRequest)
        let mapped = NativeLinkedCatalogMessage.Chat(threadID: Self.createdThread, projectID: Self.project.projectID,
            title: "First question", updatedAt: 2, activity: .idle, linkedChatID: run.linkedChatID)
        try await fixture.client.receive(.catalog(.page(.init(requestID: request, hostID: String(repeating: "m", count: 43),
            version: .init(epoch: Self.version.epoch, revision: 2), page: 0, last: true,
            projects: [Self.project], chats: [Self.chat, mapped]))))
        XCTAssertEqual(fixture.client.selectedThread, Self.createdThread)
        XCTAssertEqual(fixture.client.activeRun?.threadID, Self.createdThread)
        XCTAssertEqual(fixture.starts.count, 1)
    }

    func testUnmappedNewChatRetainsItsRunAcrossLostReceiptAndReconnect() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        fixture.loseNextStartReceipt = true
        do {
            try await fixture.client.startNewChat(projectID: Self.project.projectID, prompt: "Create once")
            XCTFail("Expected lost receipt")
        } catch Fixture.Failure.receiptLost {}
        let run = try XCTUnwrap(fixture.client.activeRun)
        fixture.client.disconnected()
        try await fixture.connect()
        XCTAssertEqual(fixture.client.activeRun?.id, run.id)
        XCTAssertNil(fixture.client.activeRun?.threadID)
        do {
            try await fixture.client.startNewChat(projectID: Self.project.projectID, prompt: "Create once")
            XCTFail("A missing catalog mapping is not proof the first start was rejected")
        } catch NativeMacLinkedChatClient.Failure.runInProgress {}
        XCTAssertEqual(fixture.starts.count, 1)
    }

    func testModelRefreshFencesOldRepliesAndDoesNotSilentlyChangeSelectedModel() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.offerModels([Self.model], defaultID: Self.model.id)
        try fixture.client.selectModel(Self.model.id)
        try await fixture.client.refreshModels()
        let oldRequest = try XCTUnwrap(fixture.modelRequest)
        try await fixture.client.refreshModels()
        let newRequest = try XCTUnwrap(fixture.modelRequest)
        XCTAssertNotEqual(oldRequest, newRequest)
        try await fixture.client.receive(.models(requestId: oldRequest, models: [], defaultModelId: nil))
        XCTAssertTrue(fixture.client.isRefreshingModels)
        XCTAssertEqual(fixture.client.models, [Self.model])
        try await fixture.client.receive(.models(requestId: newRequest, models: [], defaultModelId: nil))
        XCTAssertFalse(fixture.client.isRefreshingModels)
        XCTAssertEqual(fixture.client.selectedModelID, Self.model.id)
        do {
            try await fixture.client.startNewChat(projectID: Self.project.projectID, prompt: "Wait for a model")
            XCTFail("Must not substitute another model")
        } catch NativeMacLinkedChatClient.Failure.modelUnavailable {}
        XCTAssertTrue(fixture.starts.isEmpty)
        try fixture.client.selectModel(nil)
        try await fixture.client.startNewChat(projectID: Self.project.projectID, prompt: "Use the host default")
        XCTAssertNil(fixture.client.activeRun?.modelID)
    }

    func testOfflineRetainsNamesButFencesActionsAndLateModelReplies() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.receive(.computerName(name: "Cedar Mac"))
        try await fixture.offerModels([Self.model], defaultID: Self.model.id)
        try await fixture.client.refreshModels()
        let oldRequest = try XCTUnwrap(fixture.modelRequest)
        fixture.client.disconnected()
        XCTAssertEqual(fixture.client.connectionStatus, "Offline")
        XCTAssertEqual(fixture.client.computerName, "Cedar Mac")
        XCTAssertEqual(fixture.client.projects, [Self.project])
        XCTAssertEqual(fixture.client.models, [Self.model])
        let previous = fixture.sent
        do { try await fixture.client.refreshModels(); XCTFail("Offline") }
        catch NativeMacLinkedChatClient.Failure.unavailable {}
        do { try await fixture.client.startNewChat(projectID: Self.project.projectID, prompt: "Offline"); XCTFail("Offline") }
        catch NativeMacLinkedChatClient.Failure.unavailable {}
        XCTAssertEqual(fixture.sent, previous)
        try await fixture.connect()
        try await fixture.client.receive(.models(requestId: oldRequest, models: [], defaultModelId: nil))
        XCTAssertEqual(fixture.client.models, [Self.model])
        try await fixture.client.receive(.computerName(name: "Renamed Mac"))
        XCTAssertEqual(fixture.client.computerName, "Renamed Mac")
    }

    func testDefinitelyUnsubmittedNewChatPreservesPriorReplyAndHistory() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        let query = try XCTUnwrap(fixture.historyQuery)
        try await fixture.client.receive(.history(.page(query, entries: [Self.entry], next: nil)))
        try await fixture.client.send("Earlier question")
        let prior = try XCTUnwrap(fixture.client.activeRun)
        try await fixture.client.receive(.started(runId: prior.id))
        try await fixture.client.receive(.reply(runId: prior.id, text: "Keep this answer"))
        try await fixture.client.receive(.finished(runId: prior.id, reason: .complete))
        fixture.rejectNextStart = true
        do {
            try await fixture.client.startNewChat(projectID: Self.project.projectID, prompt: "Not submitted")
            XCTFail("Expected a definite refusal")
        } catch NativeMacLinkedChatClient.WriteFailure.notSubmitted {}
        XCTAssertEqual(fixture.client.activeRun?.id, prior.id)
        XCTAssertEqual(fixture.client.activeRun?.reply, "Keep this answer")
        XCTAssertEqual(fixture.client.selectedThread, Self.thread)
        XCTAssertEqual(fixture.client.history, [Self.entry])
    }

    func testCatalogGapDoesNotForgetAnUncertainNewStart() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.startNewChat(projectID: Self.project.projectID, prompt: "Still pending")
        let run = try XCTUnwrap(fixture.client.activeRun)
        try await fixture.client.receive(.catalog(.changed(.init(epoch: Self.version.epoch, from: 3, revision: 4))))
        XCTAssertEqual(fixture.client.connection, .checking)
        XCTAssertTrue(fixture.client.projects.isEmpty)
        XCTAssertEqual(fixture.client.activeRun?.id, run.id)
        guard case .catalog(.list(let request, _, 0)) = try XCTUnwrap(fixture.sent.last) else {
            return XCTFail("Expected a new catalog after the gap")
        }
        try await fixture.client.receive(.catalog(.page(.init(requestID: request, hostID: String(repeating: "m", count: 43),
            version: .init(epoch: Self.version.epoch, revision: 4), page: 0, last: true,
            projects: [Self.project], chats: [Self.chat]))))
        XCTAssertEqual(fixture.client.activeRun?.id, run.id)
        do {
            try await fixture.client.startNewChat(projectID: Self.project.projectID, prompt: "Still pending")
            XCTFail("Catalog refresh must not authorize a duplicate start")
        } catch NativeMacLinkedChatClient.Failure.runInProgress {}
        XCTAssertEqual(fixture.starts.count, 1)
    }

    func testRefreshingModelsDuringCapabilityDiscoveryDoesNotSkipProjectlessProbe() async throws {
        let fixture = Fixture()
        fixture.afterSend = { body in
            if case .listProjects(let request) = body, NativeDeviceLinkWire.isHistoryOriginRequest(request) {
                try await fixture.client.refreshModels()
            }
        }
        try await fixture.connect()
        XCTAssertTrue(fixture.sent.contains { body in
            if case .listProjects(let request) = body {
                return NativeDeviceLinkWire.isRequest(request, prefix: NativeDeviceLinkWire.projectlessProbe)
            }
            return false
        })
        XCTAssertEqual(fixture.sent.filter { if case .listModels = $0 { true } else { false } }.count, 1)
    }

    func testCompletedLocalTurnsStayVisibleUntilTheirSavedHistoryArrivesWithoutDuplicates() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        try await fixture.client.send("First question")
        let first = try XCTUnwrap(fixture.client.activeRun)
        try await fixture.client.receive(.started(runId: first.id))
        try await fixture.client.receive(.reply(runId: first.id, text: "First answer"))
        try await fixture.client.receive(.finished(runId: first.id, reason: .complete))
        try await fixture.client.send("Second question")
        XCTAssertEqual(fixture.client.completedRuns.map(\.id), [first.id])
        XCTAssertEqual(fixture.client.localTurns(for: Self.thread).first?.reply, "First answer")

        let query = try XCTUnwrap(fixture.historyQuery)
        let suffix = NativeLinkedHistoryMessage.Entry(id: UUID(), role: .assistant, time: 3,
            text: "answer", moreBefore: true, runID: first.id)
        try await fixture.client.receive(.history(.page(query, entries: [suffix], next: Self.entry.id.uuidString.lowercased())))
        let localFirst = try XCTUnwrap(fixture.client.localTurns(for: Self.thread).first { $0.id == first.id })
        XCTAssertEqual(localFirst.prompt, "First question")
        XCTAssertEqual(localFirst.reply, "First answer", "A saved suffix must not replace a complete live reply")
        XCTAssertEqual(fixture.client.completedRuns.map(\.id), [first.id])
        XCTAssertTrue(fixture.client.historyForDisplay.isEmpty, "Only the complete reply should be displayed")

        try await fixture.client.open(Self.thread)
        let latest = try XCTUnwrap(fixture.historyQuery)
        let prompt = NativeLinkedHistoryMessage.Entry(id: UUID(), role: .user, time: 2,
            text: "First question", moreBefore: false, runID: first.id)
        let reply = NativeLinkedHistoryMessage.Entry(id: suffix.id, role: .assistant, time: 3,
            text: "First answer", moreBefore: false, runID: first.id)
        try await fixture.client.receive(.history(.page(latest, entries: [prompt, reply], next: nil)))
        XCTAssertTrue(fixture.client.completedRuns.isEmpty)
        XCTAssertFalse(fixture.client.localTurns(for: Self.thread).contains { $0.id == first.id })
        XCTAssertEqual(fixture.client.historyForDisplay, [prompt, reply])
    }

    func testUnsharingPurgesRetainedLocalTurns() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        try await fixture.client.send("First question")
        let first = try XCTUnwrap(fixture.client.activeRun)
        try await fixture.client.receive(.started(runId: first.id))
        try await fixture.client.receive(.reply(runId: first.id, text: "Private shared answer"))
        try await fixture.client.receive(.finished(runId: first.id, reason: .complete))
        try await fixture.client.send("Second question")
        XCTAssertFalse(fixture.client.completedRuns.isEmpty)
        try await fixture.client.receive(.catalog(.changed(.init(epoch: Self.version.epoch, from: 1, revision: 2,
                                                                  removedProjects: [Self.project.projectID]))))
        XCTAssertTrue(fixture.client.completedRuns.isEmpty)
        XCTAssertTrue(fixture.client.localTurns(for: Self.thread).isEmpty)
        XCTAssertNil(fixture.client.activeRun)
    }

    func testHostLocalCatalogCompletionRefreshesHistoryWithoutInventingALiveRun() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        XCTAssertTrue(fixture.client.isLoadingHistory)
        let initial = try XCTUnwrap(fixture.historyQuery)
        try await fixture.client.receive(.history(.page(initial, entries: [Self.entry], next: nil)))
        XCTAssertFalse(fixture.client.isLoadingHistory)
        let changed = NativeLinkedCatalogMessage.Chat(threadID: Self.thread, projectID: Self.project.projectID,
            title: Self.chat.title, updatedAt: 10, activity: .idle, linkedChatID: nil)
        try await fixture.client.receive(.catalog(.changed(.init(epoch: Self.version.epoch, from: 1, revision: 2,
                                                                  chats: [changed]))))
        XCTAssertTrue(fixture.client.isLoadingHistory)
        XCTAssertEqual(fixture.client.history, [Self.entry], "Refresh must not turn existing history into an empty-chat placeholder")
        let updated = try XCTUnwrap(fixture.historyQuery)
        XCTAssertNotEqual(updated.requestID, initial.requestID)
        let localReply = NativeLinkedHistoryMessage.Entry(id: UUID(), role: .assistant, time: 10,
            text: "Reply begun on the other Mac", moreBefore: false)
        try await fixture.client.receive(.history(.page(updated, entries: [Self.entry, localReply], next: nil)))
        XCTAssertEqual(fixture.client.historyForDisplay, [Self.entry, localReply])
        XCTAssertFalse(fixture.client.isLoadingHistory)
        XCTAssertNil(fixture.client.activeRun)
        XCTAssertTrue(fixture.starts.isEmpty)
    }

    func testLiveReplyAndSavedReplyAreNeverRenderedTwice() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        try await fixture.client.send("Live question")
        let run = try XCTUnwrap(fixture.client.activeRun)
        try await fixture.client.receive(.started(runId: run.id))
        try await fixture.client.receive(.reply(runId: run.id, text: "One live answer"))
        let query = try XCTUnwrap(fixture.historyQuery)
        let saved = NativeLinkedHistoryMessage.Entry(id: UUID(), role: .assistant, time: 3,
            text: "One live", moreBefore: false, runID: run.id)
        try await fixture.client.receive(.history(.page(query, entries: [saved], next: nil)))
        XCTAssertTrue(fixture.client.historyForDisplay.isEmpty)
        XCTAssertEqual(fixture.client.localTurns(for: Self.thread).first?.reply, "One live answer")
        try await fixture.client.open(Self.thread)
        let next = try XCTUnwrap(fixture.historyQuery)
        let longerSaved = NativeLinkedHistoryMessage.Entry(id: saved.id, role: .assistant, time: 3,
            text: "One live answer, completed on the host", moreBefore: false, runID: run.id)
        try await fixture.client.receive(.history(.page(next, entries: [longerSaved], next: nil)))
        XCTAssertEqual(fixture.client.historyForDisplay, [longerSaved])
        XCTAssertNil(fixture.client.localTurns(for: Self.thread).first?.reply)
    }

    func testExplicitStopCanRecoverAnAdmittedRunAfterAnUncertainReceipt() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        try await fixture.client.send("Keep working")
        let runID = try XCTUnwrap(fixture.client.activeRun?.id)
        try await fixture.client.receive(.started(runId: runID))
        let stop = NativeDeviceLinkBody.stop(runId: runID)
        fixture.afterSend = { if $0 == stop { throw Fixture.Failure.receiptLost } }
        do {
            try await fixture.client.stop()
            XCTFail("Expected the first Stop receipt to disappear")
        } catch Fixture.Failure.receiptLost {}

        fixture.client.disconnected()
        try await fixture.connect()
        fixture.afterSend = nil
        fixture.time += 30_000
        XCTAssertEqual(fixture.sent.filter { $0 == stop }.count, 1, "No automatic Stop retry")
        XCTAssertTrue(fixture.client.activeRun?.isActive == true)
        try await fixture.client.stop()
        XCTAssertEqual(fixture.sent.filter { $0 == stop }.count, 2)
        try await fixture.client.receive(.finished(runId: runID, reason: .stopped))
        try await fixture.client.stop()
        XCTAssertEqual(fixture.sent.filter { $0 == stop }.count, 2)
        XCTAssertEqual(fixture.starts.count, 1)
    }

    func testUnresolvedApprovalStaysAvailableAfterAReconnectAndSettlesOnce() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        try await fixture.client.send("Ask first")
        let runID = try XCTUnwrap(fixture.client.activeRun?.id)
        try await fixture.client.receive(.started(runId: runID))
        let approval = Self.approval(runID, deadline: 9_000)
        try await fixture.client.receive(approval)
        let id = try XCTUnwrap(fixture.client.activeRun?.approval?.id)

        fixture.client.disconnected()
        try await fixture.connect()
        try await fixture.client.receive(approval)
        XCTAssertEqual(fixture.client.activeRun?.approval?.id, id)
        try await fixture.client.decide(allow: true)
        try await fixture.client.receive(.approvalResult(runId: runID, approvalId: id, allow: true))
        try await fixture.client.receive(.approvalResult(runId: runID, approvalId: id, allow: false))
        XCTAssertEqual(fixture.client.activeRun?.approval?.result, true)
        XCTAssertEqual(fixture.decisions, [.decision(runId: runID, approvalId: id, allow: true)])
    }

    func testFailedApprovalCheckpointLeavesBothDecisionsAvailableWithoutSending() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        try await fixture.client.send("Review the sample change")
        let runID = try XCTUnwrap(fixture.client.activeRun?.id)
        try await fixture.client.receive(.started(runId: runID))
        try await fixture.client.receive(Self.approval(runID, deadline: 9_000))
        let id = try XCTUnwrap(fixture.client.activeRun?.approval?.id)
        fixture.failNextCheckpoint = true
        do {
            try await fixture.client.decide(allow: true, approvalID: id)
            XCTFail("A failed checkpoint must refuse the decision before transport")
        } catch Fixture.Failure.checkpointSave {}
        XCTAssertTrue(fixture.decisions.isEmpty)
        XCTAssertTrue(fixture.client.canDecide(approvalID: id))
        XCTAssertEqual(fixture.client.activeRun?.approval?.submitted, false)

        try await fixture.client.decide(allow: false, approvalID: id)
        XCTAssertEqual(fixture.decisions, [.decision(runId: runID, approvalId: id, allow: false)])
        try await fixture.client.receive(.approvalResult(runId: runID, approvalId: id, allow: false))
        XCTAssertEqual(fixture.client.activeRun?.approval?.result, false)
        XCTAssertFalse(fixture.client.canDecide(approvalID: id))
    }

    func testReopenedApprovalIsAvailableAfterThePreSendCheckpointPreparedThenThrew() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        try await fixture.client.send("Review the sample change")
        let runID = try XCTUnwrap(fixture.client.activeRun?.id)
        try await fixture.client.receive(.started(runId: runID))
        try await fixture.client.receive(Self.approval(runID, deadline: 9_000))
        let id = try XCTUnwrap(fixture.client.activeRun?.approval?.id)
        fixture.prepareCheckpointBeforeFailure = true
        fixture.failNextCheckpoint = true
        do {
            try await fixture.client.decide(allow: true, approvalID: id)
            XCTFail("The prepared checkpoint reported a save failure")
        } catch Fixture.Failure.checkpointSave {}
        XCTAssertTrue(fixture.decisions.isEmpty)

        let reopened = Fixture(checkpoint: fixture.savedCheckpoint)
        try await reopened.connect()
        XCTAssertTrue(reopened.client.canDecide(approvalID: id),
                      "Recovering the prepared checkpoint must not lock an unsent decision")
        guard reopened.client.canDecide(approvalID: id) else { return }
        try await reopened.client.decide(allow: false, approvalID: id)
        XCTAssertEqual(reopened.decisions, [.decision(runId: runID, approvalId: id, allow: false)])
    }

    func testReconnectAndHostCompletionKeepThreePreviouslyLoadedPages() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        let rows = (1...4).map { i in
            NativeLinkedHistoryMessage.Entry(id: UUID(), role: .assistant,
                time: Int64(i), text: "Reply \(i)", moreBefore: false)
        }
        for index in [2, 1, 0] {
            let query = try XCTUnwrap(fixture.historyQuery)
            let next = index == 0 ? nil : rows[index].id.uuidString.lowercased()
            try await fixture.client.receive(.history(.page(query, entries: [rows[index]], next: next)))
            if next != nil { try await fixture.client.readOlder() }
        }
        XCTAssertEqual(fixture.client.history, Array(rows.prefix(3)))

        fixture.client.disconnected()
        try await fixture.connect()
        XCTAssertEqual(fixture.client.selectedThread, Self.thread)
        XCTAssertEqual(fixture.client.history, Array(rows.prefix(3)))
        if fixture.client.isLoadingHistory, let refreshed = fixture.historyQuery {
            try await fixture.client.receive(.history(.page(refreshed, entries: [rows[2]],
                next: rows[2].id.uuidString.lowercased())))
        }

        let delta = NativeLinkedCatalogMessage.Chat(threadID: Self.thread, projectID: Self.project.projectID,
            title: Self.chat.title, updatedAt: 10, activity: .idle, linkedChatID: nil)
        try await fixture.client.receive(.catalog(.changed(.init(epoch: Self.version.epoch,
            from: 1, revision: 2, chats: [delta]))))
        let latest = try XCTUnwrap(fixture.historyQuery)
        try await fixture.client.receive(.history(.page(latest, entries: Array(rows.suffix(2)),
            next: rows[2].id.uuidString.lowercased())))
        XCTAssertEqual(fixture.client.historyForDisplay.map(\.id), rows.map(\.id))
        XCTAssertTrue(fixture.starts.isEmpty)
    }

    func testWithdrawingOneProjectReopensHistoryForTheProjectThatRemainsShared() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        let other = NativeLinkedCatalogMessage.Project(projectID: String(repeating: "q", count: 43),
            legacyProjectID: UUID().uuidString.lowercased(), name: "Ink")
        let otherThread = UUID().uuidString.lowercased()
        let otherChat = NativeLinkedCatalogMessage.Chat(threadID: otherThread, projectID: other.projectID,
            title: "Notes on ink", updatedAt: 1, activity: .idle, linkedChatID: nil)
        try await fixture.client.receive(.catalog(.changed(.init(epoch: Self.version.epoch, from: 1, revision: 2,
            projects: [other], chats: [otherChat]))))
        try await fixture.client.open(otherThread)
        let initial = try XCTUnwrap(fixture.historyQuery)
        let cursor = Self.entry.id.uuidString.lowercased()
        try await fixture.client.receive(.history(.page(initial, entries: [Self.entry], next: cursor)))

        let nextWrite = fixture.sent.count
        try await fixture.client.receive(.catalog(.changed(.init(epoch: Self.version.epoch, from: 2, revision: 3,
            removedProjects: [Self.project.projectID]))))
        try await fixture.client.readOlder()
        XCTAssertEqual(fixture.client.selectedThread, otherThread)
        XCTAssertEqual(fixture.client.projects, [other])
        let freshProbe = try XCTUnwrap(fixture.sent.dropFirst(nextWrite).compactMap { body -> String? in
            guard case .listProjects(let id) = body, NativeDeviceLinkWire.isHistoryOriginRequest(id) else { return nil }
            return id
        }.last, "History authorization must be renegotiated for the surviving project")
        try await fixture.client.receive(.catalogOffer(requestId: freshProbe, projects: [],
            features: ["models", "history-v1", "history-origin-v1"]))
        let head = try XCTUnwrap(fixture.historyQuery)
        XCTAssertEqual(fixture.sent.last, .history(.read(head, before: nil)))
        let newCursor = UUID().uuidString.lowercased()
        try await fixture.client.receive(.history(.page(head, entries: [Self.entry], next: newCursor)))
        let next = try XCTUnwrap(fixture.historyQuery)
        XCTAssertEqual(fixture.sent.last, .history(.read(next, before: newCursor)))
        let earlier = NativeLinkedHistoryMessage.Entry(id: UUID(), role: .user, time: 0,
            text: "Earlier question", moreBefore: false)
        try await fixture.client.receive(.history(.page(next, entries: [earlier], next: nil)))
        XCTAssertEqual(fixture.client.history, [earlier, Self.entry])
        XCTAssertTrue(fixture.starts.isEmpty)
    }

    func testDroppedHistoryPageTimesOutAndRetriesWithANewValidCursor() async throws {
        let fixture = Fixture()
        try await fixture.connect()
        try await fixture.client.open(Self.thread)
        let head = try XCTUnwrap(fixture.historyQuery)
        let oldCursor = UUID().uuidString.lowercased()
        try await fixture.client.receive(.history(.page(head, entries: [Self.entry], next: oldCursor)))
        try await fixture.client.readOlder()
        let lost = try XCTUnwrap(fixture.historyQuery)
        XCTAssertTrue(fixture.client.isLoadingHistory)
        fixture.time += 15_000
        fixture.client.expireHistoryRead()
        XCTAssertFalse(fixture.client.isLoadingHistory)
        XCTAssertEqual(fixture.client.historyError, .notReady)

        try await fixture.client.retryHistory()
        let restarted = try XCTUnwrap(fixture.historyQuery)
        let newCursor = UUID().uuidString.lowercased()
        try await fixture.client.receive(.history(.page(restarted, entries: [Self.entry], next: newCursor)))
        let next = try XCTUnwrap(fixture.historyQuery)
        XCTAssertNotEqual(next, lost)
        XCTAssertEqual(fixture.sent.last, .history(.read(next, before: newCursor)))
        try await fixture.client.receive(.history(.page(lost, entries: [], next: nil)))
        XCTAssertTrue(fixture.client.isLoadingHistory)
        let earlier = NativeLinkedHistoryMessage.Entry(id: UUID(), role: .user, time: 0,
            text: "Earlier question", moreBefore: false)
        try await fixture.client.receive(.history(.page(next, entries: [earlier], next: nil)))
        XCTAssertEqual(fixture.client.history, [earlier, Self.entry])
        XCTAssertFalse(fixture.client.isLoadingHistory)
    }

    func testLegacyHeadKeepsTheLinkedTurnWhenLaterTextCouldBeAnIdenticalLocalTurn() async throws {
        let fixture = Fixture()
        try await fixture.connect(historyOrigin: false)
        try await fixture.client.open(Self.thread)
        let initial = try XCTUnwrap(fixture.historyQuery)
        let old = [
            NativeLinkedHistoryMessage.Entry(id: UUID(), role: .user, time: 1, text: "Same question", moreBefore: false),
            NativeLinkedHistoryMessage.Entry(id: UUID(), role: .assistant, time: 2, text: "Same answer", moreBefore: false),
        ]
        try await fixture.client.receive(.history(.page(initial, entries: old, next: nil)))
        try await fixture.client.send("Same question")
        let runID = try XCTUnwrap(fixture.client.activeRun?.id)
        try await fixture.client.receive(.started(runId: runID))
        try await fixture.client.receive(.reply(runId: runID, text: "Same answer"))
        try await fixture.client.receive(.finished(runId: runID, reason: .complete))
        XCTAssertEqual(fixture.client.localTurns(for: Self.thread).first?.reply, "Same answer")

        try await fixture.client.open(Self.thread)
        let latest = try XCTUnwrap(fixture.historyQuery)
        let saved = [
            NativeLinkedHistoryMessage.Entry(id: UUID(), role: .user, time: 3, text: "Same question", moreBefore: false),
            NativeLinkedHistoryMessage.Entry(id: UUID(), role: .assistant, time: 4, text: "Same answer", moreBefore: false),
        ]
        try await fixture.client.receive(.history(.page(latest, entries: old + saved, next: nil)))
        XCTAssertEqual(fixture.client.historyForDisplay, old,
                       "An anchored legacy page still cannot identify the linked turn by text")
        XCTAssertEqual(fixture.client.localTurns(for: Self.thread).map(\.id), [runID])
        XCTAssertEqual(fixture.client.localTurns(for: Self.thread).first?.reply, "Same answer")
        XCTAssertFalse(fixture.client.isLoadingHistory)

        fixture.client.disconnected()
        try await fixture.connect(historyOrigin: true)
        try await fixture.client.open(Self.thread)
        let authenticated = try XCTUnwrap(fixture.historyQuery)
        let linked = [
            NativeLinkedHistoryMessage.Entry(id: UUID(), role: .user, time: 5, text: "Same question",
                moreBefore: false, runID: runID),
            NativeLinkedHistoryMessage.Entry(id: UUID(), role: .assistant, time: 6, text: "Same answer",
                moreBefore: false, runID: runID),
        ]
        try await fixture.client.receive(.history(.page(authenticated, entries: old + saved + linked, next: nil)))
        XCTAssertEqual(fixture.client.historyForDisplay, old + saved + linked)
        XCTAssertTrue(fixture.client.localTurns(for: Self.thread).isEmpty,
                      "Only authenticated run origin can replace the linked projection")
    }

    func testAmbiguousLegacyHeadLoadsEarlierWithTheReplacementCursorAndKeepsVisibleRows() async throws {
        let fixture = Fixture()
        try await fixture.connect(historyOrigin: false)
        try await fixture.client.open(Self.thread)
        let originalHead = try XCTUnwrap(fixture.historyQuery)
        let anchor = Self.entry
        let invalidatedCursor = UUID().uuidString.lowercased()
        try await fixture.client.receive(.history(.page(originalHead, entries: [anchor], next: invalidatedCursor)))
        try await fixture.client.send("Same question")
        let runID = try XCTUnwrap(fixture.client.activeRun?.id)
        try await fixture.client.receive(.started(runId: runID))
        try await fixture.client.receive(.reply(runId: runID, text: "Same answer"))
        try await fixture.client.receive(.finished(runId: runID, reason: .complete))

        try await fixture.client.open(Self.thread)
        let newHead = try XCTUnwrap(fixture.historyQuery)
        let newer = [
            NativeLinkedHistoryMessage.Entry(id: UUID(), role: .user, time: 3, text: "Same question", moreBefore: false),
            NativeLinkedHistoryMessage.Entry(id: UUID(), role: .assistant, time: 4, text: "Same answer", moreBefore: false),
        ]
        let replacementCursor = UUID().uuidString.lowercased()
        try await fixture.client.receive(.history(.page(newHead, entries: [anchor] + newer, next: replacementCursor)))
        XCTAssertEqual(fixture.client.historyForDisplay, [anchor])
        XCTAssertEqual(fixture.client.localTurns(for: Self.thread).map(\.id), [runID])
        XCTAssertEqual(fixture.client.olderHistory, replacementCursor)
        XCTAssertNil(fixture.client.historyError)

        let priorQuery = fixture.historyQuery
        try await fixture.client.readOlder()
        let olderQuery = try XCTUnwrap(fixture.historyQuery)
        XCTAssertNotEqual(olderQuery, priorQuery)
        XCTAssertEqual(fixture.sent.last, .history(.read(olderQuery, before: replacementCursor)))
        let earlier = NativeLinkedHistoryMessage.Entry(id: UUID(), role: .user, time: 0,
            text: "A unique earlier question", moreBefore: false)
        try await fixture.client.receive(.history(.page(olderQuery, entries: [earlier], next: nil)))
        XCTAssertEqual(fixture.client.historyForDisplay, [earlier, anchor])
        XCTAssertEqual(fixture.client.localTurns(for: Self.thread).map(\.id), [runID])
        XCTAssertNil(fixture.client.olderHistory)
    }

    func testExactStagedStopCanBeRetriedAfterRelaunchBeforeDiscovery() async throws {
        let id = UUID().uuidString.lowercased()
        var run = NativeMacLinkedChatClient.Run(id: id, threadID: Self.thread, projectID: Self.project.projectID,
                                              linkedChatID: Self.thread, prompt: "Keep the original run", modelID: nil)
        run.started = true
        run.stopping = true
        run.stopRetryAt = 10_000
        var pending = true
        var sent: [NativeDeviceLinkBody] = []
        let client = NativeMacLinkedChatClient(now: { 30_000 }, isAuthorized: { true },
            checkpoint: .init(activeRun: run), stopIsStaged: { pending && $0 == id }) { body in
            sent.append(body)
            pending = false
        }
        XCTAssertEqual(client.connection, .offline, "Catalog discovery waits for the already staged Stop")
        XCTAssertTrue(client.canStop)
        do { try await client.stop() }
        catch { XCTFail("The original staged Stop could not be retried: \(error)") }
        XCTAssertEqual(sent, [.stop(runId: id)])
        XCTAssertFalse(client.canStop)
        XCTAssertEqual(client.activeRun?.id, id)
        XCTAssertNil(client.activeRun?.finish)
    }

    func testAnOriginlessHistoryReadRequestedBeforeFinishCannotHideTheLinkedTurn() async throws {
        let fixture = Fixture()
        try await fixture.connect(historyOrigin: false)
        try await fixture.client.open(Self.thread)
        let initial = try XCTUnwrap(fixture.historyQuery)
        try await fixture.client.receive(.history(.page(initial, entries: [Self.entry], next: nil)))
        try await fixture.client.send("Same question")
        let runID = try XCTUnwrap(fixture.client.activeRun?.id)
        try await fixture.client.receive(.started(runId: runID))
        try await fixture.client.receive(.reply(runId: runID, text: "Same answer"))
        try await fixture.client.open(Self.thread)
        let beforeFinish = try XCTUnwrap(fixture.historyQuery)

        try await fixture.client.receive(.finished(runId: runID, reason: .complete))
        let otherwiseIdenticalTurn = [
            NativeLinkedHistoryMessage.Entry(id: UUID(), role: .user, time: 3, text: "Same question", moreBefore: false),
            NativeLinkedHistoryMessage.Entry(id: UUID(), role: .assistant, time: 4, text: "Same answer", moreBefore: false),
        ]
        try await fixture.client.receive(.history(.page(beforeFinish, entries: [Self.entry] + otherwiseIdenticalTurn, next: nil)))
        XCTAssertEqual(fixture.client.localTurns(for: Self.thread).first?.id, runID)
        XCTAssertEqual(fixture.client.historyForDisplay, [Self.entry] + otherwiseIdenticalTurn)

        try await fixture.client.send("Continue")
        XCTAssertEqual(fixture.client.completedRuns.first?.id, runID)
        XCTAssertEqual(fixture.client.completedRuns.first?.reply, "Same answer")
    }

    private static let model = NativeDeviceLinkBody.Model(id: "cedar-model", name: "Cedar model", provider: "ollama")
    private static let createdThread = "513a3acd-ed92-4193-912d-e8108c5bb25d"

    private static let thread = "f84f6099-4cbb-41b0-a672-4aa195cd1818"
    private static let project = NativeLinkedCatalogMessage.Project(
        projectID: String(repeating: "p", count: 43), legacyProjectID: "a59f026e-dc73-432e-8502-c19fd7518cc7", name: "Cedar"
    )
    private static let chat = NativeLinkedCatalogMessage.Chat(
        threadID: thread, projectID: project.projectID, title: "Chat on Cedar", updatedAt: 1, activity: .idle, linkedChatID: nil
    )
    private static let projectless = NativeLinkedCatalogMessage.Chat(
        threadID: "5aefb613-83fe-4577-b00b-3d11e2d02b65", projectID: nil, title: "Loose chat",
        updatedAt: 1, activity: .idle, linkedChatID: nil
    )
    private static let version = NativeLinkedCatalogMessage.Version(epoch: "180c1a91-a96a-4b7c-b0ec-4d9b9920a2ee", revision: 1)
    private static let secondApprovalID = "60469bb2-cecc-48d7-8f00-ecc8a9e98fd4"
    private static let entry = NativeLinkedHistoryMessage.Entry(
        id: UUID(uuidString: "73369bf8-0d8c-4aa4-9718-220e8b055cdd")!, role: .assistant,
        time: 1, text: "Saved answer", moreBefore: false
    )

    private static func approval(_ runID: String, deadline: Int64) -> NativeDeviceLinkBody {
        .approval(runId: runID, approvalId: "e0fe4f66-f322-403d-bb25-ac27718bc3ad", summary: "Review", deadline: deadline)
    }

    @MainActor private final class Fixture {
        enum Failure: Error { case receiptLost, checkpointSave }
        var failNextCheckpoint = false
        var prepareCheckpointBeforeFailure = false
        var sent: [NativeDeviceLinkBody] = []
        var time: Int64 = 1_000
        var loseNextStartReceipt = false
        var rejectNextStart = false
        var afterSend: ((NativeDeviceLinkBody) async throws -> Void)?
        var catalogRequest: String?
        let initialCheckpoint: NativeMacLinkedChatClient.Checkpoint
        private(set) var savedCheckpoint: NativeMacLinkedChatClient.Checkpoint

        init(checkpoint: NativeMacLinkedChatClient.Checkpoint = .init()) {
            initialCheckpoint = checkpoint
            savedCheckpoint = checkpoint
        }

        lazy var client = NativeMacLinkedChatClient(now: { [unowned self] in time }, isAuthorized: { true },
            checkpoint: initialCheckpoint, save: { [unowned self] in
                if failNextCheckpoint {
                    failNextCheckpoint = false
                    if prepareCheckpointBeforeFailure { savedCheckpoint = $0 }
                    throw Failure.checkpointSave
                }
                savedCheckpoint = $0
            }) { [unowned self] body in
            sent.append(body)
            switch body {
            case .start, .startInChat, .startProjectless:
                if rejectNextStart {
                    rejectNextStart = false
                    throw NativeMacLinkedChatClient.WriteFailure.notSubmitted
                }
                if loseNextStartReceipt {
                    loseNextStartReceipt = false
                    throw Failure.receiptLost
                }
            default: break
            }
            try await afterSend?(body)
        }

        var starts: [NativeDeviceLinkBody] {
            sent.filter { switch $0 { case .start, .startInChat, .startProjectless: true; default: false } }
        }
        var modelRequest: String? {
            for case .listModels(let request) in sent.reversed() { return request }
            return nil
        }
        func offerModels(_ models: [NativeDeviceLinkBody.Model], defaultID: String?) async throws {
            let request = try XCTUnwrap(modelRequest)
            try await client.receive(.models(requestId: request, models: models, defaultModelId: defaultID))
        }
        var decisions: [NativeDeviceLinkBody] { sent.filter { if case .decision = $0 { return true }; return false } }
        var historyQuery: NativeLinkedHistoryMessage.Query? {
            for case .history(.read(let query, _)) in sent.reversed() { return query }
            return nil
        }

        func connect(historyOrigin: Bool = true) async throws {
            try await client.reconnected()
            guard case .listProjects(let probe) = try XCTUnwrap(sent.last) else {
                XCTFail("Expected an existing catalog capability request")
                return
            }
            try await client.receive(.catalogOffer(requestId: probe, projects: [], features: ["models", NativeDeviceLinkWire.catalogFeature]))
            for case .catalog(.list(let request, _, 0)) in sent.reversed() {
                catalogRequest = request
                break
            }
            try await sendOldCatalog()
            for case .listProjects(let probe) in Array(sent).reversed()
                where NativeDeviceLinkWire.isHistoryOriginRequest(probe) {
                if historyOrigin {
                    try await client.receive(.catalogOffer(requestId: probe, projects: [],
                                                           features: ["models", "history-v1", "history-origin-v1"]))
                } else {
                    try await client.receive(.projects(requestId: probe, projects: []))
                    guard case .listProjects(let baseProbe) = try XCTUnwrap(sent.last) else {
                        return XCTFail("Expected the base history capability probe")
                    }
                    try await client.receive(.catalogOffer(requestId: baseProbe, projects: [],
                                                           features: ["models", "history-v1"]))
                }
                break
            }
        }

        func sendOldCatalog() async throws {
            let request = try XCTUnwrap(catalogRequest)
            try await client.receive(.catalog(.page(.init(requestID: request, hostID: String(repeating: "m", count: 43),
                                                           version: NativeMacLinkedChatClientTests.version,
                                                           page: 0, last: true, projects: [NativeMacLinkedChatClientTests.project],
                                                           chats: [NativeMacLinkedChatClientTests.chat, NativeMacLinkedChatClientTests.projectless]))))
        }
    }
}
#endif
