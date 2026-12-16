import Foundation
import FusionCore
import Network
import XCTest
@testable import FusionMac

/// Real TCP plus the production HTTP transport, with synthetic requests only.
final class NativeSyncLoopbackRecoveryTests: XCTestCase {
    func testRestoredCompactedBackupPublishesReadableMessages() async throws {
        let fixture = try ChatSyncWriterFixture()
        defer { fixture.clean() }
        let prompt = try NativeChatMessageRecord(id: UUID(), role: .user, content: "Local question",
            createdAtMilliseconds: 1_000)
        let answer = try NativeChatMessageRecord(id: UUID(), role: .assistant, content: "Local answer",
            createdAtMilliseconds: 2_000)
        let source = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let head = try await source.create(metadata: .init(ownerID: fixture.owner, title: "Restored chat",
            createdAtMilliseconds: 1_000), initialRecords: [
                .init(messages: [prompt, answer], updatedAtMilliseconds: 2_000)
            ]).metadata
        let capture = try await source.captureContext(threadID: head.id, expectedRevision: head.revision,
            maximumMessages: 2, maximumUTF8Bytes: 4_096)
        _ = try await source.commitContext(capture: capture, summary: "Local summary",
            createdAtMilliseconds: 3_000)

        let restoredRoot = fixture.root.appendingPathComponent("restored", isDirectory: true)
        try await source.createPreOptInSyncBackup(destination: restoredRoot)
        let chatPath = "chats-v2/\(head.id.uuidString)"
        let originalLog = fixture.root.appendingPathComponent(chatPath).appendingPathComponent("messages.jsonl")
        let restoredLog = restoredRoot.appendingPathComponent(chatPath).appendingPathComponent("messages.jsonl")
        let restoredContext = restoredRoot.appendingPathComponent(chatPath).appendingPathComponent("context.json")
        let contextBytes = try Data(contentsOf: restoredContext)
        XCTAssertEqual(try Data(contentsOf: restoredLog), try Data(contentsOf: originalLog))
        XCTAssertNotEqual(try FileManager.default.attributesOfItem(atPath: restoredLog.path)[.systemFileNumber] as? NSNumber,
                          try FileManager.default.attributesOfItem(atPath: originalLog.path)[.systemFileNumber] as? NSNumber)

        let storage = NativeChatFolderThreadStorage(rootURL: restoredRoot, owner: fixture.owner)
        _ = try await storage.load(ownerID: fixture.owner)
        let (readable, _) = try await storage.logicalPage(threadID: head.id, before: nil)
        XCTAssertEqual(readable.messages, [prompt, answer])
        let server = try await SyncRecoveryLoopbackServer(respond: ChatSyncWriterFixture.respond)
        defer { server.stop() }
        let grant = try grant(port: server.port, scope: .chatSync)
        let binding = NativeChatSyncCoordinator.Binding(key: grant.session.key, profile: fixture.owner)
        let coordinator = NativeChatSyncCoordinator(storage: storage)
        _ = try await coordinator.setEnabled(true, binding: binding, authorize: {})
        let status = try await coordinator.synchronize(binding: binding,
            client: NativeChatSyncClient(grant: grant, transport: transport(), authorize: {}, now: { .now }))
        XCTAssertNotNil(status.lastSync)

        let writes = try ChatSyncWriterFixture.writes(server.requests)
        XCTAssertEqual(writes.compactMap { change in
            if case .message(let message) = change.entry { return message.text }
            return nil
        }, [prompt.content, answer.content])
        XCTAssertFalse(writes.contains { change in
            if case .chat(let chat) = change.entry { return chat.summary != nil }
            return false
        }, "A replaced log cannot vouch for the whole prefix covered by its old summary")
        XCTAssertEqual(try Data(contentsOf: restoredContext), contextBytes)
    }

    func testHistoricalWriterRecordsPublishOverLoopback() async throws {
        let fixture = try ChatSyncWriterFixture()
        defer { fixture.clean() }
        let store = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let project = try NativeChatProjectReference(key: String(repeating: "c", count: 64), displayName: "Local project")
        let head = NativeChatFolderMetadata(ownerID: fixture.owner, title: "Project history",
            titleIsUserDefined: true, createdAtMilliseconds: 1_000, project: project)
        let prompt = try NativeChatMessageRecord(id: UUID(), role: .user, content: "Original prompt",
            createdAtMilliseconds: 1_000)
        let failedRun = try execution(for: prompt).transitioning(status: .error, completedAtMilliseconds: 2_000,
            failureCode: .providerFailure, failureDiagnostic: .init(category: .serverUnavailable, httpStatus: 503))
        let failedOutput = try response(for: failedRun, in: head.id, revision: 3, text: "Failed partial")
        let retry = try NativeChatMessageRecord(id: UUID(), role: .user, content: prompt.content,
            createdAtMilliseconds: 3_000, previousAttemptMessageID: prompt.id)
        let retryRun = try execution(for: retry)
        let result = try NativeChatMessageRecord(id: UUID(), role: .assistant, content: "Retried answer",
            createdAtMilliseconds: 4_000, memoryCitation: .init(vaultID: UUID(), paths: ["shared/synthetic.md"]))
        let completed = try retryRun.transitioning(status: .complete, assistantMessageID: result.id,
            completedAtMilliseconds: 4_000)
        let approval = try approvedTool(for: retryRun, owner: fixture.owner, threadID: head.id)
        let attached = try NativeChatMessageRecord(id: UUID(), role: .user, content: "Attached prompt",
            createdAtMilliseconds: 5_000, composerAttachmentsIncluded: true)
        let attachment = NativeChatSyncAttachment(fileName: "attached.txt", size: 24)
        let stopped = try execution(for: attached).transitioning(status: .cancelled, completedAtMilliseconds: 6_000)
        let stoppedOutput = try response(for: stopped, in: head.id, revision: 7, text: "Stopped partial")
        let saved = try await store.create(metadata: head, initialRecords: [
            .init(messages: [prompt], executions: [execution(for: prompt, id: failedRun.executionID)],
                updatedAtMilliseconds: 1_000),
            .init(executions: [failedRun], responseStates: [failedOutput], updatedAtMilliseconds: 2_000),
            .init(messages: [retry], executions: [retryRun], updatedAtMilliseconds: 3_000),
            .init(messages: [result], executions: [completed], toolRecords: [approval],
                updatedAtMilliseconds: 4_000, toolHistoryVersion: 2),
            .init(messages: [attached], executions: [execution(for: attached, id: stopped.executionID)],
                updatedAtMilliseconds: 5_000, syncAttachmentsByMessageID: [attached.id: [attachment]]),
            .init(executions: [stopped], responseStates: [stoppedOutput], updatedAtMilliseconds: 6_000)
        ])
        var renamed = saved.metadata
        renamed.title = "Renamed project history"
        renamed.pinned = true
        renamed.archived = true
        renamed = try await store.updateMetadata(renamed, expectedRevision: saved.metadata.revision)

        let legacyPrompt = try NativeChatMessageRecord(id: UUID(), role: .user, content: "Legacy attached prompt",
            createdAtMilliseconds: 1_000, composerAttachmentsIncluded: true)
        let legacy = NativeChatFolderMetadata(ownerID: fixture.owner, title: "Migrated history",
            createdAtMilliseconds: 1_000)
        let inherited = try NativeChatInheritedResponseContext(userMessageID: legacyPrompt.id,
            sourceThreadID: head.id, sourceUserMessageID: prompt.id, sourceExecutionID: failedRun.executionID,
            sourceSequence: 1, status: .error, content: failedOutput.content, isTruncated: false,
            providerKind: failedRun.providerKind, providerID: failedRun.providerID, modelID: failedRun.modelID)
        var legacyHead = legacy
        legacyHead.inheritedResponseContexts = [inherited]
        let legacySaved = try await store.create(metadata: legacyHead, initialRecords: [
            .init(messages: [legacyPrompt], updatedAtMilliseconds: 1_000)
        ])
        let archivedMarker = try NativeChatSyncLegacyFixture.write(in: fixture.root, owner: fixture.owner)
        let keptPrompt = try NativeChatMessageRecord(id: UUID(), role: .user, content: "Kept Side Chat prompt",
            createdAtMilliseconds: 2_000)
        let kept = NativeChatFolderMetadata(ownerID: fixture.owner, title: "Kept Side Chat",
            createdAtMilliseconds: 1_000, updatedAtMilliseconds: 2_000,
            lineage: .init(kind: .edit, parentThreadID: legacy.id, parentMessageID: legacyPrompt.id),
            inheritedResponseContexts: [inherited])
        _ = try await store.clonePrefixThroughMessage(sourceThreadID: legacy.id, target: legacyPrompt,
            expectedSourceRevision: legacySaved.metadata.revision, metadata: kept, operationID: kept.id,
            appending: [keptPrompt], preservingSourceHistory: true)
        let deleted = try await store.create(metadata: .init(ownerID: fixture.owner, title: "Deleted chat",
            createdAtMilliseconds: 1_000)).metadata
        try await store.delete(threadID: deleted.id, expectedRevision: deleted.revision)

        let storage = NativeChatFolderThreadStorage(rootURL: fixture.root, owner: fixture.owner)
        _ = try await storage.load(ownerID: fixture.owner)
        let (opened, _) = try await storage.logicalPage(threadID: renamed.id, before: nil)
        XCTAssertEqual(opened.executions.map(\.modelID), [failedRun.modelID, retryRun.modelID, stopped.modelID])
        XCTAssertEqual(opened.executions.first?.failureDiagnostic?.httpStatus, 503)
        XCTAssertEqual(opened.toolHistory?.records.first?.review?.disposition, .acceptedForThisAttempt)
        XCTAssertEqual(opened.messages.first { $0.id == retry.id }?.previousAttemptMessageID, prompt.id)
        let (openedKept, _) = try await storage.logicalPage(threadID: kept.id, before: nil)
        XCTAssertEqual(openedKept.inheritedResponseContexts, [inherited])

        let server = try await SyncRecoveryLoopbackServer(respond: ChatSyncWriterFixture.respond)
        defer { server.stop() }
        let grant = try grant(port: server.port, scope: .chatSync)
        let binding = NativeChatSyncCoordinator.Binding(key: grant.session.key, profile: fixture.owner)
        let coordinator = NativeChatSyncCoordinator(storage: storage)
        _ = try await coordinator.setEnabled(true, binding: binding, authorize: {})
        let status = try await coordinator.synchronize(binding: binding,
            client: NativeChatSyncClient(grant: grant, transport: transport(), authorize: {}, now: { .now }))
        XCTAssertNotNil(status.lastSync)
        let writes = try ChatSyncWriterFixture.writes(server.requests)
        let chats = writes.compactMap { change -> NativeHostedChatSyncChat? in
            if case .chat(let chat) = change.entry { return chat }
            return nil
        }
        XCTAssertEqual(Set(chats.map(\.title)), ["Renamed project history", "Migrated history", "Kept Side Chat"])
        XCTAssertEqual(chats.first { $0.title == renamed.title }?.pinned, true)
        XCTAssertEqual(chats.first { $0.title == renamed.title }?.archived, true)
        let messages = writes.compactMap { change -> NativeHostedChatSyncMessage? in
            if case .message(let message) = change.entry { return message }
            return nil
        }
        XCTAssertTrue(messages.contains { $0.text == failedOutput.content && $0.status == .failed })
        XCTAssertTrue(messages.contains { $0.text == stoppedOutput.content && $0.status == .partial })
        XCTAssertTrue(messages.contains { $0.text == result.content && $0.toolSummaries == ["createDirectory: completed"] &&
            $0.citations == [.init(label: "synthetic.md", url: nil)] })
        XCTAssertTrue(messages.contains { $0.text == attached.content && $0.attachments == [attachment] })
        XCTAssertTrue(messages.contains { $0.text == legacyPrompt.content && $0.attachmentDetailsUnavailable == true })
        XCTAssertTrue(messages.contains { $0.text == keptPrompt.content })
        let marker = fixture.root.appendingPathComponent("chats-v2").appendingPathComponent(NativeChatSyncLegacyFixture.name)
        XCTAssertEqual(try Data(contentsOf: marker), archivedMarker)
    }

    func testWriterConflictCopyStaysLocalAndUnreadableReplayWaitsOverLoopback() async throws {
        let fixture = try ChatSyncWriterFixture()
        defer { fixture.clean() }
        let store = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let chat = NativeChatFolderMetadata(ownerID: fixture.owner, title: "Overlap", createdAtMilliseconds: 1_000)
        let existing = try NativeChatMessageRecord(id: UUID(), role: .user, content: "Local history",
            createdAtMilliseconds: 1_000)
        _ = try await store.create(metadata: chat, initialRecords: [
            .init(messages: [existing], updatedAtMilliseconds: 1_000)
        ])
        let raw = chat.id.uuidString.lowercased()
        let rows: [NativeChatSyncEntry] = [
            .chat(.init(chatId: raw, revision: String(repeating: "2", count: 64), title: chat.title,
                createdAt: 1_000, updatedAt: 1_000, pinned: false, archived: false, summary: nil)),
            .message(.init(chatId: raw, messageId: existing.id.uuidString.lowercased(), createdAt: 1_000,
                role: .user, text: "Remote history", reasoningSummary: nil, citations: nil,
                toolSummaries: nil, attachments: nil))
        ]
        let server = try await SyncRecoveryLoopbackServer { request in
            try ChatSyncWriterFixture.respond(request, rows: rows)
        }
        defer { server.stop() }
        let grant = try grant(port: server.port, scope: .chatSync)
        let binding = NativeChatSyncCoordinator.Binding(key: grant.session.key, profile: fixture.owner)
        let storage = NativeChatFolderThreadStorage(rootURL: fixture.root, owner: fixture.owner)
        let coordinator = NativeChatSyncCoordinator(storage: storage)
        _ = try await coordinator.setEnabled(true, binding: binding, authorize: {})
        let journal = fixture.root.appendingPathComponent("chat-sync-v1.json")
        let beforePublication = try Data(contentsOf: journal)
        let client = NativeChatSyncClient(grant: grant, transport: transport(), authorize: {}, now: { .now })
        let status = try await coordinator.synchronize(binding: binding, client: client)
        XCTAssertEqual(status.conflicts, 1)
        XCTAssertTrue(try ChatSyncWriterFixture.writes(server.requests).isEmpty)
        let library = try await storage.load(ownerID: fixture.owner)
        let copy = try XCTUnwrap(library.threads.first { $0.title == "Conflicted copy of Overlap" })
        let (opened, _) = try await storage.logicalPage(threadID: copy.id, before: nil)
        XCTAssertEqual(opened.messages.map(\.content), ["Remote history"])
        let (original, _) = try await storage.logicalPage(threadID: chat.id, before: nil)
        XCTAssertEqual(original.messages, [existing])

        // A crash can leave a conflict copy published before the sync cursor commits.
        try beforePublication.write(to: journal)
        let copyLog = fixture.root.appendingPathComponent("chats-v2/\(copy.id.uuidString)/messages.jsonl")
        let saved = try Data(contentsOf: copyLog)
        var unreadable = saved
        unreadable[0] = 0x21
        try unreadable.write(to: copyLog)
        let healthy = try await store.create(metadata: .init(ownerID: fixture.owner,
            title: "Unrelated chat", createdAtMilliseconds: 1_000)).metadata.id
        let interrupted = try await coordinator.synchronize(binding: binding, client: client)
        XCTAssertEqual(interrupted.skipped, [copy.id: copy.title])
        XCTAssertEqual(try Data(contentsOf: copyLog), unreadable)
        XCTAssertEqual(try ChatSyncWriterFixture.writes(server.requests).compactMap { $0.entry?.chatID },
                       [healthy.uuidString.lowercased()])

        try saved.write(to: copyLog)
        let repaired = try await coordinator.synchronize(binding: binding, client: client)
        XCTAssertTrue(repaired.skipped.isEmpty)
        XCTAssertEqual(repaired.conflicts, 1)
        let copies = try await store.list().filter { $0.title == copy.title }
        XCTAssertEqual(copies.map(\.id), [copy.id])
    }

    func testWriterReplyBeyondHostedLimitDoesNotPublishAnIncompleteChat() async throws {
        let fixture = try ChatSyncWriterFixture()
        defer { fixture.clean() }
        let store = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let long = NativeChatFolderMetadata(ownerID: fixture.owner, title: "Long local reply", createdAtMilliseconds: 1_000)
        let body = String(repeating: "a", count: NativeChatSyncLimits.maxMessageBytes + 1)
        let reply = try NativeChatMessageRecord(id: UUID(), role: .assistant, content: body, createdAtMilliseconds: 2_000)
        _ = try await store.create(metadata: long, initialRecords: [
            .init(messages: [reply], updatedAtMilliseconds: 2_000)
        ])
        let ordinary = NativeChatFolderMetadata(ownerID: fixture.owner, title: "Ordinary chat",
            createdAtMilliseconds: 1_000)
        _ = try await store.create(metadata: ordinary)
        let server = try await SyncRecoveryLoopbackServer(respond: ChatSyncWriterFixture.respond)
        defer { server.stop() }
        let grant = try grant(port: server.port, scope: .chatSync)
        let binding = NativeChatSyncCoordinator.Binding(key: grant.session.key, profile: fixture.owner)
        let storage = NativeChatFolderThreadStorage(rootURL: fixture.root, owner: fixture.owner)
        let coordinator = NativeChatSyncCoordinator(storage: storage)
        _ = try await coordinator.setEnabled(true, binding: binding, authorize: {})
        let status = try await coordinator.synchronize(binding: binding,
            client: NativeChatSyncClient(grant: grant, transport: transport(), authorize: {}, now: { .now }))
        XCTAssertNotNil(status.lastSync)
        let writes = try ChatSyncWriterFixture.writes(server.requests)
        XCTAssertEqual(writes.compactMap { change in
            if case .chat(let chat) = change.entry { return chat.title }
            return nil
        }, [ordinary.title])
        _ = try await storage.load(ownerID: fixture.owner)
        let (readable, _) = try await storage.logicalPage(threadID: long.id, before: nil)
        XCTAssertEqual(readable.messages.map(\.content), [body])
    }

    @MainActor
    func testTemporarySideChatDraftDoesNotEnterLoopbackSync() async throws {
        let fixture = try ChatSyncWriterFixture()
        defer { fixture.clean() }
        let storage = NativeChatFolderThreadStorage(rootURL: fixture.root, owner: fixture.owner)
        _ = try await storage.load(ownerID: fixture.owner)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let memory = NativeMemoryVaultAccess(bookmarks: NativeMemoryGalaxyBookmarks(defaults: defaults),
            importWitnessDirectory: fixture.root)
        let pane = NativeChatPaneStore(paneID: UUID(), runtime: NeverDispatchRuntime(), provider: .developerDefault,
            sideChatSeed: [], composerMemoryVaultAccess: memory)
        pane.draft = "Transient Side Chat draft"
        XCTAssertEqual(pane.draft, "Transient Side Chat draft")
        let server = try await SyncRecoveryLoopbackServer(respond: ChatSyncWriterFixture.respond)
        defer { server.stop() }
        let grant = try grant(port: server.port, scope: .chatSync)
        let binding = NativeChatSyncCoordinator.Binding(key: grant.session.key, profile: fixture.owner)
        let coordinator = NativeChatSyncCoordinator(storage: storage)
        _ = try await coordinator.setEnabled(true, binding: binding, authorize: {})
        let status = try await coordinator.synchronize(binding: binding,
            client: NativeChatSyncClient(grant: grant, transport: transport(), authorize: {}, now: { .now }))
        XCTAssertNotNil(status.lastSync)
        XCTAssertTrue(try ChatSyncWriterFixture.writes(server.requests).isEmpty)
        let saved = try await storage.load(ownerID: fixture.owner)
        XCTAssertTrue(saved.threads.isEmpty)
    }

    private func execution(for prompt: NativeChatMessageRecord, id: String = UUID().uuidString) throws -> NativeChatExecutionRecord {
        try .init(executionID: id, userMessageID: prompt.id, startedAtMilliseconds: prompt.createdAtMilliseconds,
            providerKind: "fixture", providerID: "fixture-provider", modelID: "fixture/model:version", status: .running)
    }

    private func response(for run: NativeChatExecutionRecord, in threadID: UUID, revision: UInt64,
                          text: String) throws -> NativeChatResponseState {
        let receipt = try NativeChatMutationReceipt(mutationID: .init(sequence: revision),
            kind: .terminalExecution, threadID: threadID, resultingThreadRevision: revision, messageID: nil,
            executionID: run.executionID, payloadDigest: Data(repeating: 1, count: 32),
            committedGeneration: revision, digestSchemaVersion: .currentV4)
        return try .init(executionID: run.executionID, sequence: 1, content: text, isTruncated: false,
            lastMutationReceipt: receipt)
    }

    private func approvedTool(for run: NativeChatExecutionRecord, owner: LocalProfileID,
                              threadID: UUID) throws -> NativeChatToolRecord {
        let binding = try NativeChatToolReviewBinding(profileID: owner,
            libraryIdentity: .ordinaryRecovery(storageIdentitySHA256: Data(repeating: 2, count: 32), writerSessionID: UUID()),
            threadID: threadID, paneID: UUID(), selectionGeneration: 1, windowID: UUID(),
            projectGrantID: ProjectGrantID(), projectGrantRevision: 1, rootIdentitySHA256: Data(repeating: 3, count: 32),
            hostGrantID: "local-fixture", sessionEpoch: UUID())
        let review = try NativeChatToolReview(id: UUID(), executionID: run.executionID, callID: "fixture-review",
            binding: binding, action: .init(toolName: "createDirectory", relativePath: "synthetic"),
            approvalMode: "askForApproval", reason: .approvalMode,
            preparedAtMilliseconds: 3_100, expiresAtMilliseconds: 5_000)
        return try .init(executionID: run.executionID, callID: review.callID, sequence: 1,
            toolName: "createDirectory", relativePath: "synthetic", requestedAtMilliseconds: 3_100,
            outcome: .init(status: .completed, observedAtMilliseconds: 3_200), delivery: .delivered,
            review: review.resolving(disposition: .acceptedForThisAttempt, atMilliseconds: 3_150))
    }

    func testChatCommittedPushWithTruncatedResponseRecoversByReceiptOverLoopback() async throws {
        let server = try await SyncRecoveryLoopbackServer()
        defer { server.stop() }
        let grant = try grant(port: server.port, scope: .chatSync)
        let chatID = UUID().uuidString.lowercased(), messageID = UUID().uuidString.lowercased()
        let request = try NativeChatSyncPrepared([.init(entry: .message(.init(chatId: chatID,
            messageId: messageID, createdAt: 1_000, role: .user, text: "Synthetic loopback message",
            reasoningSummary: nil, citations: nil, toolSummaries: nil, attachments: nil)), expectedRevision: nil)])
        let outcome = NativeChatSyncOutcome(results: [.init(status: .applied, chatId: chatID,
            messageId: messageID, revision: nil, currentRevision: nil, code: nil)])
        let result = try JSONSerialization.jsonObject(with: JSONEncoder().encode(outcome))
        try server.setReceipt(operationID: request.operationId, result: result)
        let client = NativeChatSyncClient(grant: grant, transport: transport(), authorize: {}, now: { .now })
        do {
            _ = try await client.dispatch(request)
            XCTFail("A truncated response cannot acknowledge the committed push")
        } catch { XCTAssertEqual(error as? NativeIdentityError, .transportUnavailable) }
        let reopened = try JSONDecoder().decode(NativeChatSyncPrepared.self, from: JSONEncoder().encode(request))
        let recovered = try await client.receipt(reopened)
        XCTAssertEqual(recovered, outcome)
        assertRequests(server, path: "/api/native/v1/chat-sync", operationID: request.operationId, body: request.bytes)
    }

    func testVaultCommittedPushWithTruncatedResponseRecoversByReceiptOverLoopback() async throws {
        let server = try await SyncRecoveryLoopbackServer()
        defer { server.stop() }
        let grant = try grant(port: server.port, scope: .vaultSync)
        let handshake = NativeHostedHandshake(serverVersion: "0.19.14", protocolVersion: 1,
            minClientProtocol: 1, maxClientProtocol: 1, capabilities: ["vault-sync-v1"])
        let client = NativeVaultSyncClient(grant: grant, handshake: handshake,
            handshakeIssuer: grant.session.issuer, transport: transport())
        let text = "Synthetic loopback note"
        let request = try client.prepareBatch([.write(path: "shared/loopback.md", expectedRevision: nil, content: text)])
        let revision = NativeMemoryVaultPortability.digest(text)
        try server.setReceipt(operationID: request.id, result: [
            "results": [["index": 0, "status": "applied", "revision": revision]],
            "sourceOfTruth": "mac", "preferredResolution": "review_mac"
        ])
        do {
            _ = try await client.dispatch(request)
            XCTFail("A truncated response cannot acknowledge the committed push")
        } catch { XCTAssertEqual(error as? NativeIdentityError, .transportUnavailable) }
        let reopened = try JSONDecoder().decode(NativeVaultSyncPreparedOperation.self, from: JSONEncoder().encode(request))
        guard case .batch(let recovered)? = try await client.receipt(for: reopened) else {
            return XCTFail("The committed batch must be recovered by receipt")
        }
        XCTAssertEqual(recovered.results.count, 1)
        XCTAssertEqual(recovered.results.first?.revision, revision)
        assertRequests(server, path: "/api/native/v1/vault-sync", operationID: request.id, body: request.body)
    }

    private func transport() -> CookieFreeNativeHTTPTransport {
        CookieFreeNativeHTTPTransport(requestTimeout: 3, resourceTimeout: 5)
    }

    private func grant(port: UInt16, scope: NativeHostedConsentScope) throws -> NativeSessionGrant {
        let issuer = try NativeIssuer("http://127.0.0.1:\(port)")
        let session = try NativeSession(issuer: issuer, sessionId: UUID(),
            account: NativeAccount(ownerId: "synthetic-loopback-owner", displayName: "Synthetic fixture",
                email: "fixture@example.invalid"), expiresAt: .now + 600,
            capabilities: NativeCapability.allCases, consentScope: scope)
        return try .init(session: session, accessToken: NativeAccessToken("fna1_" + String(repeating: "s", count: 43)))
    }

    private func assertRequests(_ server: SyncRecoveryLoopbackServer, path: String,
                                operationID: String, body: Data, file: StaticString = #filePath, line: UInt = #line) {
        let requests = server.requests
        XCTAssertEqual(requests.map(\.method), ["POST", "GET"], file: file, line: line)
        XCTAssertEqual(requests.first?.target, path, file: file, line: line)
        XCTAssertEqual(requests.first?.body, body, file: file, line: line)
        guard let target = requests.last?.target,
              let url = URLComponents(string: "http://127.0.0.1" + target) else {
            return XCTFail("Missing receipt request", file: file, line: line)
        }
        XCTAssertEqual(url.path, path, file: file, line: line)
        XCTAssertEqual(url.queryItems, [.init(name: "operationId", value: operationID)], file: file, line: line)
        XCTAssertEqual(requests.last?.body, Data(), file: file, line: line)
    }
}

private struct NeverDispatchRuntime: NativeChatRuntime {
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        XCTFail("The temporary pane must not dispatch a request")
        return AsyncThrowingStream { $0.finish() }
    }

    func cancel(requestID: String) async {}
}

private struct ChatSyncWriterFixture {
    let root: URL
    let owner = LocalProfileID()

    init() throws {
        root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-chat-sync-writer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
    }

    func clean() { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }

    private struct Batch: Decodable { let changes: [NativeChatSyncWrite] }
    private struct Snapshot: Encodable {
        let snapshotId = UUID()
        let capturedAt = 1_000
        let expiresAt = 901_000
        let entries: [NativeChatSyncEntry]
        let hasMore = false
        let cursor = "f4a068e9-2a86-4e44-bc83-4ef9bb2a7963:0"
    }

    static func respond(_ request: SyncRecoveryLoopbackServer.Request) throws -> Data {
        try respond(request, rows: [])
    }

    static func respond(_ request: SyncRecoveryLoopbackServer.Request, rows: [NativeChatSyncEntry]) throws -> Data {
        guard request.target.hasPrefix("/api/native/v1/chat-sync") else {
            throw NativeChatSyncError.invalidResponse
        }
        if request.method == "GET", request.target.hasSuffix("?snapshot=1") {
            return try JSONEncoder().encode(Snapshot(entries: rows))
        }
        guard request.method == "POST" else { throw NativeChatSyncError.invalidResponse }
        let batch = try JSONDecoder().decode(Batch.self, from: request.body)
        let results = try batch.changes.map { change -> NativeChatSyncOutcome.Result in
            switch change.entry {
            case .chat(let chat):
                return .init(status: .applied, chatId: chat.chatId, messageId: nil,
                    revision: String(repeating: "1", count: 64), currentRevision: nil, code: nil)
            case .message(let message):
                return .init(status: .applied, chatId: message.chatId, messageId: message.messageId,
                    revision: nil, currentRevision: nil, code: nil)
            default:
                throw NativeChatSyncError.invalidResponse
            }
        }
        return try JSONEncoder().encode(NativeChatSyncOutcome(results: results))
    }

    static func writes(_ requests: [SyncRecoveryLoopbackServer.Request]) throws -> [NativeChatSyncWrite] {
        try requests.filter { $0.method == "POST" }.flatMap {
            try JSONDecoder().decode(Batch.self, from: $0.body).changes
        }
    }
}

/// Adapted from the repository's AdmissionLoopbackServer. The listener accepts
/// only 127.0.0.1, caps input, and retains request bodies/targets without headers.
private final class SyncRecoveryLoopbackServer: @unchecked Sendable {
    struct Request { let method: String; let target: String; let body: Data }
    private let listener: NWListener
    private let respond: (@Sendable (Request) throws -> Data)?
    private let lock = NSLock()
    private var accepted: [NWConnection] = []
    private var captured: [Request] = []
    private var receipt = Data()
    private(set) var port: UInt16 = 0
    var requests: [Request] { lock.withLock { captured } }

    init(respond: (@Sendable (Request) throws -> Data)? = nil) async throws {
        self.respond = respond
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = SyncRecoveryLoopbackReady()
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.finish(true) }
            if case .failed = state { ready.finish(false) }
        }
        let queue = DispatchQueue(label: "fusion.tests.sync-recovery-loopback")
        listener.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 3) { ready.finish(false) }
        guard await ready.wait(), let port = listener.port?.rawValue else {
            listener.cancel()
            throw NativeIdentityError.transportUnavailable
        }
        self.port = port
    }

    func setReceipt(operationID: String, result: Any) throws {
        let data = try JSONSerialization.data(withJSONObject: ["operationId": operationID,
            "status": "completed", "httpStatus": 200, "result": result])
        lock.withLock { receipt = data }
    }

    func stop() {
        listener.cancel()
        let connections = lock.withLock { accepted }
        connections.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { accepted.append(connection) }
        connection.start(queue: DispatchQueue(label: "fusion.tests.sync-recovery-connection"))
        read(connection, accumulated: Data())
    }

    private func read(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] chunk, _, complete, error in
            guard let self else { connection.cancel(); return }
            var bytes = accumulated
            if let chunk { bytes.append(chunk) }
            guard bytes.count <= 65_536, error == nil else { connection.cancel(); return }
            guard let end = bytes.range(of: Data("\r\n\r\n".utf8)) else {
                if complete { connection.cancel() } else { self.read(connection, accumulated: bytes) }
                return
            }
            let head = String(decoding: bytes[..<end.lowerBound], as: UTF8.self)
            let lines = head.components(separatedBy: "\r\n")
            let length = lines.first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            guard length >= 0, length <= 32_768 else { connection.cancel(); return }
            guard bytes.count - end.upperBound >= length else {
                if complete { connection.cancel() } else { self.read(connection, accumulated: bytes) }
                return
            }
            let parts = (lines.first ?? "").split(separator: " ")
            guard parts.count == 3 else { connection.cancel(); return }
            let request = Request(method: String(parts[0]), target: String(parts[1]),
                body: Data(bytes[end.upperBound..<(end.upperBound + length)]))
            let (count, receipt) = self.lock.withLock {
                self.captured.append(request)
                return (self.captured.count, self.receipt)
            }
            let reply: Data
            if let respond = self.respond {
                do {
                    reply = Self.success(try respond(request))
                } catch {
                    connection.cancel()
                    return
                }
            } else if count == 1 {
                // Send success headers but terminate before the declared body.
                reply = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 100\r\nConnection: close\r\n\r\n{".utf8)
            } else {
                reply = Self.success(receipt)
            }
            connection.send(content: reply, completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private static func success(_ data: Data) -> Data {
        Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n".utf8) + data
    }
}

private final class SyncRecoveryLoopbackReady: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Bool?
    private var waiter: CheckedContinuation<Bool, Never>?
    func finish(_ value: Bool) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        result = value
        let waiter = self.waiter; self.waiter = nil
        lock.unlock()
        waiter?.resume(returning: value)
    }
    func wait() async -> Bool {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let result { lock.unlock(); continuation.resume(returning: result); return }
            waiter = continuation
            lock.unlock()
        }
    }
}

extension NativeSyncLoopbackRecoveryTests {
    func testEnrolledLibraryReopensAndSyncsWithOneUnreadableHead() async throws {
        let fixture = try ChatSyncWriterFixture()
        defer { fixture.clean() }
        let source = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        let broken = try await source.create(metadata: .init(ownerID: fixture.owner,
            title: "Damaged chat head", createdAtMilliseconds: 1_000)).metadata.id
        let healthy = try await source.create(metadata: .init(ownerID: fixture.owner,
            title: "Readable chat head", createdAtMilliseconds: 1_000)).metadata.id

        let server = try await SyncRecoveryLoopbackServer(respond: ChatSyncWriterFixture.respond)
        defer { server.stop() }
        let grant = try grant(port: server.port, scope: .chatSync)
        let binding = NativeChatSyncCoordinator.Binding(key: grant.session.key, profile: fixture.owner)
        let enrolled = NativeChatSyncCoordinator(storage:
            NativeChatFolderThreadStorage(rootURL: fixture.root, owner: fixture.owner))
        _ = try await enrolled.setEnabled(true, binding: binding, authorize: {})
        let badHead = fixture.root.appendingPathComponent("chats-v2/\(broken.uuidString)/meta.json")
        let badBytes = Data("unreadable chat head".utf8)
        try badBytes.write(to: badHead)

        let reopened = NativeChatFolderThreadStorage(rootURL: fixture.root, owner: fixture.owner)
        let presentation = try await reopened.load(ownerID: fixture.owner)
        XCTAssertEqual(presentation.threads.map(\.id), [healthy])
        let coordinator = NativeChatSyncCoordinator(storage: reopened)
        let wrongOwner = NativeChatSyncCoordinator.Binding(key: grant.session.key, profile: LocalProfileID())
        let client = NativeChatSyncClient(grant: grant, transport: transport(), authorize: {}, now: { .now })
        do {
            _ = try await coordinator.synchronize(binding: wrongOwner, client: client)
            XCTFail("A different profile cannot sync this library")
        } catch NativeChatSyncError.wrongAccount {
            XCTAssertTrue(server.requests.isEmpty)
        }
        let status = try await coordinator.synchronize(binding: binding, client: client)
        XCTAssertEqual(status.skipped, [broken: "Chat \(broken.uuidString.lowercased())"])
        let writes = try ChatSyncWriterFixture.writes(server.requests)
        XCTAssertEqual(writes.compactMap { $0.entry?.chatID }, [healthy.uuidString.lowercased()])
        XCTAssertEqual(try Data(contentsOf: badHead), badBytes)
    }

    func testUnreadableChatIsKeptWhileHealthyChatsSyncAndRemoteRemovalCatchesUp() async throws {
        let fixture = try ChatSyncWriterFixture()
        defer { fixture.clean() }

        let local = NativeChatFolderStore(rootURL: fixture.root, ownerID: fixture.owner)
        func create(_ title: String) async throws -> UUID {
            let prompt = try NativeChatMessageRecord(id: UUID(), role: .user, content: "Synthetic question",
                createdAtMilliseconds: 1_000)
            return try await local.create(metadata: .init(ownerID: fixture.owner, title: title,
                createdAtMilliseconds: 1_000), initialRecords: [
                    .init(messages: [prompt], updatedAtMilliseconds: 1_000)
                ]).metadata.id
        }
        let broken = try await create("Unreadable trail notes")
        let healthy = try await create("Healthy local chat")
        let downloaded = UUID()
        let revision = String(repeating: "3", count: 64)
        let cursor = "f4a068e9-2a86-4e44-bc83-4ef9bb2a7963:2"
        let deletedAt = Int64(Date.now.timeIntervalSince1970 * 1_000)
        let snapshot = SkipSnapshot(entries: [
            .tombstone(.init(chatId: broken.uuidString.lowercased(), revision: revision, deletedAt: deletedAt)),
            .chat(.init(chatId: downloaded.uuidString.lowercased(), revision: revision,
                title: "Healthy remote chat", createdAt: 1_000, updatedAt: 1_000,
                pinned: false, archived: false, summary: nil))
        ], cursor: cursor)

        let server = try await SyncRecoveryLoopbackServer { request in
            if request.method == "GET" {
                if request.target.hasSuffix("?snapshot=1") { return try JSONEncoder().encode(snapshot) }
                if URLComponents(string: "http://127.0.0.1" + request.target)?.queryItems?
                    .contains(where: { $0.name == "cursor" && $0.value == cursor }) == true {
                    return try JSONSerialization.data(withJSONObject: ["cursor": cursor, "hasMore": false, "changes": []])
                }
            }
            return try ChatSyncWriterFixture.respond(request)
        }
        defer { server.stop() }

        let grant = try grant(port: server.port, scope: .chatSync)
        let binding = NativeChatSyncCoordinator.Binding(key: grant.session.key, profile: fixture.owner)
        let client = NativeChatSyncClient(grant: grant, transport: transport(), authorize: {}, now: { .now })
        let storage = NativeChatFolderThreadStorage(rootURL: fixture.root, owner: fixture.owner)
        _ = try await storage.load(ownerID: fixture.owner)
        let coordinator = NativeChatSyncCoordinator(storage: storage)
        _ = try await coordinator.setEnabled(true, binding: binding, authorize: {})

        let active = fixture.root.appendingPathComponent("chats-v2/\(broken.uuidString)")
        let log = active.appendingPathComponent("messages.jsonl")
        let metadata = active.appendingPathComponent("meta.json")
        let saved = try Data(contentsOf: log)
        let savedMetadata = try Data(contentsOf: metadata)
        var unreadable = saved
        unreadable[0] = 0x21
        unreadable.append(Data("unfinished suffix".utf8))
        try unreadable.write(to: log)

        let status = try await coordinator.synchronize(binding: binding, client: client)
        XCTAssertNotNil(status.lastSync)
        XCTAssertEqual(status.skipped, [broken: "Unreadable trail notes"])
        XCTAssertEqual(status.skippedReasons[broken], .unreadableLocal)
        let copied = await NativeChatSyncDriver.copyDetails(skippedReasons: status.skippedReasons, appBuild: "78C2")
        XCTAssertEqual(copied, "Fusion chat sync\nApp build: 78C2\nSkipped chats:\n\(broken.uuidString.lowercased()): unreadable-local")
        XCTAssertFalse(copied.contains("Unreadable trail notes"))
        XCTAssertFalse(copied.contains(fixture.root.path))
        let notice = await NativeChatSyncDriver.skippedNotice(status.skipped)
        XCTAssertEqual(notice, "1 chat could not sync: Unreadable trail notes. It was kept on this Mac.")
        let downloadedChat = try await storage.syncSnapshot(threadID: downloaded)
        XCTAssertEqual(downloadedChat.chat.title, "Healthy remote chat")
        let writes = try ChatSyncWriterFixture.writes(server.requests)
        XCTAssertTrue(writes.contains { $0.entry?.chatID == healthy.uuidString.lowercased() })
        XCTAssertFalse(writes.contains { ($0.entry?.chatID ?? $0.chatId) == broken.uuidString.lowercased() })
        XCTAssertTrue(status.trashed.isEmpty)
        XCTAssertEqual(try Data(contentsOf: log), unreadable)
        XCTAssertEqual(try Data(contentsOf: metadata), savedMetadata)

        let restarted = NativeChatSyncCoordinator(storage: storage)
        let persisted = try await restarted.status(for: binding)
        XCTAssertEqual(persisted.skipped, status.skipped)
        XCTAssertEqual(persisted.skippedReasons[broken], .unreadableLocal)
        let journalPath = fixture.root.appendingPathComponent("chat-sync-v1.json")
        let currentJournal = try Data(contentsOf: journalPath)
        var legacyJournal = try XCTUnwrap(JSONSerialization.jsonObject(with: currentJournal) as? [String: Any])
        legacyJournal.removeValue(forKey: "skippedReasons")
        try JSONSerialization.data(withJSONObject: legacyJournal).write(to: journalPath)
        let legacyStatus = try await NativeChatSyncCoordinator(storage: storage).status(for: binding)
        XCTAssertEqual(legacyStatus.skippedReasons[broken], .legacyUnknown)
        try currentJournal.write(to: journalPath)
        try saved.write(to: log)
        let caughtUp = try await restarted.synchronize(binding: binding, client: client)
        XCTAssertTrue(caughtUp.skipped.isEmpty)
        XCTAssertEqual(caughtUp.trashed.map(\.chatId), [broken])
        XCTAssertFalse(FileManager.default.fileExists(atPath: active.path))
        let recovered = fixture.root.appendingPathComponent("chats-v2/.sync-trash/\(broken.uuidString)/messages.jsonl")
        XCTAssertEqual(try Data(contentsOf: recovered), saved)
        let repeated = try await restarted.synchronize(binding: binding, client: client)
        XCTAssertEqual(repeated.trashed, caughtUp.trashed)
        XCTAssertEqual(server.requests.filter { $0.target.hasSuffix("?snapshot=1") }.count, 2)
    }

    private struct SkipSnapshot: Encodable {
        let snapshotId = UUID()
        let capturedAt = 1_000
        let expiresAt = 901_000
        let entries: [NativeChatSyncEntry]
        let hasMore = false
        let cursor: String
    }
}
