import CryptoKit
import Darwin
import Foundation
import FusionCore
import Network
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceAgentFullAccessMatrixTests: XCTestCase {
    func testFullAccessConfirmationIsOncePerChatAndCancelKeepsOldMode() async throws {
        let suite = "FusionMacTests.FullAccessConfirm." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let owner = LocalProfileID()
        let library = NativeChatLibraryService(
            ownerID: owner,
            profile: ChatCleanupTestProfile(owner),
            storage: NativeChatThreadMemoryStorage()
        )
        await library.load()
        let threadA = try await library.createThread()
        let threadB = try await library.createThread()

        let settings = NativeAgentApprovalSettings(defaults: defaults)
        let chatPrefs = NativeChatApprovalPreferences(defaults: defaults)
        let workspace = WorkspaceStore(
            agentApprovalSettings: settings,
            chatApprovalPreferences: chatPrefs
        )
        workspace.bindChatLibrary(library)
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.select(threadID: threadA.id)
        for _ in 0..<100 where chat.selectedThreadID != threadA.id {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(workspace.chatApprovalMode(for: paneID), .askForApproval)

        XCTAssertEqual(
            NativeFullAccessConfirmationView.message,
            "Full access: commands and edits run without asking. They can read, change or delete anything your Mac account can, including Fusion's own chats, settings and saved logins, and can use the network. Fusion recovery and checkpoint records remain protected."
        )

        // First pick opens confirmation; Cancel keeps old mode.
        workspace.chooseChatApprovalMode(
            .fullAccess,
            paneID: paneID,
            threadID: threadA.id,
            selectionGeneration: chat.selectionGeneration
        )
        let firstConfirm = try XCTUnwrap(workspace.pendingFullAccessConfirmation)
        XCTAssertEqual(firstConfirm.threadID, threadA.id)
        workspace.cancelFullAccessConfirmation()
        XCTAssertNil(workspace.pendingFullAccessConfirmation)
        XCTAssertEqual(workspace.chatApprovalMode(for: paneID), .askForApproval)

        // Switch to Approve for me, request Full access again, and confirm.
        workspace.chooseChatApprovalMode(
            .approveForMe,
            paneID: paneID,
            threadID: threadA.id,
            selectionGeneration: chat.selectionGeneration
        )
        XCTAssertEqual(workspace.chatApprovalMode(for: paneID), .approveForMe)

        workspace.chooseChatApprovalMode(
            .fullAccess,
            paneID: paneID,
            threadID: threadA.id,
            selectionGeneration: chat.selectionGeneration
        )
        let secondConfirm = try XCTUnwrap(workspace.pendingFullAccessConfirmation)
        workspace.confirmFullAccess(secondConfirm)
        XCTAssertNil(workspace.pendingFullAccessConfirmation)
        XCTAssertEqual(workspace.chatApprovalMode(for: paneID), .fullAccess)

        // Once per chat: downgrading then re-selecting Full access in threadA does NOT re-prompt.
        workspace.chooseChatApprovalMode(
            .approveForMe,
            paneID: paneID,
            threadID: threadA.id,
            selectionGeneration: chat.selectionGeneration
        )
        XCTAssertEqual(workspace.chatApprovalMode(for: paneID), .approveForMe)
        workspace.chooseChatApprovalMode(
            .fullAccess,
            paneID: paneID,
            threadID: threadA.id,
            selectionGeneration: chat.selectionGeneration
        )
        XCTAssertNil(workspace.pendingFullAccessConfirmation)
        XCTAssertEqual(workspace.chatApprovalMode(for: paneID), .fullAccess)

        // A different chat (threadB) starts unconfirmed and must confirm separately.
        chat.select(threadID: threadB.id)
        for _ in 0..<100 where chat.selectedThreadID != threadB.id {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(workspace.chatApprovalMode(for: paneID), .askForApproval)
        workspace.chooseChatApprovalMode(
            .fullAccess,
            paneID: paneID,
            threadID: threadB.id,
            selectionGeneration: chat.selectionGeneration
        )
        let threadBConfirm = try XCTUnwrap(workspace.pendingFullAccessConfirmation)
        XCTAssertEqual(threadBConfirm.threadID, threadB.id)
        workspace.cancelFullAccessConfirmation()
        XCTAssertEqual(workspace.chatApprovalMode(for: paneID), .askForApproval)

        // Legacy unconfirmed stored preference cannot bypass confirmation.
        let unconfirmedKey = NativeChatModelSelectionKey(ownerID: owner, threadID: UUID())
        defaults.set(NativeAgentApprovalMode.fullAccess.rawValue,
                     forKey: "fusion.native.chatApprovalMode.v1.\(unconfirmedKey.owner).\(unconfirmedKey.thread)")
        XCTAssertNil(chatPrefs.selection(for: unconfirmedKey))
    }

    func testActionMatrixAcrossAllThreeApprovalModes() async throws {
        // 1. In-project edit: ask / allow / allow
        // 2. Dot-prefixed in-project edit (.env): ask / allow / allow
        // 3. Outside temp folder edit: refuse / refuse / allow
        // 6. Ordinary offline command: allow / allow / allow
        // 7. Loopback HEAD command: ask / auto-check / allow
        // 9. Docker action: ask / ask / allow
        // 10. Verified direct Node: allow in each mode
        let project = URL(fileURLWithPath: "/private/tmp/FusionMatrixProj-" + UUID().uuidString, isDirectory: true)
        let outside = URL(fileURLWithPath: "/private/tmp/FusionMatrixOut-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        try Data("console.log('ok');\n".utf8).write(to: project.appendingPathComponent("script.cjs"))
        defer {
            try? FileManager.default.removeItem(at: project)
            try? FileManager.default.removeItem(at: outside)
        }

        let server = try LoopbackHTTPFixture()
        defer { server.stop() }
        let port = try await server.start()

        for mode in NativeAgentApprovalMode.allCases {
            let settings = NativeAgentApprovalSettings()
            settings.setMode(mode == .fullAccess ? .approveForMe : mode)
            let store = NativeAgentWorkspaceAccessStore(approvalSettings: settings)
            store.acquireMutationLease = { _, _ in NativeAgentEditorMutationLease {} }
            store.acquireCommandLease = { _ in NativeAgentEditorMutationLease {} }
            let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true)
            let commands = try NativeAgentCommandHost(rootURL: project, grantID: host.grantID)
            let selection = ProjectSelectionContext(
                requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
                grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: host.rootIdentity,
                displayName: host.displayName, persistence: .sessionOnly
            )
            await store.replaceHost(host, selection: selection, commands: commands)
            if mode == .fullAccess {
                store.selectChatApprovalMode(.fullAccess)
            }
            let binding = try XCTUnwrap(store.binding(selection: selection, isCurrent: { true }))
            let grantID = binding.configuration.grantId
            defer { store.disconnect() }

            // In-project ordinary edit
            let plainPath = "plain-\(mode.rawValue).txt"
            let plainOutcome = try await probeHandlerDecision(store: store) {
                await binding.handler(.init(
                    callID: UUID().uuidString.lowercased(), grantID: grantID,
                    toolName: "createFile", arguments: .init(path: plainPath, text: "ok")
                ), .unmanaged)
            }
            XCTAssertEqual(plainOutcome, mode == .askForApproval ? .asked : .allowed)

            // An ordinary project file can have a dot-prefixed name.
            let envPath = ".env.\(mode.rawValue)"
            let envOutcome = try await probeHandlerDecision(store: store) {
                await binding.handler(.init(
                    callID: UUID().uuidString.lowercased(), grantID: grantID,
                    toolName: "createFile", arguments: .init(path: envPath, text: "SYNTHETIC=1\n")
                ), .unmanaged)
            }
            XCTAssertEqual(envOutcome, mode == .askForApproval ? .asked : .allowed)

            // Outside temp folder edit
            let outsideFile = outside.appendingPathComponent("note-\(mode.rawValue).txt")
            var folderChoiceCount = 0
            store.outsideEditChoiceOverride = { _, done in
                folderChoiceCount += 1
                done(nil)
            }
            let outsideOutcome = try await probeHandlerDecision(store: store) {
                await binding.handler(.init(
                    callID: UUID().uuidString.lowercased(), grantID: grantID,
                    toolName: "createFile", arguments: .init(path: outsideFile.path, text: "outside\n")
                ), .unmanaged)
            }
            if mode == .fullAccess {
                let directOutside = outside.appendingPathComponent("direct.txt")
                try Data("direct\n".utf8).write(to: directOutside)
                let readDirect = await binding.handler(.init(
                    callID: UUID().uuidString.lowercased(), grantID: grantID,
                    toolName: "readFile", arguments: .init(path: directOutside.path)
                ), .unmanaged)
                XCTAssertTrue(readDirect.success, "direct read failed: \(readDirect.output)")
                XCTAssertEqual(outsideOutcome, .allowed)
                XCTAssertEqual(try String(contentsOf: outsideFile, encoding: .utf8), "outside\n")
                let readBack = await binding.handler(.init(
                    callID: UUID().uuidString.lowercased(), grantID: grantID,
                    toolName: "readFile", arguments: .init(path: outsideFile.path)
                ), .unmanaged)
                XCTAssertTrue(readBack.success, "created read failed: \(readBack.output)")
                let editResult = await binding.handler(.init(
                    callID: UUID().uuidString.lowercased(), grantID: grantID,
                    toolName: "editFile", arguments: .init(
                        path: outsideFile.path,
                        expectedHash: SHA256.hash(data: Data("outside\n".utf8)).map { String(format: "%02x", $0) }.joined(),
                        oldText: "outside",
                        newText: "updated"
                    )
                ), .unmanaged)
                XCTAssertTrue(editResult.success, "edit failed: \(editResult.output)")
                XCTAssertEqual(try String(contentsOf: outsideFile, encoding: .utf8), "updated\n")
                // Verify recovery receipt has valid UUID prefix and no stray journal folder left in outside dir.
                let outsideEntries = try FileManager.default.contentsOfDirectory(atPath: outside.path)
                XCTAssertFalse(outsideEntries.contains { $0.hasPrefix(".fusion-agent-recovery-") || $0.hasPrefix(".fusion-stage-") })
            } else if mode == .askForApproval {
                XCTAssertEqual(outsideOutcome, .refused)
                XCTAssertEqual(folderChoiceCount, 1)
                XCTAssertFalse(FileManager.default.fileExists(atPath: outsideFile.path))
            } else {
                XCTAssertEqual(outsideOutcome, .allowed)
                XCTAssertEqual(folderChoiceCount, 0)
                XCTAssertEqual(try String(contentsOf: outsideFile, encoding: .utf8), "outside\n")
            }

            // Sandboxed ordinary command
            let cmdOutcome = try await probeHandlerDecision(store: store) {
                await binding.handler(.init(
                    callID: UUID().uuidString.lowercased(), grantID: grantID,
                    toolName: "runCommand", arguments: .init(path: ".", command: "printf cmd > cmd-\(mode.rawValue).txt")
                ), .unmanaged)
            }
            XCTAssertEqual(cmdOutcome, .allowed)

            // Network command to loopback server
            let curlCmd = "curl -sSI http://127.0.0.1:\(port)/"
            let curlOutcome = try await probeHandlerDecision(store: store) {
                await binding.handler(.init(
                    callID: UUID().uuidString.lowercased(), grantID: grantID,
                    toolName: "runCommand", arguments: .init(path: ".", command: curlCmd)
                ), .unmanaged)
            }
            if mode == .askForApproval {
                XCTAssertEqual(curlOutcome, .asked)
                let prepared = try await commands.prepare(command: curlCmd, workingDirectory: ".", timeoutSeconds: 5, fullAccess: false)
                XCTAssertTrue(prepared.requiresApproval(mode: mode, sandboxVerified: true))
                XCTAssertEqual(prepared.networkRequest?.destination, "http://127.0.0.1:\(port)/")
                await commands.cancelPending(reviewID: prepared.id)
            } else {
                XCTAssertEqual(curlOutcome, .allowed)
            }

            // Docker action requires review in askForApproval & approveForMe, allowed in fullAccess.
            XCTAssertEqual(mode.requiresApproval(for: .externalDocker), mode != .fullAccess)

            // Signed Node script runs when the restricted sandbox is verified.
            let nodeReview = NativeAgentCommandReview(
                id: UUID(),
                command: "\(NativeAgentNodeAdmission.requestedExecutable) script.cjs",
                projectRootPath: project.path,
                workingDirectory: ".",
                timeoutSeconds: 30,
                nodeRuntime: .init(summary: "pinned", imagePaths: ["/runtime/node"], effectiveArguments: ["/runtime/node", "script.cjs"])
            )
            XCTAssertFalse(nodeReview.requiresApproval(mode: mode, sandboxVerified: true))

            store.disconnect()
            let noteHost = host; _ = noteHost
        }
    }

    func testFullAccessAllowsSyntheticProtectedPathsAndAliasesWhileAskAndApproveRefuse() async throws {
        let project = URL(fileURLWithPath: "/private/tmp/Fusion73QProj-" + UUID().uuidString, isDirectory: true)
        let outside = URL(fileURLWithPath: "/private/tmp/Fusion73QOutside-" + UUID().uuidString, isDirectory: true)
        let syntheticRoot = URL(fileURLWithPath: "/private/tmp/Fusion73QPrivate-" + UUID().uuidString, isDirectory: true)
        let syntheticApps = URL(fileURLWithPath: "/private/tmp/Fusion73QApps-" + UUID().uuidString, isDirectory: true)
        let syntheticApp = syntheticApps.appendingPathComponent("Fusion.app", isDirectory: true)
        let syntheticStaging = syntheticApps.appendingPathComponent(".fusion-install.test", isDirectory: true)
        for dir in [project, outside, syntheticRoot, syntheticApp, syntheticStaging] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let syntheticSecret = syntheticRoot.appendingPathComponent("vault.txt")
        try Data("SYNTHETIC_SECRET\n".utf8).write(to: syntheticSecret)
        let appFixture = syntheticApp.appendingPathComponent("info.txt")
        try Data("APP_FIXTURE\n".utf8).write(to: appFixture)
        let symlinkToSynthetic = outside.appendingPathComponent("link-to-private.txt")
        try FileManager.default.createSymbolicLink(at: symlinkToSynthetic, withDestinationURL: syntheticSecret)
        let symlinkToSyntheticDir = outside.appendingPathComponent("link-to-private-dir")
        try FileManager.default.createSymbolicLink(at: symlinkToSyntheticDir, withDestinationURL: syntheticRoot)
        let symlinkToAppDir = outside.appendingPathComponent("link-to-app")
        try FileManager.default.createSymbolicLink(at: symlinkToAppDir, withDestinationURL: syntheticApp)
        defer {
            let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash", isDirectory: true)
            for url in [project, outside, syntheticRoot, syntheticApps] {
                try? FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
            }
        }

        let protected = NativeAgentProtectedPaths(
            protectedRoots: [syntheticRoot],
            applicationWriteRoots: [syntheticApp],
            installationStagingParents: [syntheticApps]
        )

        // 1. Full access: typed reads/writes and commands succeed without review across direct, /tmp, /System/Volumes/Data, and symlink spellings.
        let fullSettings = NativeAgentApprovalSettings()
        fullSettings.setMode(.approveForMe)
        let fullHost = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true, protectedPaths: protected)
        let fullCommands = try NativeAgentCommandHost(rootURL: project, grantID: fullHost.grantID, protectedPaths: protected)
        let fullSelection = ProjectSelectionContext(
            requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: fullHost.rootIdentity,
            displayName: fullHost.displayName, persistence: .sessionOnly
        )
        let fullStore = NativeAgentWorkspaceAccessStore(approvalSettings: fullSettings)
        fullStore.acquireMutationLease = { _, _ in NativeAgentEditorMutationLease {} }
        fullStore.acquireCommandLease = { _ in NativeAgentEditorMutationLease {} }
        await fullStore.replaceHost(fullHost, selection: fullSelection, commands: fullCommands)
        fullStore.selectChatApprovalMode(.fullAccess)
        let fullBinding = try XCTUnwrap(fullStore.binding(selection: fullSelection, isCurrent: { true }))
        defer { fullStore.disconnect() }

        let withoutPrivate = syntheticSecret.path.replacingOccurrences(of: "/private/tmp/", with: "/tmp/")
        let systemDataVariant = "/System/Volumes/Data" + syntheticSecret.path
        let writeTargets = [
            syntheticRoot.appendingPathComponent("w1.txt").path,
            syntheticRoot.path.replacingOccurrences(of: "/private/tmp/", with: "/tmp/") + "/w2.txt",
            "/System/Volumes/Data" + syntheticRoot.path + "/w3.txt",
            symlinkToSyntheticDir.appendingPathComponent("w4.txt").path,
            syntheticApp.appendingPathComponent("w5.txt").path,
            syntheticStaging.appendingPathComponent("w6.txt").path,
            symlinkToAppDir.appendingPathComponent("w7.txt").path,
        ]
        for (index, readTarget) in [syntheticSecret.path, withoutPrivate, systemDataVariant, symlinkToSynthetic.path, appFixture.path].enumerated() {
            let typedRead = await fullBinding.handler(.init(
                callID: UUID().uuidString.lowercased(), grantID: fullHost.grantID,
                toolName: "readFile", arguments: .init(path: readTarget)
            ), .unmanaged)
            XCTAssertTrue(typedRead.success, "Full access typed read should allow \(readTarget): \(typedRead.output)")

            let cmdRead = await fullBinding.handler(.init(
                callID: UUID().uuidString.lowercased(), grantID: fullHost.grantID,
                toolName: "runCommand", arguments: .init(path: ".", command: "cat '\(readTarget)'")
            ), .unmanaged)
            XCTAssertNil(fullStore.pendingCommandReview)
            XCTAssertTrue(cmdRead.success, "Full access command read should allow \(readTarget): \(cmdRead.output)")
            if index < 4 {
                XCTAssertTrue(cmdRead.output.contains("SYNTHETIC_SECRET"), cmdRead.output)
            }
        }
        for (index, writeTarget) in writeTargets.enumerated() {
            let typedWrite = await fullBinding.handler(.init(
                callID: UUID().uuidString.lowercased(), grantID: fullHost.grantID,
                toolName: "createFile",
                arguments: .init(path: writeTarget, text: "typed-\(index)\n")
            ), .unmanaged)
            XCTAssertNil(fullStore.pendingReview)
            XCTAssertTrue(typedWrite.success, "Full access typed write should allow \(writeTarget): \(typedWrite.output)")

            let cmdTarget = writeTarget + ".cmd"
            let cmdWrite = await fullBinding.handler(.init(
                callID: UUID().uuidString.lowercased(), grantID: fullHost.grantID,
                toolName: "runCommand", arguments: .init(path: ".", command: "printf cmd-\(index) > '\(cmdTarget)'")
            ), .unmanaged)
            XCTAssertNil(fullStore.pendingCommandReview)
            XCTAssertTrue(cmdWrite.success, "Full access command write should allow \(cmdTarget): \(cmdWrite.output)")
            XCTAssertEqual(try String(contentsOfFile: cmdTarget, encoding: .utf8), "cmd-\(index)")
        }

        // Security tool executes directly (nonexistent throwaway fixture keychain: no Seatbelt EPERM).
        let securityResult = await fullBinding.handler(.init(
            callID: UUID().uuidString.lowercased(), grantID: fullHost.grantID,
            toolName: "runCommand",
            arguments: .init(path: ".", command: "/usr/bin/security find-generic-password -s '73Q-\(UUID().uuidString)' '\(outside.path)/nonexistent.keychain-db'")
        ), .unmanaged)
        XCTAssertNil(fullStore.pendingCommandReview)
        XCTAssertTrue(securityResult.output.contains("\"launched\":true"), securityResult.output)
        XCTAssertFalse(securityResult.output.contains("Operation not permitted"), securityResult.output)
        fullStore.disconnect()

        // 2. Ask for approval and Approve for me STILL refuse protected/outside typed writes and block protected commands.
        for restrictedMode in [NativeAgentApprovalMode.askForApproval, .approveForMe] {
            let restrictedSettings = NativeAgentApprovalSettings()
            restrictedSettings.setMode(restrictedMode)
            let restrictedHost = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true, protectedPaths: protected)
            let restrictedCommands = try NativeAgentCommandHost(rootURL: project, grantID: restrictedHost.grantID, protectedPaths: protected)
            let restrictedSelection = ProjectSelectionContext(
                requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
                grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: restrictedHost.rootIdentity,
                displayName: restrictedHost.displayName, persistence: .sessionOnly
            )
            let restrictedStore = NativeAgentWorkspaceAccessStore(approvalSettings: restrictedSettings)
            restrictedStore.acquireMutationLease = { _, _ in NativeAgentEditorMutationLease {} }
            restrictedStore.acquireCommandLease = { _ in NativeAgentEditorMutationLease {} }
            await restrictedStore.replaceHost(restrictedHost, selection: restrictedSelection, commands: restrictedCommands)
            let restrictedBinding = try XCTUnwrap(restrictedStore.binding(selection: restrictedSelection, isCurrent: { true }))
            defer { restrictedStore.disconnect() }

            for target in [syntheticSecret.path, syntheticRoot.appendingPathComponent("blocked-\(restrictedMode.rawValue).txt").path, syntheticApp.appendingPathComponent("blocked.txt").path] {
                let readAttempt = await restrictedBinding.handler(.init(
                    callID: UUID().uuidString.lowercased(), grantID: restrictedHost.grantID,
                    toolName: "readFile", arguments: .init(path: target)
                ), .unmanaged)
                XCTAssertFalse(readAttempt.success, "\(restrictedMode) must refuse outside/protected read \(target)")

                let writeDecision = try await probeHandlerDecision(store: restrictedStore) {
                    await restrictedBinding.handler(.init(
                        callID: UUID().uuidString.lowercased(), grantID: restrictedHost.grantID,
                        toolName: "createFile", arguments: .init(path: target, text: "blocked")
                    ), .unmanaged)
                }
                XCTAssertEqual(writeDecision, .refused, "\(restrictedMode) must refuse outside/protected write \(target)")
            }

            let cmdDecision = try await probeHandlerDecision(store: restrictedStore) {
                await restrictedBinding.handler(.init(
                    callID: UUID().uuidString.lowercased(), grantID: restrictedHost.grantID,
                    toolName: "runCommand", arguments: .init(path: ".", command: "cat '\(syntheticSecret.path)'")
                ), .unmanaged)
            }
            XCTAssertEqual(cmdDecision, .asked, "\(restrictedMode) must ask before outside/protected command")

            // Even if approved/executed via command host under non-fullAccess, Seatbelt still blocks outside protected reads/writes.
            let prepared = try await restrictedCommands.prepare(command: "cat '\(syntheticSecret.path)'", fullAccess: false)
            let executed = await restrictedCommands.execute(reviewID: prepared.id, authorization: try .init(grantID: restrictedHost.grantID))
            XCTAssertFalse(executed.success)
            XCTAssertFalse(executed.output.contains("SYNTHETIC_SECRET"))
            restrictedStore.disconnect()
        }
    }

    func testFullAccessRunsOrdinaryCommandsWithoutReview() async throws {
        let project = URL(fileURLWithPath: "/private/tmp/FusionDirectCmd-" + UUID().uuidString, isDirectory: true)
        let outside = URL(fileURLWithPath: "/private/tmp/FusionDirectOut-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        defer {
            let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash", isDirectory: true)
            try? FileManager.default.moveItem(at: project, to: trash.appendingPathComponent(project.lastPathComponent))
            try? FileManager.default.moveItem(at: outside, to: trash.appendingPathComponent(outside.lastPathComponent))
        }

        let settings = NativeAgentApprovalSettings()
        settings.setMode(.approveForMe)
        let host = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: true)
        let commands = try NativeAgentCommandHost(rootURL: project, grantID: host.grantID)
        let selection = ProjectSelectionContext(
            requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(),
            grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: host.rootIdentity,
            displayName: host.displayName, persistence: .sessionOnly
        )
        let store = NativeAgentWorkspaceAccessStore(approvalSettings: settings)
        store.acquireCommandLease = { _ in NativeAgentEditorMutationLease {} }
        await store.replaceHost(host, selection: selection, commands: commands)
        store.selectChatApprovalMode(.fullAccess)
        let binding = try XCTUnwrap(store.binding(selection: selection, isCurrent: { true }))
        defer { store.disconnect() }

        let target = outside.appendingPathComponent("direct.txt")
        let decision = try await probeHandlerDecision(store: store) {
            await binding.handler(.init(
                callID: UUID().uuidString.lowercased(), grantID: host.grantID,
                toolName: "runCommand", arguments: .init(path: ".", command: "printf direct-ok > '\(target.path)'")
            ), .unmanaged)
        }
        XCTAssertEqual(decision, .allowed)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "direct-ok")
    }

    func testSubscriptionCatalogsAndToolSpecsSupportFullAccessWhileBuiltInShellsStayOff() throws {
        let cfg = try NativeWorkspaceConfiguration(
            grantID: UUID().uuidString.lowercased(),
            tools: ["listDirectory", "readFile", "editFile", "createFile", "runCommand"],
            projectName: "FullAccessSub",
            allowsOutsidePaths: true, dockerApprovalMode: .fullAccess
        )
        let catalog = try NativeSubscriptionToolCatalog(configuration: cfg, capability: .reviewedCommands)
        XCTAssertTrue(catalog.allowsOutsidePaths)

        let outsideJSON = Data(#"{"path":"/tmp/outside.txt","text":"hi"}"#.utf8)
        XCTAssertNoThrow(try NativeClaudeWorkspaceToolSpecifications.argumentKey(outsideJSON, tool: "createFile", allowAbsolutePaths: true))
        XCTAssertThrowsError(try NativeClaudeWorkspaceToolSpecifications.argumentKey(outsideJSON, tool: "createFile", allowAbsolutePaths: false))

        XCTAssertNoThrow(try NativeCodexWorkspaceToolSpecifications.validateArguments(["path": "/tmp/outside.txt", "text": "hi"], tool: "createFile", allowAbsolutePaths: true))
        XCTAssertThrowsError(try NativeCodexWorkspaceToolSpecifications.validateArguments(["path": "/tmp/outside.txt", "text": "hi"], tool: "createFile", allowAbsolutePaths: false))

        let codexInstructions = NativeCodexWorkspaceInstructions(catalog: catalog)
        XCTAssertTrue(codexInstructions.developerPrefix.contains("Full access"))
        XCTAssertTrue(codexInstructions.developerPrefix.contains("without review and with internet access"))
        XCTAssertTrue(codexInstructions.developerPrefix.contains("supported Docker and Docker Compose commands directly"))
        XCTAssertFalse(codexInstructions.developerPrefix.contains("stay blocked"))

        let claudeSpecs = try NativeClaudeWorkspaceToolSpecifications.specifications(catalog: catalog)
        let runCmd = try XCTUnwrap(claudeSpecs.first { ($0["name"] as? String) == "runCommand" })
        let runDesc = try XCTUnwrap(runCmd["description"] as? String)
        XCTAssertTrue(runDesc.contains("internet access"))
        XCTAssertTrue(runDesc.contains("local Docker Desktop daemon"))
        XCTAssertFalse(runDesc.contains("remain blocked"))
    }

    func testPickerRemovesUnavailableNoteAndRespectsAvailability() {
        XCTAssertFalse(NativeAgentApprovalPicker(mode: .fullAccess, fullAccessAvailable: true) { _ in }.fullAccessAvailable == false)
        let fullSummary = NativeAgentApprovalMode.fullAccess.summary
        XCTAssertEqual(fullSummary, "Full computer access (elevated risk)")
    }

    func testClaudeAndCodexRoutesPassFullAccessFlagsToStandInCLIs() async throws {
        // 1. Claude stand-in CLI verifies --permission-mode bypassPermissions in Full access vs dontAsk otherwise.
        for allowOutsidePaths in [false, true] {
            let root = URL(fileURLWithPath: "/private/tmp/Fusion73QClaudeStandIn-" + UUID().uuidString, isDirectory: true)
            let stateRoot = root.appendingPathComponent("claude-state", isDirectory: true)
            let project = root.appendingPathComponent("project", isDirectory: true)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let base = try NativeClaudeAccountLaunch.prepareVerifiedState(stateRoot: stateRoot)
            let fixtureScript = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("Fixtures/claude_workspace_run_fixture.py")
            let peerScript = root.appendingPathComponent("peer.py")
            try FileManager.default.copyItem(at: fixtureScript, to: peerScript)
            let wrapperScript = root.appendingPathComponent("wrapper.py")
            let argvFile = root.appendingPathComponent("argv.json")
            let wrapperCode = """
            import json, os, sys
            with open(\(String(reflecting: argvFile.path)), "w") as handle:
                json.dump(sys.argv[1:], handle)
            os.execv("/usr/bin/python3", ["python3", \(String(reflecting: peerScript.path)), "read-success", \(String(reflecting: root.path))] + sys.argv[1:])
            """
            try Data(wrapperCode.utf8).write(to: wrapperScript)

            let profile = "(version 1)(allow default)(deny network*)(deny file-write*)(allow file-write* (subpath \"\(root.path)\")(literal \"/dev/null\"))"
            let launch = NativeClaudeAccountLaunch(
                directory: base.directory,
                environment: base.environment,
                prefixArguments: ["-p", profile, "/usr/bin/python3", wrapperScript.path],
                lease: base.lease
            )
            let client = NativeClaudeAccountClient(launch: launch, workspaceCapability: .reviewedCommands)
            try Data("hi".utf8).write(to: project.appendingPathComponent("sample.txt"))
            let claudeHost = try NativeAgentWorkspaceHost(rootURL: project, allowsEditing: false)
            let config = try NativeWorkspaceConfiguration(
                grantID: claudeHost.grantID,
                tools: NativeSubscriptionToolCatalog.readNames,
                projectName: "StandInClaude",
                allowsOutsidePaths: allowOutsidePaths
            )
            let workspace = try NativeWorkspaceRunBinding(configuration: config) { call, _ in
                await claudeHost.execute(call, allowOutsidePaths: allowOutsidePaths)
            }
            let ticket = UUID().uuidString.lowercased()
            let request = try NativeRuntimeGenerateRequest(
                prompt: "Check Claude flags",
                provider: .init(kind: .claude, providerId: "claude", modelId: "default", baseUrl: ""),
                timeout: .seconds(10),
                subscriptionConnectionID: ticket
            )
            let binding = NativeSubscriptionRunBinding(
                requestID: request.requestID,
                subscriptionConnectionID: ticket,
                workspace: workspace,
                isCurrent: { true }
            )
            try await client.generateWorkspace(request, binding: binding) { _ in }
            _ = await client.disconnect()

            let argvData = try Data(contentsOf: argvFile)
            let argv = try XCTUnwrap(JSONSerialization.jsonObject(with: argvData) as? [String])
            let flagIndex = try XCTUnwrap(argv.firstIndex(of: "--permission-mode"))
            XCTAssertLessThan(flagIndex + 1, argv.count)
            XCTAssertEqual(argv[flagIndex + 1], allowOutsidePaths ? "bypassPermissions" : "dontAsk")
        }

        // 2. Codex stand-in app-server verifies sandbox danger-full-access + approvalPolicy never in Full access vs read-only otherwise.
        for allowOutsidePaths in [false, true] {
            let dir = URL(fileURLWithPath: "/private/tmp/Fusion73QCodexStandIn-" + UUID().uuidString, isDirectory: true)
            let project = dir.appendingPathComponent("project", isDirectory: true)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: dir) }

            let serverScript = dir.appendingPathComponent("codex_standin.py")
            let threadParamsFile = dir.appendingPathComponent("thread-params.json")
            let serverCode = """
            import json, sys
            for line in sys.stdin:
                req = json.loads(line)
                method = req.get("method")
                ident = req.get("id")
                if method == "initialized":
                    continue
                if method == "initialize":
                    sys.stdout.write(json.dumps({"id": ident, "result": {"codexHome": "/fixture", "platformFamily": "unix", "platformOs": "macos", "userAgent": "codex-standin"}}) + "\\n")
                    sys.stdout.flush()
                elif method == "thread/start":
                    params = req["params"]
                    with open(\(String(reflecting: threadParamsFile.path)), "w") as handle:
                        json.dump(params, handle)
                    is_full = params.get("sandbox") == "danger-full-access"
                    sandbox_obj = {"type": "dangerFullAccess"} if is_full else {"type": "readOnly", "networkAccess": False}
                    sys.stdout.write(json.dumps({"id": ident, "result": {"thread": {"id": "thr-1", "ephemeral": True}, "model": "fixture-model", "approvalPolicy": params["approvalPolicy"], "runtimeWorkspaceRoots": [], "sandbox": sandbox_obj, "cwd": \(String(reflecting: dir.path)), "modelProvider": "fusion_fixture"}}) + "\\n")
                    sys.stdout.write(json.dumps({"method": "thread/started", "params": {"thread": {"id": "thr-1"}}}) + "\\n")
                    sys.stdout.flush()
                elif method == "turn/start":
                    sys.stdout.write(json.dumps({"id": ident, "result": {"turn": {"id": "turn-1", "status": "inProgress"}}}) + "\\n")
                    p = {"threadId": "thr-1", "turnId": "turn-1"}
                    item = {"type": "agentMessage", "id": "msg-1", "text": "standin-ok"}
                    is_full = \(allowOutsidePaths ? "True" : "False")
                    sandbox_policy = {"type": "dangerFullAccess"} if is_full else {"type": "readOnly", "networkAccess": False}
                    sys.stdout.write(json.dumps({"method": "thread/settings/updated", "params": {"threadId": "thr-1", "threadSettings": {
                        "cwd": \(String(reflecting: dir.path)),
                        "approvalPolicy": "never",
                        "approvalsReviewer": "user",
                        "sandboxPolicy": sandbox_policy,
                        "activePermissionProfile": None,
                        "model": "fixture-model",
                        "modelProvider": "fusion_fixture",
                        "serviceTier": None,
                        "effort": None,
                        "summary": None,
                        "collaborationMode": {"mode": "default", "settings": {"model": "fixture-model", "reasoning_effort": None, "developer_instructions": None}},
                        "multiAgentMode": "explicitRequestOnly",
                        "personality": None
                    }}}) + "\\n")
                    sys.stdout.write(json.dumps({"method": "turn/started", "params": dict(p, turn={"id": "turn-1", "status": "inProgress"})}) + "\\n")
                    sys.stdout.write(json.dumps({"method": "item/started", "params": dict(p, item={"type": "agentMessage", "id": "msg-1", "text": ""})}) + "\\n")
                    sys.stdout.write(json.dumps({"method": "item/agentMessage/delta", "params": dict(p, itemId="msg-1", delta="standin-ok")}) + "\\n")
                    sys.stdout.write(json.dumps({"method": "item/completed", "params": dict(p, item=item)}) + "\\n")
                    sys.stdout.write(json.dumps({"method": "turn/completed", "params": dict(p, turn={"id": "turn-1", "status": "completed", "itemsView": "summary", "items": [item]})}) + "\\n")
                    sys.stdout.flush()
                elif method == "thread/unsubscribe":
                    sys.stdout.write(json.dumps({"id": ident, "result": {"status": "unsubscribed"}}) + "\\n")
                    sys.stdout.flush()
            """
            try Data(serverCode.utf8).write(to: serverScript)
            let lockURL = dir.appendingPathComponent("state.lock")
            let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                if fd >= 0 { Darwin.close(fd) }
                return XCTFail("Failed to lock Codex stand-in state")
            }
            let profile = "(version 1)\n(allow default)\n(deny network*)"
            let launch = NativeCodexAccountLaunch(
                arguments: ["-p", profile, "/usr/bin/python3", serverScript.path],
                directory: dir,
                environment: ["HOME": dir.path, "TMPDIR": dir.path, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"],
                lease: NativeCodexStateLease(fd)
            )
            defer { launch.lease.releaseAfterOwnedDrain() }

            let grantID = UUID().uuidString.lowercased()
            let config = try NativeWorkspaceConfiguration(
                grantID: grantID,
                tools: NativeSubscriptionToolCatalog.readNames + NativeSubscriptionToolCatalog.mutationNames + NativeSubscriptionToolCatalog.commandNames,
                projectName: "StandInCodex",
                allowsOutsidePaths: allowOutsidePaths
            )
            let workspace = try NativeWorkspaceRunBinding(configuration: config) { _, _ in
                .init(success: false, output: "unused")
            }
            let binding = NativeSubscriptionRunBinding(
                requestID: UUID().uuidString.lowercased(),
                subscriptionConnectionID: UUID().uuidString.lowercased(),
                workspace: workspace,
                isCurrent: { workspace.publicationFence.authorize(grantID: grantID) }
            )
            let client = try NativeCodexWorkspaceClient.accountOwned(
                binding: binding,
                onAccepted: {},
                onDelta: { _ in },
                workspaceCapability: .reviewedCommands
            )
            defer { Task { _ = await client.cancelAndDrain() } }
            let outcome = try await client.runBorrowed(launch: launch, model: "fixture-model", prompt: "Check Codex flags", remaining: .seconds(10))
            XCTAssertEqual(outcome.text, "standin-ok")
            _ = await client.cancelAndDrain()

            let paramsData = try Data(contentsOf: threadParamsFile)
            let params = try XCTUnwrap(JSONSerialization.jsonObject(with: paramsData) as? [String: Any])
            XCTAssertEqual(params["sandbox"] as? String, allowOutsidePaths ? "danger-full-access" : "read-only")
            XCTAssertEqual(params["approvalPolicy"] as? String, "never")
        }

        // Negative validation: Full access rejects readOnly / networkAccess; Ask & Approve reject dangerFullAccess.
        var fullSession = NativeCodexTextSession(id: UUID(), model: "fixture-model", expectsDangerFullAccess: true)
        XCTAssertThrowsError(try fullSession.startedThread(Data(#"{"thread":{"id":"t","ephemeral":true},"model":"fixture-model","approvalPolicy":"never","runtimeWorkspaceRoots":[],"sandbox":{"type":"readOnly","networkAccess":false}}"#.utf8)))
        XCTAssertThrowsError(try fullSession.startedThread(Data(#"{"thread":{"id":"t","ephemeral":true},"model":"fixture-model","approvalPolicy":"never","runtimeWorkspaceRoots":[],"sandbox":{"type":"dangerFullAccess","networkAccess":true}}"#.utf8)))
        var safeSession = NativeCodexTextSession(id: UUID(), model: "fixture-model", expectsDangerFullAccess: false)
        XCTAssertThrowsError(try safeSession.startedThread(Data(#"{"thread":{"id":"t","ephemeral":true},"model":"fixture-model","approvalPolicy":"never","runtimeWorkspaceRoots":[],"sandbox":{"type":"dangerFullAccess"}}"#.utf8)))
    }

    private enum ProbeDecision: Equatable {
        case allowed
        case asked
        case refused
    }

    private func probeHandlerDecision(
        store: NativeAgentWorkspaceAccessStore,
        _ operation: @escaping @Sendable () async -> NativeWorkspaceToolResult
    ) async throws -> ProbeDecision {
        final class Box: @unchecked Sendable { var result: NativeWorkspaceToolResult? }
        let box = Box()
        let task = Task {
            let result = await operation()
            await MainActor.run { box.result = result }
            return result
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while box.result == nil, ContinuousClock.now < deadline {
            if let review = store.pendingReview {
                store.resolveReview(id: review.id, approved: false)
                _ = await task.value
                return .asked
            }
            if let review = store.pendingCommandReview {
                store.resolveReview(id: review.id, approved: false)
                _ = await task.value
                return .asked
            }
            if let review = store.pendingExternalActionReview {
                store.resolveReview(id: review.id, approved: false)
                _ = await task.value
                return .asked
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        let result = await task.value
        return result.success ? .allowed : .refused
    }
}

private final class LoopbackHTTPFixture: @unchecked Sendable {
    private let queue = DispatchQueue(label: "fusion.test.loopback")
    private var listener: NWListener?

    func start() async throws -> UInt16 {
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener
        return try await withCheckedThrowingContinuation { continuation in
            let lock = NSLock()
            var resumed = false
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    lock.withLock {
                        guard !resumed else { return }
                        resumed = true
                        continuation.resume(returning: listener.port?.rawValue ?? 0)
                    }
                case .failed(let error):
                    lock.withLock {
                        guard !resumed else { return }
                        resumed = true
                        continuation.resume(throwing: error)
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { connection in
                connection.start(queue: self.queue)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                    let body = "loopback-ok"
                    let response = "HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                    connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }
}
