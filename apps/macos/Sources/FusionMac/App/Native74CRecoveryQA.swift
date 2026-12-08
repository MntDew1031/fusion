#if FUSION_RECOVERY_74C_QA_PROFILE && (!FUSION_QA_PROFILE || !FUSION_CHATSTORE_69E_QA_PROFILE || FUSION_RELEASE_BUILD || !DEBUG)
#error("Recovery74C requires the separate debug Chatstore69E QA composition; never a release build.")
#endif
#if FUSION_RECOVERY_74C_QA_PROFILE
import AppKit
import CryptoKit
import Darwin
import Foundation
import FusionCore
import Network

/// Compile-only app-owned adaptation of Native74BAttendedRecoveryTests.
/// Uses production lane implementations with synthetic loopback/runtime/grants.
/// It does not represent operations created through the visible workspace UI.
@MainActor
final class Native74CRecoveryQA {
    private enum Failure: Error { case unsafeRoot, timeout(String), runtimeStopped }
    private struct Seed: Codable { let profile: LocalProfileID; let chat: UUID; let request: String; let syncChat: UUID }
    private static var instance: Native74CRecoveryQA?
    private var cleanups: [@MainActor () async throws -> Void] = []
    private let launchID = UUID().uuidString.lowercased()
    private var terminationToken: NSObjectProtocol?
    private var task: Task<Void, Never>?

    static func start() {
        guard instance == nil else { return }
        let driver = Native74CRecoveryQA()
        instance = driver
        driver.task = Task { await driver.run() }
    }
    private func root() throws -> URL {
        let base = NativeQAProfile.configuration.root
        let root = base.appendingPathComponent("recovery74c", isDirectory: true)
        var info = stat()
        if lstat(root.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
                  info.st_mode & 0o7777 == 0o700,
                  root.resolvingSymlinksInPath().path == root.path else { throw Failure.unsafeRoot }
        } else if errno != ENOENT { throw Failure.unsafeRoot }
        return root
    }
    private func addCleanup(_ action: @escaping @MainActor () async throws -> Void) { cleanups.append(action) }
    private func cleanup() async throws {
        var firstError: Error?
        for action in cleanups.reversed() {
            do { try await action() } catch { if firstError == nil { firstError = error } }
        }
        cleanups = []
        if let firstError { throw firstError }
    }
    private func run() async {
        let evidenceRoot = NativeQAProfile.configuration.root
        do {
            let root = try root()
            let isRelaunch = FileManager.default.fileExists(atPath: root.path)
            let identity: [String: Any] = ["launchID": launchID, "pid": ProcessInfo.processInfo.processIdentifier,
                "bundleIdentifier": Bundle.main.bundleIdentifier ?? "", "bundlePath": Bundle.main.bundlePath,
                "executableSHA256": SHA256.hash(data: try Data(contentsOf: try unwrap(Bundle.main.executableURL))).map { String(format: "%02x", $0) }.joined(),
                "phase": isRelaunch ? "relaunch-readback" : "six-lane-driver", "time": Date().timeIntervalSince1970]
            try save(identity, "SLEEP-APP-LAUNCH-" + launchID + ".json", root: evidenceRoot)
            let terminationURL = evidenceRoot.appendingPathComponent("SLEEP-APP-TERMINATED-" + launchID + ".json")
            let recordedLaunchID = launchID
            terminationToken = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
                let record: [String: Any] = ["launchID": recordedLaunchID, "pid": ProcessInfo.processInfo.processIdentifier,
                    "notification": "NSApplication.willTerminate", "time": Date().timeIntervalSince1970]
                if let bytes = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) {
                    try? bytes.write(to: terminationURL, options: .atomic)
                }
            }
            if isRelaunch {
                try await readback()
            } else {
                try await runSixLanes()
                try await cleanup()
                try save(["status": "PASS", "launchID": launchID, "pid": ProcessInfo.processInfo.processIdentifier,
                    "cleanupSettled": true, "appIdentity": identity,
                    "time": Date().timeIntervalSince1970], "SLEEP-COMPLETED.json", root: root)
            }
            try save(["status": "PASS", "launchID": launchID, "phase": isRelaunch ? "relaunch-readback" : "six-lane-driver",
                "pid": ProcessInfo.processInfo.processIdentifier, "time": Date().timeIntervalSince1970],
                "SLEEP-APP-RESULT-" + launchID + ".json", root: evidenceRoot)
        } catch {
            let original = String(describing: error)
            var cleanupError = ""
            do { try await cleanup() } catch { cleanupError = String(describing: error) }
            try? save(["status": "FAIL", "launchID": launchID, "error": original, "cleanupError": cleanupError,
                "pid": ProcessInfo.processInfo.processIdentifier, "time": Date().timeIntervalSince1970],
                "SLEEP-APP-RESULT-" + launchID + ".json", root: evidenceRoot)
        }
    }
    private func wait(_ label: String, seconds: Double = 15, _ predicate: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !(try await predicate()) {
            guard Date() < deadline else { throw Failure.timeout(label) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
    private func save(_ object: [String: Any], _ name: String, root: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: root.appendingPathComponent(name), options: .atomic)
        let fd = open(root.appendingPathComponent(name).path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw Failure.unsafeRoot }; defer { close(fd) }; guard fsync(fd) == 0 else { throw Failure.unsafeRoot }
    }

    func runSixLanes() async throws {
        let root = try root()
        let replay = ProcessInfo.processInfo.environment["FUSION_74C_REPLAY"] == "1"
        let evidenceKind = replay ? "loopback-replay-no-hardware" : "attended-hardware"
        guard !FileManager.default.fileExists(atPath: root.path) else { throw Failure.unsafeRoot }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try save(["stage": "listener-start", "time": Date().timeIntervalSince1970], "SLEEP-STAGE.json", root: root)
        let server = try await Sleep74CServer(root: root)
        defer { server.release(); server.releaseChat(); server.stop() }
        let observer = Sleep74CObserver(root: root)
        defer { observer.stop() }
        let profile = LocalProfileID()
        let chatRoot = root.appendingPathComponent("chat")
        let library = NativeChatLibraryService(ownerID: profile, profile: Sleep74CProfile(profile),
            storage: NativeChatFolderThreadStorage(rootURL: chatRoot, owner: profile))
        try save(["stage": "library-load", "time": Date().timeIntervalSince1970], "SLEEP-STAGE.json", root: root)
        await library.load()
        try save(["stage": "create-thread", "time": Date().timeIntervalSince1970], "SLEEP-STAGE.json", root: root)
        let thread = try await library.createThread()
        let runtime = Sleep74CRuntime(url: server.url.appendingPathComponent("chat"), root: root)
        let paneID = UUID()
        let provider = NativeLocalModelProvider(kind: .custom, providerId: "sleep74c-loopback",
            modelId: "synthetic-only", baseUrl: server.url.absoluteString + "/v1")
        let pane = NativeChatPaneStore(paneID: paneID, runtime: runtime, provider: provider, library: library)
        addCleanup {
            server.release(); server.releaseChat()
            let retiring = await pane.retire()
            let settled = await Sleep74CCleanup.wait(retiring)
            try requireTrue(settled, "Synthetic pane cleanup did not settle within 15 seconds")
        }
        try save(["stage": "pane-select", "time": Date().timeIntervalSince1970], "SLEEP-STAGE.json", root: root)
        pane.select(threadID: thread.id); pane.draft = "74C synthetic sleep prompt"
        try await wait("pane ready") { pane.canSend }
        try save(["stage": "pane-send", "time": Date().timeIntervalSince1970], "SLEEP-STAGE.json", root: root)
        try requireTrue(pane.send())
        do {
            try await wait("chat HTTP partial") {
                if pane.state == .failed { throw Failure.runtimeStopped }
                return pane.streamingResponse == "74C before sleep"
            }
        } catch {
            try save(["stage": "chat-partial-failed", "time": Date().timeIntervalSince1970,
                "runtimeRequests": await runtime.count(), "paneState": String(describing: pane.state)], "SLEEP-STAGE.json", root: root)
            throw error
        }
        try save(["stage": "chat-partial-received", "time": Date().timeIntervalSince1970], "SLEEP-STAGE.json", root: root)
        let capturedRequest = await runtime.firstRequest()
        let request = try unwrap(capturedRequest)
        let owner = NativeChatRunOwner(paneID: paneID, threadID: thread.id,
            selectionGeneration: pane.selectionGeneration, requestID: request.requestID)
        let call = NativeWorkspaceToolCall(callID: UUID().uuidString.lowercased(), grantID: UUID().uuidString.lowercased(),
            toolName: "listDirectory", arguments: .init(path: "."))
        let bridge = NativeChatToolHistoryCapture.bridge(library: library, owner: owner)
        try await bridge.begin(call)
        let transport = CookieFreeNativeHTTPTransport(requestTimeout: 1200, resourceTimeout: 1200)
        let toolTask = Task {
            var req = URLRequest(url: server.url.appendingPathComponent("tool")); req.httpMethod = "POST"
            req.httpBody = Data(call.callID.utf8)
            let response = try await transport.send(req, maximumResponseBytes: 4096)
            guard response.statusCode == 200 else { throw NativeIdentityError.transportUnavailable }
            try await bridge.commit(call, .init(success: true, output: "[]"), false)
            try await bridge.resolve(call.callID, .delivered)
        }

        // Production coordinator writes its own journal before this server holds POST.
        let syncRoot = root.appendingPathComponent("sync-chat")
        let storage = NativeChatFolderThreadStorage(rootURL: syncRoot, owner: profile)
        let syncChat = UUID(), baseline = UUID(), local = UUID()
        let initial = NativeHostedChatSyncChat(chatId: syncChat.uuidString.lowercased(), revision: String(repeating: "1", count: 64),
            title: "74C sync", createdAt: 1000, updatedAt: 2000, pinned: false, archived: false, summary: nil)
        let baseMessage = NativeHostedChatSyncMessage(chatId: syncChat.uuidString.lowercased(), messageId: baseline.uuidString.lowercased(),
            createdAt: 1000, role: .user, text: "baseline", reasoningSummary: nil, citations: nil, toolSummaries: nil, attachments: nil)
        try server.setChatEntries([.chat(initial), .message(baseMessage)])
        _ = try await storage.mergeSyncSnapshot(.init(chat: .init(chatId: syncChat, revision: 1, title: "74C sync",
            createdAt: 1000, updatedAt: 2000, pinned: false, archived: false), messages: [
                .init(chatId: syncChat, messageId: baseline, createdAt: 1000, role: .user, text: "baseline"),
                .init(chatId: syncChat, messageId: local, createdAt: 2000, role: .user, text: "74C pending chat write")
            ]), expectedLocalRevision: nil)
        let issuer = try NativeIssuer(server.url.absoluteString)
        func grant(_ scope: NativeHostedConsentScope) throws -> NativeSessionGrant {
            try .init(session: NativeSession(issuer: issuer, sessionId: UUID(),
                account: NativeAccount(ownerId: "sleep74c-synthetic", displayName: "Sleep fixture", email: "fixture@example.invalid"),
                expiresAt: .now + 3600, capabilities: NativeCapability.allCases, consentScope: scope),
                accessToken: NativeAccessToken("fna1_" + String(repeating: "s", count: 43)))
        }
        let chatBinding = NativeChatSyncCoordinator.Binding(key: .init(issuer: issuer, ownerId: "sleep74c-synthetic"), profile: profile)
        let chatClient = NativeChatSyncClient(grant: try grant(.chatSync), transport: transport, authorize: {}, now: { .now })
        let chatCoordinator = NativeChatSyncCoordinator(storage: storage)
        _ = try await chatCoordinator.setEnabled(true, binding: chatBinding, authorize: {})
        let chatTask = Task { try await chatCoordinator.synchronize(binding: chatBinding, client: chatClient) }
        let vaultRoot = root.appendingPathComponent("vault")
        try FileManager.default.createDirectory(at: vaultRoot, withIntermediateDirectories: false)
        let vault = try NativeMemoryVault(url: vaultRoot, importWitnessDirectory: root.appendingPathComponent("vault-witness"))
        let note = try await vault.save("shared/sleep.md", text: "74C pending vault write", expectedHash: nil)
        let vaultBinding = NativeVaultSyncJournal.Binding(issuer: issuer.rawValue, owner: "sleep74c-synthetic", vaultID: UUID().uuidString)
        let journalRoot = root.appendingPathComponent("vault-journal")
        let journal = try NativeVaultSyncJournalStore(binding: vaultBinding, rootURL: journalRoot)
        let vaultClient = NativeVaultSyncClient(grant: try grant(.vaultSync), handshake: .init(serverVersion: "0.19.14",
            protocolVersion: 1, minClientProtocol: 1, maxClientProtocol: 1, capabilities: ["vault-sync-v1"]),
            handshakeIssuer: issuer, transport: transport)
        let publication = NativeMemoryVault.ImportPublication(lease: .init(), deadline: .distantFuture, now: { .now })
        let vaultCoordinator = try NativeVaultSyncCoordinator(binding: vaultBinding, store: journal)
        let vaultTask = Task { try await vaultCoordinator.synchronize(client: vaultClient, vault: vault, publication: publication, check: {}) }
        addCleanup {
            server.release(); server.releaseChat()
            _ = await toolTask.result; _ = await chatTask.result; _ = await vaultTask.result
        }

        let git = try Sleep74CGit(root: root.appendingPathComponent("git"))
        try await git.initialize()
        try await git.stage("74C exact staged bytes\n")
        let gitGate = Sleep74CGate(root: root)
        defer { gitGate.release() }
        let operation = try await git.operation(message: "74C synthetic sleep commit", hooks: .init(checkpoint: { phase in
            if case .publishing = phase { gitGate.hold() }
        }))
        let gitTask = Task { await operation.result() }
        addCleanup { gitGate.release(); _ = await gitTask.value; await git.close() }
        let helper = try BundledNativeHelperLocator.locateChatstoreQATerminal()
        let terminalRoot = root.appendingPathComponent("terminal")
        try FileManager.default.createDirectory(at: terminalRoot, withIntermediateDirectories: false)
        let terminal = try await NativeTerminalSession.launch(helper: helper, directory: terminalRoot, identity: .init(),
            homeRoot: root.appendingPathComponent("terminal-homes"))
        addCleanup {
            try? Data().write(to: terminalRoot.appendingPathComponent("release"))
            try? await terminal.write(Data("exit\n".utf8), identity: terminal.identity)
            let deadline = Date().addingTimeInterval(15)
            while await terminal.snapshot().state != .exited && Date() < deadline {
                if let batch = try? await terminal.peekOutput(identity: terminal.identity) {
                    try? await terminal.acknowledgeOutput(identity: terminal.identity, sequence: batch.sequence)
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            let state = await terminal.snapshot().state
            try requireEqual(state, .exited, "Retain owned fixture if cooperative terminal shutdown did not settle")
        }
        let command = "stty -echo; printf 'start\\n' >> starts; i=0; while [ ! -f release ]; do i=$((i+1)); printf '%s\\n' $i >> ticks; printf 'TICK:%s\\n' $i; sleep 1; done; printf 'SLEEP_TERMINAL_DONE\\n'; exit\n"
        var terminalBytes = Data()
        var terminalSequences: [UInt64] = []
        func readTerminal() async throws {
            while let batch = try await terminal.peekOutput(identity: terminal.identity) {
                terminalBytes.append(batch.bytes)
                terminalSequences.append(batch.sequence)
                try await terminal.acknowledgeOutput(identity: terminal.identity, sequence: batch.sequence)
            }
        }
        do {
            try await wait("terminal running") { await terminal.snapshot().state == .running }
            try await terminal.write(Data(command.utf8), identity: terminal.identity)
            try await wait("all six lanes pending") {
                try await readTerminal()
                return server.pendingCount == 4 && gitGate.entered &&
                    FileManager.default.fileExists(atPath: terminalRoot.appendingPathComponent("ticks").path)
            }
            let journalBefore = try await journal.load()
            let tracked = try unwrap(journalBefore?.journal.tracked)
            let chatJournal = try Data(contentsOf: syncRoot.appendingPathComponent("chat-sync-v1.json"))
            let chatObject = try unwrap(JSONSerialization.jsonObject(with: chatJournal) as? [String: Any])
            try requireNotNil(chatObject["pending"] as? [String: Any])
            try await wait("durable chat partial") {
                let disk = try await NativeChatFolderStore(rootURL: chatRoot, ownerID: profile).snapshot(threadID: thread.id)
                return try NativeChatFolderThreadStorage.project(disk.metadata, disk.page.records).responseStates.last?.content == "74C before sleep"
            }
            try JSONEncoder().encode(Seed(profile: profile, chat: thread.id, request: request.requestID, syncChat: syncChat))
                .write(to: root.appendingPathComponent("SLEEP-SEED.json"), options: .atomic)
            try requireNil(library.thread(id: thread.id)?.toolHistory?.records.first?.outcome)
            observer.arm()
            let terminalBefore = try String(contentsOf: terminalRoot.appendingPathComponent("ticks"), encoding: .utf8)
            try save(["status": replay ? "READY_FOR_LOOPBACK_REPLAY" : "READY_FOR_REAL_LID_CLOSE", "evidenceKind": evidenceKind, "pid": ProcessInfo.processInfo.processIdentifier,
                "threadID": thread.id.uuidString, "executionID": request.requestID, "toolCallID": call.callID,
                "gitOperationID": operation.operationID.uuidString, "gitRepository": git.git.repo.path,
                "terminalSessionID": terminal.identity.session.uuidString, "terminalSequences": terminalSequences,
                "terminalTicks": terminalBefore,
                "vaultOperationID": tracked.request.id, "chatJournal": chatObject,
                "loopback": server.audit(), "time": Date().timeIntervalSince1970,
                "limits": "Disposable QA app-owned driver; synthetic runtime/tool; no workspace UI ownership, installed app, sign-in, live provider or SSH"], "SLEEP-BEFORE.json", root: root)
            if replay {
                print("74C LOOPBACK REPLAY ONLY: no hardware sleep is claimed.")
                try save(["evidenceKind": evidenceKind, "hardwareObservationBypassed": true,
                    "reason": "Explicit FUSION_74C_REPLAY=1 on a new disposable root"], "SLEEP-REPLAY.json", root: root)
            } else {
                print("74C READY: \(root.path). Close lid, wait, reopen; parent must create SLEEP-RELEASE only after actual wake.")
                try await wait("real sleep and wake plus attended release", seconds: 1200) {
                    observer.slept && observer.woke && FileManager.default.fileExists(atPath: root.appendingPathComponent("SLEEP-RELEASE").path)
                }
            }
            // Preserve wake-before-release state before any held effect can finish.
            try save(["evidenceKind": evidenceKind, "loopback": server.audit(), "sleepEvents": observer.events, "gitPending": !operation.isSettled,
                "chatRunning": pane.isRunning, "chatJournalUnchanged": try Data(contentsOf: syncRoot.appendingPathComponent("chat-sync-v1.json")) == chatJournal], replay ? "SLEEP-REPLAY-HELD.json" : "SLEEP-WAKE-HELD.json", root: root)
            try requireEqual(try Data(contentsOf: syncRoot.appendingPathComponent("chat-sync-v1.json")), chatJournal)
            try requireEqual(server.pendingCount, 4); try requireFalse(operation.isSettled); try requireTrue(pane.isRunning)
            server.release(); gitGate.release()
            try Data().write(to: terminalRoot.appendingPathComponent("release"))
            try await toolTask.value
            server.releaseChat()
            try await wait("chat completion") { !pane.isRunning }
            await pane.drain().value
            try await wait("durable completed chat") { await library.drain(threadID: thread.id) }
            // A server commit with a lost response must recover by receipt, not a second POST.
            var chatPushFailed = false
            do { _ = try await chatTask.value } catch { chatPushFailed = true }
            try requireTrue(chatPushFailed, "Truncated POST unexpectedly succeeded")
            _ = try await vaultTask.value
            _ = try await NativeChatSyncCoordinator(storage: storage).synchronize(binding: chatBinding, client: chatClient)
            let reopenedVault = try NativeVaultSyncCoordinator(binding: vaultBinding,
                store: NativeVaultSyncJournalStore(binding: vaultBinding, rootURL: journalRoot))
            let vaultResult = try await reopenedVault.synchronize(client: vaultClient, vault: vault, publication: publication, check: {})
            try requireFalse(vaultResult.offline); try requireTrue(vaultResult.recoveredOperation)
            let journalAfter = try await journal.load()
            try requireNil(journalAfter?.journal.tracked)
            let syncedChat = try await storage.syncSnapshot(threadID: syncChat)
            try requireEqual(syncedChat.messages.map(\.text), ["baseline", "74C pending chat write"])
            let noteAfter = try await vault.read("shared/sleep.md"); try requireEqual(noteAfter.text, note.text)
            let gitResult = await gitTask.value
            try requireNil(gitResult.failure); try requireNotNil(gitResult.commitHash); try requireTrue(gitResult.isSettled)
            let gitBytes = try await git.command(["show", "HEAD:file.txt"])
            try requireEqual(gitBytes, Data("74C exact staged bytes\n".utf8))
            let commits = try await git.command(["rev-list", "--count", "HEAD"]); try requireEqual(commits, Data("1\n".utf8))
            try await wait("terminal normal exit") { try await readTerminal(); return await terminal.snapshot().state == .exited }
            try requireEqual(try String(contentsOf: terminalRoot.appendingPathComponent("starts"), encoding: .utf8), "start\n")
            try requireNotNil(terminalBytes.range(of: Data("SLEEP_TERMINAL_DONE".utf8)))
            try requireEqual(Set(terminalSequences).count, terminalSequences.count)
            let ticks = try String(contentsOf: terminalRoot.appendingPathComponent("ticks"), encoding: .utf8).split(separator: "\n").compactMap { Int($0) }
            try requireFalse(ticks.isEmpty)
            try requireEqual(ticks, ticks.isEmpty ? [] : Array(1...ticks.count))
            try terminalBytes.write(to: root.appendingPathComponent("SLEEP-TERMINAL.bin"))
            let saved = try unwrap(library.thread(id: thread.id))
            try requireEqual(saved.executions.map(\.executionID), [request.requestID]); try requireEqual(saved.executions.last?.status, .complete)
            try requireEqual(saved.messages.map(\.content), ["74C synthetic sleep prompt", "74C before sleep after wake"])
            try requireEqual(saved.toolHistory?.records.count, 1)
            try requireEqual(saved.toolHistory?.records.first?.delivery, .delivered)
            let runtimeCount = await runtime.count()
            try requireEqual(runtimeCount, 1)
            try requireEqual(server.count(method: "POST", path: "/api/native/v1/chat-sync"), 1)
            try requireEqual(server.count(method: "POST", path: "/api/native/v1/vault-sync"), 1)
            try requireEqual(server.count(method: "GET", path: "/api/native/v1/chat-sync", receipt: true), 1)
            try requireEqual(server.count(method: "GET", path: "/api/native/v1/vault-sync", receipt: true), 1)
            try save(["evidenceKind": evidenceKind, "hardwareObserved": !replay && observer.slept && observer.woke,
                "loopback": server.audit(), "sleepEvents": observer.events, "gitCommit": gitResult.commitHash ?? "",
                "executionID": request.requestID, "toolCallID": call.callID, "terminalBytes": terminalBytes.count, "terminalSequences": terminalSequences, "terminalTicks": ticks,
                "finishedAt": Date().timeIntervalSince1970], "SLEEP-AFTER.json", root: root)
            let retired = await Sleep74CCleanup.wait(pane.retire()); try requireTrue(retired); await git.close()
        } catch {
            server.release(); server.releaseChat(); gitGate.release()
            try? Data().write(to: terminalRoot.appendingPathComponent("release"))
            let retired = await Sleep74CCleanup.wait(pane.retire()); try requireTrue(retired)
            _ = await toolTask.result; _ = await chatTask.result; _ = await vaultTask.result; _ = await gitTask.value
            try? await terminal.write(Data("exit\n".utf8), identity: terminal.identity)
            try? await wait("failed fixture terminal normal exit") { try await readTerminal(); return await terminal.snapshot().state == .exited }
            await git.close()
            try? save(["error": String(describing: error), "loopback": server.audit(), "sleepEvents": observer.events], "SLEEP-FAILURE.json", root: root)
            throw error
        }
    }

    /// A new QA app process validates the previous normal-quit identity and
    /// records, then reopens production chat storage. Record bytes must not change.
    func readback() async throws {
        let root = try root()
        let manager = FileManager.default
        let hasAfter = manager.fileExists(atPath: root.appendingPathComponent("SLEEP-AFTER.json").path)
        guard hasAfter, manager.fileExists(atPath: root.appendingPathComponent("SLEEP-COMPLETED.json").path) else {
            throw Sleep74CFailure.check("A completed app-owned phase must exist first; retain incomplete root")
        }
        var observed: [String: Data] = [:]
        func bytes(_ path: String) throws -> Data {
            let data = try Data(contentsOf: root.appendingPathComponent(path)); observed[path] = data; return data
        }
        func object(_ path: String) throws -> [String: Any] {
            try unwrap(JSONSerialization.jsonObject(with: bytes(path)) as? [String: Any])
        }
        let completed = try object("SLEEP-COMPLETED.json")
        try requireEqual(completed["status"] as? String, "PASS")
        try requireEqual(completed["cleanupSettled"] as? Bool, true)
        let priorLaunch = try unwrap(completed["launchID"] as? String)
        let priorPID = try unwrap(completed["pid"] as? Int32)
        try requireNotNil(UUID(uuidString: priorLaunch))
        try requireTrue(priorLaunch != launchID && priorPID != ProcessInfo.processInfo.processIdentifier)
        let priorIdentity = try unwrap(completed["appIdentity"] as? [String: Any])
        try requireEqual(priorIdentity["bundleIdentifier"] as? String, Bundle.main.bundleIdentifier)
        try requireEqual(priorIdentity["bundlePath"] as? String, Bundle.main.bundlePath)
        let executableHash = SHA256.hash(data: try Data(contentsOf: try unwrap(Bundle.main.executableURL)))
            .map { String(format: "%02x", $0) }.joined()
        try requireEqual(priorIdentity["executableSHA256"] as? String, executableHash)
        let termination = try unwrap(JSONSerialization.jsonObject(with: Data(contentsOf:
            NativeQAProfile.configuration.root.appendingPathComponent("SLEEP-APP-TERMINATED-" + priorLaunch + ".json"))) as? [String: Any])
        try requireEqual(termination["launchID"] as? String, priorLaunch)
        try requireEqual(termination["pid"] as? Int32, priorPID)
        try requireEqual(termination["notification"] as? String, "NSApplication.willTerminate")
        struct Frame: Decodable {
            let ownerID: LocalProfileID; let threadID: UUID; let revision: UInt64
            let transaction: NativeChatFolderTransaction
        }
        let seed = try JSONDecoder().decode(Seed.self, from: bytes("SLEEP-SEED.json"))
        func thread(_ folder: String, id: UUID) throws -> NativeChatThreadRecord {
            let base = folder + "/chats-v2/" + id.uuidString
            let metadata = try JSONDecoder().decode(NativeChatFolderMetadata.self, from: bytes(base + "/meta.json"))
            let log = try bytes(base + "/messages.jsonl")
            try requireEqual(log.last, 10)
            let frames = try log.split(separator: 10).map { try JSONDecoder().decode(Frame.self, from: Data($0)) }
            try requireTrue(frames.allSatisfy { $0.ownerID == seed.profile && $0.threadID == id })
            try requireEqual(frames.last?.revision, metadata.revision)
            return try NativeChatFolderThreadStorage.project(metadata, frames.reversed().map(\.transaction))
        }
        let saved = try thread("chat", id: seed.chat)
        try requireEqual(saved.executions.map(\.executionID), [seed.request]); try requireEqual(saved.executions.last?.status, .complete)
        try requireEqual(saved.messages.map(\.content), ["74C synthetic sleep prompt", "74C before sleep after wake"])
        try requireEqual(saved.toolHistory?.records.count, 1); try requireEqual(saved.toolHistory?.records.first?.delivery, .delivered)
        let before = try object("SLEEP-BEFORE.json")
        try requireEqual(saved.toolHistory?.records.first?.callID, before["toolCallID"] as? String)
        let evidenceKind = before["evidenceKind"] as? String ?? "attended-hardware"
        let source = try object(hasAfter ? "SLEEP-AFTER.json" : "SLEEP-FAILURE.json")
        let events = try unwrap(source["sleepEvents"] as? [[String: Any]])
        if evidenceKind == "attended-hardware" {
            let sleep = try unwrap(events.first { $0["event"] as? String == "sleep" }?["time"] as? Double)
            let wake = try unwrap(events.first { $0["event"] as? String == "wake" }?["time"] as? Double)
            try requireGreater(wake, sleep)
        }
        let synced = try thread("sync-chat", id: seed.syncChat)
        try requireEqual(synced.messages.map(\.content), ["baseline", "74C pending chat write"])
        let chatJournal = try object("sync-chat/chat-sync-v1.json")
        try requireTrue(chatJournal["pending"] == nil || chatJournal["pending"] is NSNull)
        let journalFiles = try manager.contentsOfDirectory(atPath: root.appendingPathComponent("vault-journal").path).filter { $0.hasSuffix(".json") }
        try requireEqual(journalFiles.count, 1)
        let vaultJournal = try object("vault-journal/" + unwrap(journalFiles.first))
        try requireTrue(vaultJournal["tracked"] == nil || vaultJournal["tracked"] is NSNull)
        var noteLocation = "original-path"
        let original = "vault/shared/sleep.md"
        let note: Data
        if manager.fileExists(atPath: root.appendingPathComponent(original).path) { note = try bytes(original) }
        else {
            noteLocation = "native-recovery"
            let home = root.appendingPathComponent("vault/.fusion-native-vault")
            var matches: [String] = []
            for name in try manager.contentsOfDirectory(atPath: home.path) where UUID(uuidString: name) != nil {
                let recordPath = "vault/.fusion-native-vault/" + name + "/record.json"
                guard manager.fileExists(atPath: root.appendingPathComponent(recordPath).path) else { continue }
                let record = try object(recordPath)
                if record["path"] as? String == "shared/sleep.md", record["isFolder"] as? Bool == false {
                    matches.append("vault/.fusion-native-vault/" + name + "/item")
                }
            }
            try requireEqual(matches.count, 1)
            note = try bytes(unwrap(matches.first))
        }
        try requireEqual(note, Data("74C pending vault write".utf8))
        if hasAfter { try requireEqual(noteLocation, "original-path") }
        let gitHead = String(decoding: try bytes("git/repo/.git/refs/heads/main"), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        try requireTrue(gitHead.count == 40 && gitHead.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        if hasAfter { try requireEqual(gitHead, source["gitCommit"] as? String) }
        try requireEqual(try bytes("terminal/starts"), Data("start\n".utf8))
        let tickLines = String(decoding: try bytes("terminal/ticks"), as: UTF8.self).split(separator: "\n")
        let ticks = tickLines.compactMap { Int($0) }
        try requireFalse(ticks.isEmpty); try requireEqual(tickLines.count, ticks.count)
        try requireEqual(ticks, ticks.isEmpty ? [] : Array(1...ticks.count))
        let wire = try unwrap(source["loopback"] as? [[String: Any]])
        for path in ["/chat", "/tool", "/api/native/v1/chat-sync", "/api/native/v1/vault-sync"] {
            try requireEqual(wire.filter { $0["method"] as? String == "POST" && $0["path"] as? String == path }.count, 1)
        }
        for path in ["/api/native/v1/chat-sync", "/api/native/v1/vault-sync"] {
            try requireEqual(wire.filter { $0["path"] as? String == path && $0["receipt"] as? Bool == true }.count, 1)
        }
        let reopened = NativeChatFolderThreadStorage(rootURL: root.appendingPathComponent("chat"), owner: seed.profile)
        _ = try await reopened.load(ownerID: seed.profile)
        let reopenedDocument = try await reopened.hydrate(seed.chat)
        let reopenedThread = try unwrap(reopenedDocument.threads.first { $0.id == seed.chat })
        try requireEqual(reopenedThread.executions.map(\.executionID), [seed.request])
        try requireEqual(reopenedThread.messages.map(\.content), saved.messages.map(\.content))
        try requireEqual(reopenedThread.toolHistory?.records.first?.callID, saved.toolHistory?.records.first?.callID)
        for (path, data) in observed { try requireEqual(try Data(contentsOf: root.appendingPathComponent(path)), data) }
        let hashes = observed.mapValues { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
        try save(["pid": ProcessInfo.processInfo.processIdentifier, "launchID": launchID, "bundleIdentifier": Bundle.main.bundleIdentifier ?? "", "bundlePath": Bundle.main.bundlePath, "productionStoreReopened": true, "sourceEvidenceKind": evidenceKind,
            "sourceRunReachedFinalCheckpoint": hasAfter, "priorLaunchID": priorLaunch, "priorPID": priorPID,
            "sameExecutable": true, "normalQuitNotificationObserved": true,
            "executionID": seed.request, "messages": saved.messages.count,
            "tools": saved.toolHistory?.records.count ?? 0, "noteLocation": noteLocation,
            "noteSHA256": NativeMemoryVaultPortability.digest(String(decoding: note, as: UTF8.self)),
            "gitRef": gitHead, "terminalStarts": 1, "terminalTicks": ticks.count,
            "chatPending": false, "vaultPending": false, "observedFileSHA256": hashes,
            "time": Date().timeIntervalSince1970,
            "limits": "Actual QA app relaunch: raw records and production chat storage load agree; observed record bytes unchanged. Synthetic driver operations, not workspace UI, live provider, real tool dispatch, sign-in or SSH."],
            "SLEEP-APP-READBACK-" + launchID + ".json", root: root)
    }

}

private final class Sleep74CGate: @unchecked Sendable {
    let root: URL; private let condition = NSCondition(); private var opened = false; private var arrived = false
    init(root: URL) { self.root = root }
    var entered: Bool { condition.lock(); defer { condition.unlock() }; return arrived }
    func hold() {
        condition.lock(); arrived = true
        let deadline = Date().addingTimeInterval(1200)
        while !opened && Date() < deadline { _ = condition.wait(until: Date().addingTimeInterval(1)) }
        condition.unlock()
    }
    func release() { condition.lock(); opened = true; condition.broadcast(); condition.unlock() }
}

private final class Sleep74CObserver: @unchecked Sendable {
    private let lock = NSLock(); private var recorded: [[String: Any]] = []; private var tokens: [NSObjectProtocol] = []; let root: URL
    init(root: URL) {
        self.root = root
        for (name, label) in [(NSWorkspace.willSleepNotification, "sleep"), (NSWorkspace.didWakeNotification, "wake")] {
            tokens.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.record(label)
            })
        }
    }
    private func record(_ label: String) {
        lock.withLock {
            recorded.append(["event": label, "time": Date().timeIntervalSince1970])
            if let bytes = try? JSONSerialization.data(withJSONObject: recorded, options: [.sortedKeys]) {
                try? bytes.write(to: root.appendingPathComponent("SLEEP-OS-EVENTS.json"), options: .atomic)
            }
        }
    }
    func arm() { lock.withLock { recorded = [] } }
    var events: [[String: Any]] { lock.withLock { recorded } }
    var slept: Bool { events.contains { $0["event"] as? String == "sleep" } }
    var woke: Bool { let values = events.compactMap { $0["event"] as? String }; return values.firstIndex(of: "sleep").map { values.dropFirst($0 + 1).contains("wake") } ?? false }
    func stop() { tokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }; tokens = [] }
}

private actor Sleep74CRuntime: Sleep74CPreparedRuntime {
    let url: URL; let root: URL
    var requests: [NativeRuntimeGenerateRequest] = []
    var tasks: [String: Task<Void, Never>] = [:]
    var sessions: [String: URLSession] = [:]
    var streams: [String: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation] = [:]
    var cancelled: Set<String> = []
    init(url: URL, root: URL) { self.url = url; self.root = root }
    private func record(_ stage: String, error: Error? = nil) {
        var object: [String: Any] = ["stage": stage, "time": Date().timeIntervalSince1970,
            "port": url.port ?? 0, "path": url.path, "requests": requests.count]
        if let error { let value = error as NSError; object["errorDomain"] = value.domain; object["errorCode"] = value.code }
        if let bytes = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
            try? bytes.write(to: root.appendingPathComponent("SLEEP-RUNTIME.json"), options: .atomic)
        }
    }
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.onTermination = { [weak self] _ in Task { await self?.cancel(requestID: request.requestID) } }
            Task { await self.start(request, continuation) }
        }
    }
    private func start(_ request: NativeRuntimeGenerateRequest, _ continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        guard !cancelled.contains(request.requestID) else { continuation.finish(throwing: NativeRuntimeError.cancelled); return }
        requests.append(request); streams[request.requestID] = continuation
        record("registered")
        let configuration = CookieFreeNativeHTTPTransport.makeConfiguration(from: .ephemeral, requestTimeout: 1200, resourceTimeout: 1200)
        let session = URLSession(configuration: configuration); sessions[request.requestID] = session
        tasks[request.requestID] = Task {
            defer {
                session.invalidateAndCancel(); sessions.removeValue(forKey: request.requestID)
                streams.removeValue(forKey: request.requestID); tasks.removeValue(forKey: request.requestID)
            }
            do {
                var req = URLRequest(url: url); req.httpMethod = "POST"; req.httpBody = Data(request.requestID.utf8); req.timeoutInterval = 1200
                record("http-start")
                let (bytes, response) = try await session.bytes(for: req)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw NativeIdentityError.invalidResponse }
                record("http-headers")
                continuation.yield(.accepted)
                for try await line in bytes.lines {
                    guard line.hasPrefix("data: ") else { continue } // Ignore SSE comments and frame separators.
                    record("http-line")
                    continuation.yield(.delta(String(line.dropFirst(6))))
                }
                record("http-complete")
                continuation.yield(.completed(text: "74C before sleep after wake", finishReason: "stop", usage: nil)); continuation.finish()
            } catch { record("http-failed", error: error); continuation.finish(throwing: error) }
        }
    }
    func firstRequest() -> NativeRuntimeGenerateRequest? { requests.first }
    func count() -> Int { requests.count }
    func cancel(requestID: String) async {
        cancelled.insert(requestID)
        sessions[requestID]?.invalidateAndCancel()
        let task = tasks[requestID]; task?.cancel()
        streams.removeValue(forKey: requestID)?.finish(throwing: NativeRuntimeError.cancelled)
        await task?.value
    }
}

private final class Sleep74CReady: @unchecked Sendable {
    private let lock = NSLock(); private var result: Bool?; private var waiter: CheckedContinuation<Bool, Never>?
    func finish(_ result: Bool) {
        lock.lock(); guard self.result == nil else { lock.unlock(); return }
        self.result = result; let pending = waiter; waiter = nil; lock.unlock(); pending?.resume(returning: result)
    }
    func wait() async -> Bool {
        await withCheckedContinuation { continuation in
            lock.lock(); if let result { lock.unlock(); continuation.resume(returning: result); return }
            waiter = continuation; lock.unlock()
        }
    }
}
private enum Sleep74CCleanup {
    static func wait(_ task: Task<Void, Never>) async -> Bool {
        let ready = Sleep74CReady()
        Task { await task.value; ready.finish(true) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15) { ready.finish(false) }
        return await ready.wait()
    }
}

/// Real listener; only request bodies and targets are recorded, never headers.
private final class Sleep74CServer: @unchecked Sendable {
    private let listener: NWListener
    // A bounded SSE comment defeats tiny-response sniff buffering without adding model text.
    private static let chatPrefix = Data((":" + String(repeating: " ", count: 4096) + "\n\ndata: 74C before sleep\n\n").utf8)
    private static let chatSuffix = Data("data:  after wake\n\n".utf8)
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var records: [[String: Any]] = []
    private var held: [(NWConnection, String)] = []
    private var receipts: [String: [String: Any]] = [:]
    private var chatEntries: [Any] = []
    private var vaultFeed: [[String: Any]] = []
    private var released = false
    private var port: UInt16 = 0
    let root: URL
    var url: URL { URL(string: "http://127.0.0.1:\(port)")! }
    var pendingCount: Int { lock.withLock { held.count } }
    init(root: URL) async throws {
        self.root = root
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = Sleep74CReady()
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        listener.stateUpdateHandler = { [weak self] state in
            if case .ready = state { self?.recordListener("ready"); ready.finish(true) }
            if case .failed(let error) = state { self?.recordListener("failed", error: error); ready.finish(false) }
        }
        let queue = DispatchQueue(label: "fusion.74c.sleep.listener")
        listener.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5) { ready.finish(false) }
        guard await ready.wait(), let value = listener.port?.rawValue else {
            listener.cancel(); throw NativeIdentityError.transportUnavailable
        }
        port = value
        recordListener("ready-with-port")
    }
    func setChatEntries(_ entries: [NativeChatSyncEntry]) throws {
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(entries)) as! [Any]
        lock.withLock { chatEntries = object }
    }
    func audit() -> [[String: Any]] { lock.withLock { records } }
    func count(method: String, path: String, receipt: Bool = false) -> Int {
        audit().filter { $0["method"] as? String == method && $0["path"] as? String == path &&
            (!receipt || $0["receipt"] as? Bool == true) }.count
    }
    func stop() { listener.cancel(); lock.withLock { connections }.forEach { $0.cancel() } }
    func release() {
        let pending = lock.withLock { released = true; let old = held.filter { $0.1 != "/chat" }; held = held.filter { $0.1 == "/chat" }; return old }
        for (connection, path) in pending { finish(connection, path: path) }
    }
    func releaseChat() {
        let pending = lock.withLock { let old = held; held = []; return old }
        for (connection, path) in pending { finish(connection, path: path) }
    }
    private func finish(_ connection: NWConnection, path: String) {
        if path == "/chat" { send(connection, bytes: Self.chatSuffix) }
        else if path == "/tool" { reply(connection, object: ["result": "[]"]) }
        else { // A durable server write with deliberately lost response.
            send(connection, bytes: Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 100\r\nConnection: close\r\n\r\n{".utf8))
        }
    }
    private func recordListener(_ stage: String, error: Error? = nil) {
        lock.withLock {
            var object: [String: Any] = ["stage": stage, "port": listener.port?.rawValue ?? 0,
                "connections": connections.count, "time": Date().timeIntervalSince1970]
            if let error { let value = error as NSError; object["errorDomain"] = value.domain; object["errorCode"] = value.code }
            if let bytes = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
                try? bytes.write(to: root.appendingPathComponent("SLEEP-LISTENER.json"), options: .atomic)
            }
        }
    }
    private func accept(_ connection: NWConnection) {
        recordListener("accepted")
        lock.withLock { connections.append(connection) }
        connection.start(queue: DispatchQueue(label: "fusion.74c.sleep.connection"))
        read(connection, accumulated: Data())
    }
    private func read(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, complete, error in
            guard let self else { connection.cancel(); return }
            var bytes = accumulated; if let chunk { bytes.append(chunk) }
            guard bytes.count <= 1_100_000, error == nil else { connection.cancel(); return }
            guard let end = bytes.range(of: Data("\r\n\r\n".utf8)) else {
                if complete { connection.cancel() } else { self.read(connection, accumulated: bytes) }; return
            }
            let lines = String(decoding: bytes[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let length = lines.first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
            guard (0...1_000_000).contains(length) else { connection.cancel(); return }
            guard bytes.count - end.upperBound >= length else {
                if complete { connection.cancel() } else { self.read(connection, accumulated: bytes) }; return
            }
            let parts = (lines.first ?? "").split(separator: " ")
            guard parts.count == 3 else { connection.cancel(); return }
            do { try self.handle(connection, method: String(parts[0]), target: String(parts[1]),
                body: Data(bytes[end.upperBound..<(end.upperBound + length)])) }
            catch { self.reply(connection, object: ["error": ["code": "fixture_invalid_request"]], status: 400) }
        }
    }
    private func handle(_ connection: NWConnection, method: String, target: String, body: Data) throws {
        guard let parts = URLComponents(string: "http://127.0.0.1" + target) else { throw NativeIdentityError.invalidResponse }
        let path = parts.path, query = parts.queryItems ?? []
        let operation = query.first { $0.name == "operationId" }?.value
        let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        try lock.withLock {
            records.append(["method": method, "path": path, "target": target, "receipt": operation != nil,
                "bodySHA256": digest, "bodyBytes": body.count, "time": Date().timeIntervalSince1970])
            try JSONSerialization.data(withJSONObject: records, options: [.sortedKeys, .prettyPrinted])
                .write(to: root.appendingPathComponent("SLEEP-HTTP.json"), options: .atomic)
        }
        if let operation {
            guard let result = lock.withLock({ receipts[operation] }) else { throw NativeIdentityError.invalidResponse }
            reply(connection, object: ["operationId": operation, "status": "completed", "httpStatus": 200, "result": result]); return
        }
        if method == "POST" {
            guard ["/chat", "/tool", "/api/native/v1/chat-sync", "/api/native/v1/vault-sync"].contains(path) else {
                throw NativeIdentityError.invalidResponse
            }
            if path.hasPrefix("/api/") {
                let operation = try unwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                let id = try unwrap(operation["operationId"] as? String)
                let changes = try unwrap(operation["changes"] as? [[String: Any]])
                let result: [String: Any]
                if path.hasSuffix("chat-sync") {
                    result = ["results": try changes.map { change -> [String: Any] in
                        let entry = try unwrap(change["entry"] as? [String: Any])
                        var value: [String: Any] = ["status": "applied", "chatId": try unwrap(entry["chatId"])]
                        if let message = entry["messageId"] { value["messageId"] = message }
                        else { value["revision"] = String(repeating: "2", count: 64) }
                        return value
                    }]
                } else {
                    result = ["results": changes.enumerated().map { index, change in
                        ["index": index, "status": "applied", "revision": NativeMemoryVaultPortability.digest(change["content"] as? String ?? "")] as [String: Any]
                    }, "sourceOfTruth": "mac", "preferredResolution": "review_mac"]
                }
                try lock.withLock {
                    guard receipts[id] == nil else { throw NativeIdentityError.invalidResponse }
                    receipts[id] = result
                    if path.hasSuffix("vault-sync") {
                        for change in changes {
                            guard change["kind"] as? String == "write", let notePath = change["path"] as? String,
                                  let content = change["content"] as? String else { throw NativeIdentityError.invalidResponse }
                            vaultFeed.append(["kind": "create", "path": notePath,
                                "sequence": 2 + vaultFeed.count, "revision": NativeMemoryVaultPortability.digest(content),
                                "previousRevision": NSNull(), "occurredAt": Int(Date().timeIntervalSince1970 * 1000)])
                        }
                        try JSONSerialization.data(withJSONObject: vaultFeed, options: [.sortedKeys])
                            .write(to: root.appendingPathComponent("SLEEP-SERVER-VAULT-FEED.json"), options: .atomic)
                    }
                    try JSONSerialization.data(withJSONObject: receipts, options: [.sortedKeys, .prettyPrinted])
                        .write(to: root.appendingPathComponent("SLEEP-SERVER-RECEIPTS.json"), options: .atomic)
                    try body.write(to: root.appendingPathComponent(path.hasSuffix("chat-sync") ? "SLEEP-CHAT-POST.json" : "SLEEP-VAULT-POST.json"), options: .atomic)
                }
            }
            try syncEvidence()
            if path == "/chat" {
                let length = Self.chatPrefix.count + Self.chatSuffix.count
                let header = Data("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nContent-Length: \(length)\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n".utf8)
                connection.send(content: header + Self.chatPrefix, completion: .contentProcessed { _ in })
            }
            let immediate = lock.withLock { if released { return true }; held.append((connection, path)); return false }
            if immediate { finish(connection, path: path) }; return
        }
        guard method == "GET", path.hasPrefix("/api/native/v1/") else { throw NativeIdentityError.invalidResponse }
        if query.contains(where: { $0.name == "settings" }) {
            reply(connection, object: ["sourceOfTruth": "mac", "preferredResolution": "review_mac"])
        } else if query.contains(where: { $0.name == "snapshot" }) {
            var value: [String: Any] = ["snapshotId": UUID().uuidString, "capturedAt": 1000, "expiresAt": 901000,
                "hasMore": false, "nextPageToken": NSNull(), "cursor": "11111111-1111-1111-1111-111111111111:1"]
            if path.hasSuffix("chat-sync") { value["entries"] = lock.withLock { chatEntries } }
            else { value["notes"] = [] }
            reply(connection, object: value)
        } else if path.hasSuffix("vault-sync") {
            let requested = query.first { $0.name == "cursor" }?.value ?? "11111111-1111-1111-1111-111111111111:1"
            let sequence = Int(requested.split(separator: ":").last ?? "") ?? 1
            let feed = lock.withLock { vaultFeed }
            let changes = feed.filter { ($0["sequence"] as? Int ?? 0) > sequence }
            let latest = feed.last?["sequence"] as? Int ?? 1
            reply(connection, object: ["cursor": "11111111-1111-1111-1111-111111111111:\(latest)",
                "hasMore": false, "changes": changes])
        } else {
            reply(connection, object: ["cursor": query.first { $0.name == "cursor" }?.value ?? "11111111-1111-1111-1111-111111111111:1", "hasMore": false, "changes": []])
        }
    }
    private func syncEvidence() throws {
        for name in ["SLEEP-HTTP.json", "SLEEP-SERVER-RECEIPTS.json", "SLEEP-CHAT-POST.json", "SLEEP-VAULT-POST.json", "SLEEP-SERVER-VAULT-FEED.json"] {
            let path = root.appendingPathComponent(name).path
            guard FileManager.default.fileExists(atPath: path) else { continue }
            let fd = open(path, O_RDONLY | O_NOFOLLOW); guard fd >= 0 else { throw NativeIdentityError.invalidResponse }
            defer { close(fd) }
            guard fsync(fd) == 0 else { throw NativeIdentityError.invalidResponse }
        }
    }
    private func reply(_ connection: NWConnection, object: [String: Any], status: Int = 200) {
        guard let body = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { connection.cancel(); return }
        send(connection, bytes: Data("HTTP/1.1 \(status) OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body)
    }
    private func send(_ connection: NWConnection, bytes: Data) {
        connection.send(content: bytes, completion: .contentProcessed { _ in connection.cancel() })
    }
}

    private final class Sleep74CBookmarks: SecurityScopedBookmarking, @unchecked Sendable {
        func start(_ url: URL) -> Bool { true }; func stop(_ url: URL) {}
        func createReadWrite(_ url: URL) throws -> Data { try createReadOnly(url) }
        func createReadOnly(_ url: URL) -> Data { Data([1]) }
        func resolve(_ data: Data) throws -> ProjectBookmarkResolution { throw ProjectError.rootContinuityUnproven }
    }
    private struct Sleep74CScoping: ProjectRepositoryIndexSecurityScoping {
        func start(_ url: URL, permit: ProjectRepositoryIndexAccessPermit) -> Bool { true }
        func stop(_ url: URL) {}
    }
    @MainActor private final class Sleep74CGit {
        let git: Sleep74CGitFixture
        let budget = ProjectResourceBudget(), registry = NativeGitRepositoryWriterRegistry()
        let service: ProjectAccessService
        var store: ProjectWindowStore?
        let pane = UUID()
        var tool: NativeGitToolLocator.Tool?
        var operations: [NativeGitCommitOperation] = []
        init(root: URL) throws {
            git = try Sleep74CGitFixture(rootURL: root)
            service = ProjectAccessService(storage: ProjectGrantStorage(rootURL: git.root.appendingPathComponent("metadata"), budget: budget),
                bookmarks: Sleep74CBookmarks(), budget: budget, indexSecurityScoping: Sleep74CScoping(), profileID: LocalProfileID())
        }
        func initialize() async throws {
            tool = try await git.locate(); _ = try await command(["init", "--initial-branch=main"])
            let store = ProjectWindowStore(access: service, reader: LocalDirectoryReader(budget: budget), budget: budget)
            self.store = store; await store.syncPanes([pane])
            let request = try unwrap(store.chooseFolder())
            store.pickerCompleted(.success([git.repo]), request: request)
            store.rememberAccess = false; store.confirmConsent()
            await store.waitForOpening(); try requireNotNil(store.selection)
        }
        func command(_ arguments: [String]) async throws -> Data {
            let result = try await git.run(try unwrap(tool).executable, ["-C", git.repo.path] + arguments)
            guard git.isComplete(result) else { throw CocoaError(.fileReadUnknown) }; return result.stdout
        }
        func stage(_ text: String) async throws {
            try Data(text.utf8).write(to: git.repo.appendingPathComponent("file.txt"))
            _ = try await command(["add", "--", "file.txt"])
        }
        func operation(message: String, hooks: NativeGitCommitOperation.TestHooks = .init()) async throws -> NativeGitCommitOperation {
            var hooks = hooks
            hooks.identityHome = git.home
#if DEBUG && !FUSION_RELEASE_BUILD
            hooks.identityProbeEnvironment = [
                "GIT_AUTHOR_NAME": "Synthetic fixture", "GIT_AUTHOR_EMAIL": "fixture@example.invalid",
                "GIT_COMMITTER_NAME": "Synthetic fixture", "GIT_COMMITTER_EMAIL": "fixture@example.invalid"
            ]
#else
            throw Sleep74CFailure.check("Attended Git fixture requires the debug-only synthetic identity seam")
#endif
            let status = try GitStatusParser.parse(await command(["status", "--porcelain=v2", "-z", "--branch", "--untracked-files=all", "--no-renames"]))
            let index = try Data(contentsOf: git.repo.appendingPathComponent(".git/index"))
            let request = NativeGitCommitRequest(head: status.head, branch: status.branch, indexSHA256: Data(SHA256.hash(data: index)), message: message)
            let intent = NativeGitIndexMutationIntent(commit: request, statusOperationID: UUID(), statusGeneration: UUID(), sessionID: UUID())
            let action = try unwrap(ProjectRepositoryIndexActionScope.request(in: unwrap(store), paneID: pane, intent: intent) { true })
            let operation = NativeGitCommitOperation(authorization: try action.authorizeOperation(), actionScope: action,
                service: service, registry: registry, deadline: .now.advanced(by: .seconds(1800)), budget: budget, hooksForTesting: hooks)
            operations.append(operation); return operation
        }
        func close() async { await store?.close() }
    }

private enum Sleep74CFailure: Error { case check(String) }
private func unwrap<T>(_ value: @autoclosure () throws -> T?, file: StaticString = #fileID, line: UInt = #line) throws -> T {
    guard let value = try value() else { throw Sleep74CFailure.check("Required value missing at \(file):\(line)") }; return value
}
private func requireTrue(_ value: @autoclosure () throws -> Bool, _ message: String = "", file: StaticString = #fileID, line: UInt = #line) throws {
    guard try value() else { throw Sleep74CFailure.check("Check failed at \(file):\(line) \(message)") }
}
private func requireFalse(_ value: @autoclosure () throws -> Bool, _ message: String = "", file: StaticString = #fileID, line: UInt = #line) throws {
    try requireTrue(try !value(), message, file: file, line: line)
}
private func requireEqual<T: Equatable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ message: String = "", file: StaticString = #fileID, line: UInt = #line) throws {
    try requireTrue(try a() == b(), message, file: file, line: line)
}
private func requireGreater<T: Comparable>(_ a: T, _ b: T, file: StaticString = #fileID, line: UInt = #line) throws {
    try requireTrue(a > b, file: file, line: line)
}
private func requireNil<T>(_ value: @autoclosure () throws -> T?, _ message: String = "", file: StaticString = #fileID, line: UInt = #line) throws {
    try requireTrue(try value() == nil, message, file: file, line: line)
}
private func requireNotNil<T>(_ value: @autoclosure () throws -> T?, _ message: String = "", file: StaticString = #fileID, line: UInt = #line) throws {
    try requireTrue(try value() != nil, message, file: file, line: line)
}
/// Explicit compatibility for synthetic runtimes that exercise pane behavior
/// rather than adapter capability negotiation. Production runtimes must opt in
/// to retained prepared-run ownership independently.
private protocol Sleep74CPreparedRuntime: AnyObject, NativeChatRuntime {}

extension Sleep74CPreparedRuntime {
    nonisolated func supportsPreparedRuns(for request: NativeRuntimeGenerateRequest) -> Bool {
        request.contextPolicy != nil
    }

    nonisolated func prepareRun(
        for request: NativeRuntimeGenerateRequest,
        toolHandler: NativeWorkspaceToolHandler?,
        subscriptionBinding: NativeSubscriptionRunBinding?,
        workspaceBinding: NativeWorkspaceRunBinding?
    ) throws -> NativePreparedRuntimeRun {
        guard let policy = request.contextPolicy else {
            throw NativeRuntimeError.unsupportedContextPolicy
        }
        let bridge = try Sleep74CPreparedRunBridge(
            requestID: request.requestID,
            policy: policy,
            makeEvents: { [self] in
                events(
                    for: request,
                    toolHandler: toolHandler,
                    subscriptionBinding: subscriptionBinding,
                    workspaceBinding: workspaceBinding
                )
            },
            cancelLegacy: { [self] in await cancel(requestID: request.requestID) }
        )
        return bridge.preparedRun()
    }
}

private final class Sleep74CPreparedRunBridge: @unchecked Sendable {
    private let requestID: String
    private let ledger: NativeRuntimeContextAccounting
    private let makeEvents: @Sendable () -> AsyncThrowingStream<NativeRuntimeEvent, Error>
    private let cancelLegacy: @Sendable () async -> Void
    private let lock = NSLock()
    private var started = false
    private var streamEnded = false
    private var cancellationRequested = false
    private var cancellationReturned = false
    private var cancellationTask: Task<Void, Never>?
    private var acknowledged = false

    init(
        requestID: String,
        policy: NativeRuntimeContextPolicy,
        makeEvents: @escaping @Sendable () -> AsyncThrowingStream<NativeRuntimeEvent, Error>,
        cancelLegacy: @escaping @Sendable () async -> Void
    ) throws {
        guard !requestID.isEmpty else { throw NativeRuntimeError.malformedResponse }
        self.requestID = requestID
        ledger = NativeRuntimeContextAccounting(requestID: requestID, policy: policy)
        self.makeEvents = makeEvents
        self.cancelLegacy = cancelLegacy
    }

    func preparedRun() -> NativePreparedRuntimeRun {
        NativePreparedRuntimeRun(
            requestID: requestID,
            start: { [self] in events() },
            cancel: { [self] in requestCancellation() },
            cleanup: { [self] mode in await cleanup(mode) },
            acknowledge: { [self] in acknowledgeCleanup() },
            contextAccounting: { [self] in ledger.snapshot }
        )
    }

    private func events() -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        lock.withLock { started = true }
        let upstream = makeEvents()
        return AsyncThrowingStream { continuation in
            let forwarder = Task { [self] in
                defer { ledger.freeze() }
                do {
                    for try await event in upstream {
                        let isTerminal: Bool
                        switch event {
                        case .contextProgress(let progress):
                            isTerminal = false
                            try ledger.record(progress: progress)
                        case .contextSettled(let settlement):
                            isTerminal = false
                            try ledger.record(settlement: settlement)
                        case .completed, .fileProposal:
                            isTerminal = true
                            if ledger.snapshot.finalReceipt == .pending {
                                let settlement = try NativeRuntimeContextSettlement(
                                    charges: ledger.snapshot.charges,
                                    cleanupConfirmed: true
                                )
                                try ledger.record(settlement: settlement)
                                continuation.yield(.contextSettled(settlement))
                            }
                        default:
                            isTerminal = false
                            break
                        }
                        // The legacy test runtimes define completion and file
                        // proposals as terminal events. The pane intentionally
                        // stops consuming there, so record that producer proof
                        // before yielding the terminal event downstream.
                        if isTerminal { lock.withLock { streamEnded = true } }
                        continuation.yield(event)
                        if isTerminal {
                            continuation.finish()
                            return
                        }
                    }
                    lock.withLock { streamEnded = true }
                    continuation.finish()
                } catch {
                    lock.withLock { streamEnded = true }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in forwarder.cancel() }
        }
    }

    private func requestCancellation() {
        ledger.freeze()
        let shouldStart = lock.withLock { () -> Bool in
            guard !cancellationRequested else { return false }
            cancellationRequested = true
            if streamEnded {
                cancellationReturned = true
                return false
            }
            return true
        }
        guard shouldStart else { return }
        let task = Task { [self] in
            await cancelLegacy()
            lock.withLock { cancellationReturned = true }
        }
        lock.withLock { cancellationTask = task }
    }

    private func cleanup(_ mode: NativeRuntimeCleanupMode) async -> NativeRuntimeCleanupState {
        if mode == .cancel { requestCancellation() }
        return lock.withLock {
            let producerSettled = streamEnded || (cancellationRequested && !started)
            let cancellationSettled = !cancellationRequested || cancellationReturned
            return producerSettled && cancellationSettled ? .settled : .pending
        }
    }

    private func acknowledgeCleanup() -> Bool {
        lock.withLock {
            let producerSettled = streamEnded || (cancellationRequested && !started)
            let cancellationSettled = !cancellationRequested || cancellationReturned
            guard producerSettled, cancellationSettled else { return false }
            acknowledged = true
            cancellationTask = nil
            return acknowledged
        }
    }
}
private final class Sleep74CGitFixture: @unchecked Sendable {
    let root: URL, repo: URL, home: URL, locatorScratch: URL
    private let descriptor: Int32
    private var processes: [NativeOwnedReadProcess] = []
    private(set) var locator: NativeGitToolLocator.Operation?
    init(rootURL: URL? = nil) throws {
        root = rootURL ?? URL(fileURLWithPath: "/private/tmp/FusionGitSandbox-" + UUID().uuidString, isDirectory: true)
        repo = root.appendingPathComponent("repo", isDirectory: true)
        home = root.appendingPathComponent("home", isDirectory: true)
        locatorScratch = root.appendingPathComponent("locator", isDirectory: true)
        for url in [root, repo, home, locatorScratch] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 3 else { throw CocoaError(.fileReadUnknown) }
    }
    deinit { Darwin.close(descriptor) }
    func makeLocator(deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(15)),
                     beforeProbePreparationForTesting: (@Sendable () -> Void)? = nil) throws -> NativeGitToolLocator.Operation {
        let fd = open(locatorScratch.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC); defer { Darwin.close(fd) }
        let operation = try NativeGitToolLocator.Operation(scratch: locatorScratch, cwdDescriptor: fd, lifetime: Sleep74CGitLifetime(), deadline: deadline, beforeProbePreparationForTesting: beforeProbePreparationForTesting)
        locator = operation; return operation
    }
    func locate() async throws -> NativeGitToolLocator.Tool {
        let operation = try makeLocator()
        let outcome = await operation.result()
        guard case .ready(let tool) = outcome else {
            try requireTrue(false, "Installed trusted Git discovery/probes failed at \(operation.diagnosticStage): \(outcome)"); throw CocoaError(.featureUnsupported)
        }
        return tool
    }
    func run(_ executable: URL, _ arguments: [String], environment: [String: String]? = nil,
             timeout: Duration = .seconds(10)) async throws -> NativeOwnedReadProcess.Capture {
        let repoFD = open(repo.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC); defer { Darwin.close(repoFD) }
        let process = try NativeOwnedReadProcess.launch(executable: executable, arguments: arguments, cwdDescriptor: executable.path == "/usr/bin/sandbox-exec" ? repoFD : descriptor,
            environment: environment ?? NativeGitReadSandbox.environment(scratch: home), lifetime: Sleep74CGitLifetime(),
            admission: .init(deadline: .now.advanced(by: timeout)))
        processes.append(process)
        guard case .settled(let capture) = await process.result() else {
            try requireTrue(false, "Fixture cleanup incomplete; retain directory and owner"); throw CocoaError(.fileReadUnknown)
        }
        return capture
    }
    func isComplete(_ value: NativeOwnedReadProcess.Capture) -> Bool {
        value.snapshot.termination == .exited && value.exitCode == 0 && value.stderr.isEmpty &&
        value.snapshot.stdoutEOF && value.snapshot.stderrEOF && value.snapshot.readersClosed && value.snapshot.process == .confirmed
    }
}
private final class Sleep74CGitLifetime: @unchecked Sendable {}
private actor Sleep74CProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try .init(sequence: sequence)
    }
}

#endif
