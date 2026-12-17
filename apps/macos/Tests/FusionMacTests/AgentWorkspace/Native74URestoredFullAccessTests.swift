import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class Native74URestoredFullAccessTests: XCTestCase {
    func test75MAskRestoresScopedToolsFromWorkingBookmarkAfterNarrowedReceipt() async throws {
        try await assert75EDurableCapabilities(.askForApproval)
    }

    func test75MApproveRestoresScopedToolsFromWorkingBookmarkAfterNarrowedReceipt() async throws {
        try await assert75EDurableCapabilities(.approveForMe)
    }

    func test75MFullUsesAskFallbackAfterNarrowedReceiptWithoutRevivingFullAuthority() async throws {
        try await assert75EDurableCapabilities(.fullAccess)
    }

    private func assert75EDurableCapabilities(_ mode: NativeAgentApprovalMode) async throws {
        let h = try await Restored74UFixture.make()
        defer { h.dispose() }
        try await h.rememberProjectAndMode(nil)
        let granting = try await h.launch()
        try await grant75E(mode, fixture: h, launch: granting, editing: true, commands: true)
        XCTAssertTrue(granting.workspace.agentAccess(for: granting.paneID).allowsEditing)
        XCTAssertTrue(granting.workspace.agentAccess(for: granting.paneID).allowsCommands)
        await granting.close()

        let restored = try await h.launch()
        let access = restored.workspace.agentAccess(for: restored.paneID)
        XCTAssertEqual(restored.workspace.chatApprovalMode(for: restored.paneID), mode)
        XCTAssertTrue(access.allowsEditing, "Exact editing consent must survive a fresh store in \(mode)")
        XCTAssertTrue(access.allowsCommands, "Exact command consent must survive a fresh store in \(mode)")
        XCTAssertEqual(restored.pickerCount, 0)
        let prior = try restored.binding()
        // A legacy narrow receipt still replaces Full proof. On a later launch,
        // the working project bookmark independently admits only scoped tools.
        try await grant75E(mode, fixture: h, launch: restored, editing: false, commands: false)
        XCTAssertFalse(restored.workspace.agentAccess(for: restored.paneID).allowsEditing)
        XCTAssertFalse(restored.workspace.agentAccess(for: restored.paneID).allowsCommands)
        XCTAssertFalse(prior.publicationFence.authorize(grantID: prior.configuration.grantId))
        await restored.close()

        let narrowed = try await h.launch()
        XCTAssertEqual(narrowed.workspace.chatApprovalMode(for: narrowed.paneID), mode)
        XCTAssertTrue(narrowed.workspace.agentAccess(for: narrowed.paneID).isEnabled(for: narrowed.owner.selection))
        XCTAssertTrue(narrowed.workspace.agentAccess(for: narrowed.paneID).allowsEditing)
        XCTAssertTrue(narrowed.workspace.agentAccess(for: narrowed.paneID).allowsCommands)
        XCTAssertEqual(narrowed.workspace.agentAccess(for: narrowed.paneID).approvalMode,
                       mode == .fullAccess ? .askForApproval : mode)
        XCTAssertNotEqual(try narrowed.binding().configuration.allowsOutsidePaths, true)
        if mode == .fullAccess {
            XCTAssertFalse(narrowed.workspace.chatApprovalPreferences.hasGrantedFullAccess(for: h.key, project: h.reference))
        }
        XCTAssertEqual(narrowed.pickerCount, 0)
        await narrowed.close()
    }

    func test75EAskLostGrantBlocksSendAndRegrantsTheSameMode() async throws {
        try await assert75ELostGrant(.askForApproval)
    }

    func test75EApproveLostGrantBlocksSendAndRegrantsTheSameMode() async throws {
        try await assert75ELostGrant(.approveForMe)
    }

    func test75EFullLostGrantBlocksSendAndRegrantsTheSameMode() async throws {
        try await assert75ELostGrant(.fullAccess)
    }

    private func assert75ELostGrant(_ mode: NativeAgentApprovalMode) async throws {
        let h = try await Restored74UFixture.make()
        defer { h.dispose() }
        try await h.rememberProjectAndMode(nil)
        let granting = try await h.launch()
        try await grant75E(mode, fixture: h, launch: granting, editing: true, commands: true)
        await granting.close()
        let stale = Restored74ULiveBookmarkLoss()
        let launch = try await h.launch(bookmarks: .init(liveLoss: stale))
        let pane = try XCTUnwrap(launch.workspace.chatStore(for: launch.paneID))
        pane.draft = "Keep this exact 75E follow-up"
        stale.invalidate()
        try await launch.service.closeWindow(launch.owner.windowID)
        let reopened = await launch.owner.restoreProject(h.reference)
        XCTAssertFalse(reopened)
        try await launch.settle(threadID: h.threadID)
        let loss = try XCTUnwrap(launch.workspace.lostChatProjectAccess(for: pane))
        XCTAssertEqual(loss.mode, mode)
        XCTAssertFalse(launch.workspace.canSubmitChat(from: pane.paneID))
        XCTAssertEqual(launch.workspace.chatSendUnavailableReason(from: pane.paneID), loss.message)
        XCTAssertFalse(pane.send())
        XCTAssertEqual(pane.draft, "Keep this exact 75E follow-up")
        XCTAssertTrue(h.library.thread(id: h.threadID)?.messages.isEmpty == true)

        launch.workspace.projectToolsPickerOverride = nil
        let configure = launch.workspace.chatAccess.configure
        launch.workspace.chatAccess.configure = { access in
            configure(access)
            access.folderChoiceOverride = { done in done(h.project) }
        }
        launch.workspace.chatAccess.session(for: h.key).folderChoiceOverride = { done in done(h.project) }
        launch.workspace.regrantLostProjectAccess(from: pane, loss: loss)
        let request = try XCTUnwrap(launch.owner.requestID)
        launch.owner.pickerCompleted(.success([h.project]), request: request)
        stale.resolveFreshBookmark()
        launch.owner.confirmConsent()
        await launch.owner.waitForOpening()
        try await launch.settle(threadID: h.threadID)
        XCTAssertEqual(launch.workspace.chatApprovalMode(for: launch.paneID), mode)
        XCTAssertNil(launch.workspace.lostChatProjectAccess(for: pane))
        XCTAssertTrue(launch.workspace.agentAccess(for: launch.paneID).allowsEditing)
        XCTAssertTrue(launch.workspace.agentAccess(for: launch.paneID).allowsCommands)
        XCTAssertEqual(pane.draft, "Keep this exact 75E follow-up")
        await launch.close()
    }

    func test75EGrantProofRejectsCopiedMalformedMismatchedAndCanonicalModeChanges() async throws {
        for mode in NativeAgentApprovalMode.allCases {
            let h = try await Restored74UFixture.make()
            defer { h.dispose() }
            try await h.rememberProjectAndMode(nil)
            let launch = try await h.launch()
            try await grant75E(mode, fixture: h, launch: launch, editing: true, commands: true)
            let selection = try XCTUnwrap(launch.owner.selection)
            let resolved = await launch.owner.rememberedAgentProject(for: selection)
            let project = try XCTUnwrap(resolved)
            let preferences = NativeChatApprovalPreferences(defaults: h.defaults)
            let data = try XCTUnwrap(h.defaults.data(forKey: h.projectGrantKey))
            XCTAssertEqual(preferences.restoredProjectGrant(project, for: h.key, mode: mode), .readWriteCommands)

            let sibling = NativeChatModelSelectionKey(ownerID: h.ownerID, threadID: UUID())
            let siblingStorage = "fusion.native.chatProjectGrant.v1.\(sibling.owner).\(sibling.thread)"
            if mode == .fullAccess { preferences.confirmFullAccess(for: sibling) }
            else { preferences.select(mode, for: sibling) }
            h.defaults.set(data, forKey: siblingStorage)
            XCTAssertNil(preferences.restoredProjectGrant(project, for: sibling, mode: mode), "Receipt binds the exact chat")

            var receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            receipt["binding"] = "different-project-binding:" + h.reference.key
            h.defaults.set(try JSONSerialization.data(withJSONObject: receipt), forKey: h.projectGrantKey)
            XCTAssertNil(preferences.restoredProjectGrant(project, for: h.key, mode: mode))
            XCTAssertTrue(preferences.hasStoredProjectGrant(for: h.key), "Mismatched proof still requires visible recovery")

            // Even a valid historical Full pin cannot override a malformed
            // newer receipt: it could have replaced the broad grant with reads.
            h.defaults.set(project.binding, forKey: h.projectBindingKey)
            h.defaults.set(Data("malformed".utf8), forKey: h.projectGrantKey)
            XCTAssertNil(preferences.savedProjectGrant(for: h.key, project: h.reference, mode: mode))
            XCTAssertNil(preferences.restoredProjectGrant(project, for: h.key, mode: mode))
            h.defaults.set(data, forKey: h.projectGrantKey)
            h.defaults.set("invalid-mode", forKey: "fusion.native.chatApprovalMode.v1.\(h.key.owner).\(h.key.thread)")
            XCTAssertNil(preferences.restoredProjectGrant(project, for: h.key, mode: mode), "Cached mode cannot override canonical proof")
            await launch.close()
        }
    }

    private func grant75E(_ mode: NativeAgentApprovalMode, fixture h: Restored74UFixture,
                         launch: Restored74ULaunch, editing: Bool, commands: Bool) async throws {
        let pane = try XCTUnwrap(launch.workspace.chatStore(for: launch.paneID))
        launch.workspace.chooseChatApprovalMode(mode, paneID: pane.paneID, threadID: h.threadID,
            selectionGeneration: pane.selectionGeneration)
        if let confirmation = launch.workspace.pendingFullAccessConfirmation {
            launch.workspace.confirmFullAccess(confirmation)
            launch.workspace.fullAccessWarningDidDismiss(paneID: pane.paneID)
        }
        try await launch.settle(threadID: h.threadID)
        launch.workspace.projectToolsPickerOverride = nil
        launch.workspace.chatAccess.session(for: h.key).folderChoiceOverride = { done in done(h.project) }
        launch.workspace.enableAgentAccess(paneID: pane.paneID, threadID: h.threadID,
            selectionGeneration: pane.selectionGeneration, allowEditing: editing, allowCommands: commands)
        try await launch.settle(threadID: h.threadID)
    }

    func test75CLostBookmarkBlocksSendInBothFullAccessChatsAndRegrantsTheSameMode() async throws {
        let h = try await Restored74UFixture.make()
        defer { h.dispose() }
        try await h.rememberProjectAndMode(.fullAccess)
        let sibling = try await h.library.createThread(project: h.reference)
        let stale = Restored74ULiveBookmarkLoss()
        let launch = try await h.launch(bookmarks: .init(liveLoss: stale), runCommand: true)
        let firstBinding = try launch.binding()
        XCTAssertTrue(firstBinding.configuration.tools.contains("runCommand"))

        launch.workspace.selectChat(threadID: sibling.id)
        try await launch.settle(threadID: sibling.id)
        let siblingPane = try XCTUnwrap(launch.workspace.chatStore(for: launch.paneID))
        launch.workspace.projectToolsPickerOverride = nil
        let siblingKey = NativeChatModelSelectionKey(ownerID: h.ownerID, threadID: sibling.id)
        launch.workspace.chatAccess.session(for: siblingKey).folderChoiceOverride = { done in done(h.project) }
        launch.workspace.chooseChatApprovalMode(.fullAccess, paneID: siblingPane.paneID, threadID: sibling.id,
            selectionGeneration: siblingPane.selectionGeneration)
        launch.workspace.confirmFullAccess(try XCTUnwrap(launch.workspace.pendingFullAccessConfirmation))
        launch.workspace.fullAccessWarningDidDismiss(paneID: siblingPane.paneID)
        try await launch.settle(threadID: sibling.id)
        let siblingBinding = try launch.binding()
        XCTAssertTrue(siblingBinding.configuration.tools.contains("runCommand"))
        XCTAssertEqual(launch.workspace.effectiveProjectApprovalMode(for: siblingPane), .fullAccess)

        stale.invalidate()
        // The OS scope is gone and the stale bookmark cannot reopen it.
        // A still-cached ProjectSelectionContext must not authorize another turn.
        try await launch.service.closeWindow(launch.owner.windowID)
        let restored = await launch.owner.restoreProject(h.reference)
        XCTAssertFalse(restored)
        for threadID in [sibling.id, h.threadID] {
            launch.workspace.selectChat(threadID: threadID)
            try await launch.settle(threadID: threadID)
            let pane = try XCTUnwrap(launch.workspace.chatStore(for: launch.paneID))
            pane.draft = "Keep this exact follow-up"
            XCTAssertNil(launch.workspace.effectiveProjectApprovalMode(for: pane))
            XCTAssertFalse(launch.workspace.canSubmitChat(from: pane.paneID))
            XCTAssertEqual(launch.workspace.chatSendUnavailableReason(from: pane.paneID),
                "Folder unavailable. Reconnect project to continue.")
            launch.workspace.sendChat(from: pane.paneID)
            XCTAssertFalse(pane.send(), "Direct Send also blocks before reserving a request")
            XCTAssertEqual(pane.draft, "Keep this exact follow-up")
            XCTAssertTrue(h.library.thread(id: threadID)?.messages.isEmpty == true)
        }

        let pane = try XCTUnwrap(launch.workspace.chatStore(for: launch.paneID))
        let loss = try XCTUnwrap(launch.workspace.lostChatProjectAccess(for: pane))
        launch.workspace.regrantLostProjectAccess(from: pane, loss: loss)
        let wrongRequest = try XCTUnwrap(launch.owner.requestID)
        launch.owner.pickerCompleted(.success([h.root]), request: wrongRequest)
        XCTAssertFalse(launch.owner.isShowingConsent)
        try await launch.settle(threadID: h.threadID)
        XCTAssertEqual(launch.workspace.lostChatProjectAccess(for: pane), loss)

        launch.workspace.regrantLostProjectAccess(from: pane, loss: loss)
        let request = try XCTUnwrap(launch.owner.requestID)
        launch.owner.pickerCompleted(.success([h.project]), request: request)
        stale.resolveFreshBookmark()
        launch.owner.confirmConsent()
        await launch.owner.waitForOpening()
        try await launch.settle(threadID: h.threadID)
        XCTAssertEqual(launch.workspace.effectiveProjectApprovalMode(for: pane), .fullAccess)
        XCTAssertNil(launch.workspace.lostChatProjectAccess(for: pane))
        XCTAssertTrue(launch.workspace.canSubmitChat(from: pane.paneID))
        XCTAssertEqual(pane.draft, "Keep this exact follow-up")
        let rebound = try launch.binding()
        XCTAssertEqual(rebound.configuration.allowsOutsidePaths, true)
        let command = await launch.call(rebound, "runCommand", .init(path: ".", command: "printf regained"))
        XCTAssertTrue(command.success, command.output)
        XCTAssertEqual(launch.reviewCount, 0)

        launch.workspace.selectChat(threadID: sibling.id)
        try await launch.settle(threadID: sibling.id)
        let siblingAfter = try XCTUnwrap(launch.workspace.chatStore(for: launch.paneID))
        if launch.workspace.effectiveProjectApprovalMode(for: siblingAfter) != .fullAccess {
            // A replacement bookmark supplies scoped Ask tools, not the first
            // chat's Full receipt. This confirmed sibling explicitly pins it.
            XCTAssertEqual(launch.workspace.effectiveProjectApprovalMode(for: siblingAfter), .askForApproval)
            XCTAssertNotEqual(try launch.binding().configuration.allowsOutsidePaths, true)
            launch.workspace.chooseChatApprovalMode(.fullAccess, paneID: launch.paneID, threadID: sibling.id,
                selectionGeneration: siblingAfter.selectionGeneration)
            try await launch.settle(threadID: sibling.id)
        }
        XCTAssertEqual(launch.workspace.effectiveProjectApprovalMode(for: siblingAfter), .fullAccess)
        let siblingRebound = try launch.binding()
        XCTAssertNotEqual(siblingRebound.configuration.grantId, rebound.configuration.grantId)
        XCTAssertEqual(siblingRebound.configuration.allowsOutsidePaths, true)
        await launch.close()
    }

    func test75CCancelledProjectPickerRevalidatesTheSameFullGrantWithoutAnotherPrompt() async throws {
        let h = try await Restored74UFixture.make()
        defer { h.dispose() }
        try await h.rememberProjectAndMode(.fullAccess)
        let launch = try await h.launch()
        let prior = try XCTUnwrap(launch.owner.selection)
        let original = try launch.binding()
        XCTAssertTrue(original.configuration.tools.contains("runCommand"))
        let request = try XCTUnwrap(launch.owner.chooseFolder())
        launch.owner.pickerCancelled(request: request)
        try await launch.settle(threadID: h.threadID)
        let pane = try XCTUnwrap(launch.workspace.chatStore(for: launch.paneID))
        XCTAssertEqual(launch.owner.selection, prior)
        XCTAssertEqual(launch.workspace.effectiveProjectApprovalMode(for: pane), .fullAccess)
        XCTAssertTrue(try launch.binding().configuration.tools.contains("runCommand"))
        XCTAssertEqual(launch.pickerCount, 0)
        await launch.close()
    }

    func test75CRestoredConfirmedFullRunsGitAddAndCommitWithoutAnotherPickerOrReview() async throws {
        let h = try await Restored74UFixture.make()
        defer { h.dispose() }
        try await h.rememberProjectAndMode(.fullAccess)
        // Reopen using the exact canonical chat/project binding persisted by
        // the real picker path, as an installed restart will do.
        let first = try await h.launch()
        XCTAssertFalse(try XCTUnwrap(h.defaults.string(forKey: h.projectBindingKey)).isEmpty)
        await first.close()

        // A minimal synthetic repository needs no Git configuration writes.
        for directory in [".git/objects", ".git/refs/heads"] {
            try FileManager.default.createDirectory(at: h.project.appendingPathComponent(directory),
                withIntermediateDirectories: true)
        }
        try Data("ref: refs/heads/main\n".utf8).write(to: h.project.appendingPathComponent(".git/HEAD"))
        try Data("synthetic change\n".utf8).write(to: h.project.appendingPathComponent("fixture.txt"))
        let launch = try await h.launch(runCommand: true)
        let binding = try launch.binding()
        XCTAssertEqual(launch.workspace.agentAccess(for: launch.paneID).approvalMode, .fullAccess)
        XCTAssertEqual(binding.configuration.allowsOutsidePaths, true,
                       "The displayed Full access mode must match the restored tool projection")
        let command = #"""
        export HOME="$PWD" CFFIXED_USER_HOME="$PWD" XDG_CONFIG_HOME="$PWD" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_AUTHOR_NAME=FusionFixture GIT_AUTHOR_EMAIL=fixture@example.invalid GIT_COMMITTER_NAME=FusionFixture GIT_COMMITTER_EMAIL=fixture@example.invalid
        /Applications/Xcode.app/Contents/Developer/usr/bin/git -c core.hooksPath=/dev/null add -- fixture.txt && /Applications/Xcode.app/Contents/Developer/usr/bin/git -c core.hooksPath=/dev/null -c commit.gpgsign=false commit --quiet -m restored-full-proof && /Applications/Xcode.app/Contents/Developer/usr/bin/git rev-parse --verify HEAD > proof-head.txt
        """#
        let result = await launch.call(binding, "runCommand", .init(path: ".", command: command))
        XCTAssertTrue(result.success, result.output)
        if result.success {
            let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
            XCTAssertEqual(receipt["exitCode"] as? Int, 0)
            XCTAssertEqual(receipt["launched"] as? Bool, true)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.project.appendingPathComponent(".git/index").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.project.appendingPathComponent(".git/refs/heads/main").path))
        XCTAssertEqual((try? String(contentsOf: h.project.appendingPathComponent("proof-head.txt"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines).count, 40)
        XCTAssertEqual(launch.pickerCount, 0)
        XCTAssertEqual(launch.reviewCount, 0)
        XCTAssertEqual(launch.commandLeases, 1)
        await launch.close()
    }

    func test75MUnpinnedLegacyFullUsesAskUntilExplicitSelectionPinsOpenFolder() async throws {
        let h = try await Restored74UFixture.make()
        defer { h.dispose() }
        try await h.rememberProjectAndMode(.fullAccess)
        h.defaults.removeObject(forKey: h.projectBindingKey)
        let launch = try await h.launch()
        let access = launch.workspace.agentAccess(for: launch.paneID)
        XCTAssertEqual(launch.workspace.chatApprovalMode(for: launch.paneID), .fullAccess)
        XCTAssertTrue(access.allowsEditing)
        XCTAssertTrue(access.allowsCommands)
        XCTAssertEqual(access.approvalMode, .askForApproval)
        XCTAssertNil(h.defaults.object(forKey: h.projectBindingKey), "Restoration must not invent a missing project proof")
        XCTAssertNil(h.defaults.object(forKey: h.projectGrantKey))
        let binding = try launch.binding()
        XCTAssertNotEqual(binding.configuration.allowsOutsidePaths, true)
        XCTAssertTrue(binding.configuration.tools.contains("createFile"))
        XCTAssertTrue(binding.configuration.tools.contains("runCommand"))
        let chat = try XCTUnwrap(launch.workspace.chatStore(for: launch.paneID))
        XCTAssertEqual(launch.workspace.effectiveProjectApprovalMode(for: chat), .askForApproval)
        XCTAssertNil(launch.workspace.lostChatProjectAccess(for: chat))
        let selection = try XCTUnwrap(launch.owner.selection)
        launch.workspace.chooseChatApprovalMode(.fullAccess, paneID: launch.paneID, threadID: h.threadID,
            selectionGeneration: chat.selectionGeneration)
        try await launch.settle(threadID: h.threadID)
        XCTAssertEqual(launch.pickerCount, 0, "The verified open folder needs no second selection")
        XCTAssertEqual(launch.owner.selection, selection)
        XCTAssertFalse(binding.publicationFence.authorize(grantID: binding.configuration.grantId))
        XCTAssertEqual(try launch.binding().configuration.allowsOutsidePaths, true)
        let resolved = await launch.owner.rememberedAgentProject(for: selection)
        XCTAssertTrue(launch.workspace.chatApprovalPreferences.restoreFullAccessProject(try XCTUnwrap(resolved), for: h.key))
        await launch.close()
    }

    func test75CChangedCanonicalProofDeniesPreviouslyCapturedRestoredCommands() async throws {
        for change in ["confirmation", "selection", "project-binding"] {
            let h = try await Restored74UFixture.make()
            defer { h.dispose() }
            try await h.rememberProjectAndMode(.fullAccess)
            let launch = try await h.launch(runCommand: true)
            let binding = try launch.binding()
            switch change {
            case "confirmation":
                h.defaults.set(false, forKey: "fusion.native.chatFullAccessConfirmed.v1.\(h.key.owner).\(h.key.thread)")
            case "selection":
                h.defaults.set(NativeAgentApprovalMode.askForApproval.rawValue,
                    forKey: "fusion.native.chatApprovalMode.v1.\(h.key.owner).\(h.key.thread)")
            default: h.defaults.set("different-project-binding", forKey: h.projectBindingKey)
            }
            let access = launch.workspace.agentAccess(for: launch.paneID)
            XCTAssertFalse(access.allowsEditing, change)
            XCTAssertFalse(access.allowsCommands, change)
            let result = await launch.call(binding, "runCommand", .init(path: ".", command: "printf denied > stale-proof.txt"))
            XCTAssertFalse(result.success, change)
            XCTAssertEqual(launch.commandLeases, 0, change)
            XCTAssertEqual(launch.reviewCount, 0, change)
            XCTAssertFalse(FileManager.default.fileExists(atPath: h.project.appendingPathComponent("stale-proof.txt").path))
            await launch.close()
        }
    }

    func test75CReplacingRestoredRootPreventsNativeCommandLaunch() async throws {
        for replacementExists in [false, true] {
            let h = try await Restored74UFixture.make()
            defer { h.dispose() }
            try await h.rememberProjectAndMode(.fullAccess)
            let launch = try await h.launch(runCommand: true)
            let binding = try launch.binding()
            let authorityIsCurrent = launch.workspace.agentAccess(for: launch.paneID).captureSendAuthority()
            let pin = h.defaults.string(forKey: h.projectBindingKey)
            let moved = h.root.appendingPathComponent("original-project")
            try FileManager.default.moveItem(at: h.project, to: moved)
            if replacementExists {
                try FileManager.default.createDirectory(at: h.project, withIntermediateDirectories: false)
            }
            let result = await launch.call(binding, "runCommand", .init(path: ".", command: "printf denied > stale-root.txt"))
            XCTAssertFalse(result.success)
            XCTAssertEqual(launch.commandLeases, 0)
            XCTAssertFalse(launch.workspace.agentAccess(for: launch.paneID).allowsCommands)
            XCTAssertFalse(launch.workspace.agentAccess(for: launch.paneID).allowsEditing)
            XCTAssertFalse(authorityIsCurrent())
            XCTAssertFalse(binding.publicationFence.authorize(grantID: binding.configuration.grantId),
                           "replacement=\(replacementExists), result=\(result.output)")
            XCTAssertTrue(launch.workspace.agentAccessError(for: launch.paneID)?.contains("project folder changed") == true,
                          "replacement=\(replacementExists), result=\(result.output)")
            XCTAssertEqual(launch.workspace.chatApprovalMode(for: launch.paneID), .fullAccess,
                           "The failed session must not rewrite the user's saved choice")
            XCTAssertEqual(h.defaults.string(forKey: h.projectBindingKey), pin)
            for root in [h.project, moved] {
                XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("stale-root.txt").path))
            }
            await launch.close()
        }
    }

    func testFreshWorkspaceRestoresConfirmedChatsEditAndCommandAuthorizationWithoutPicker() async throws {
        let h = try await Restored74UFixture.make()
        defer { h.dispose() }
        try await h.rememberProjectAndMode(.fullAccess)
        let launch = try await h.launch(runCommand: true)
        let access = launch.workspace.agentAccess(for: launch.paneID)
        let binding = try launch.binding()

        XCTAssertEqual(launch.workspace.chatApprovalMode(for: launch.paneID), .fullAccess)
        XCTAssertTrue(access.allowsEditing)
        XCTAssertTrue(access.allowsCommands)
        XCTAssertTrue(binding.configuration.tools.contains("createFile"))
        XCTAssertTrue(binding.configuration.tools.contains("runCommand"))
        let edited = await launch.call(binding, "createFile", .init(path: "restored.txt", text: "restored consent"))
        XCTAssertTrue(edited.success, edited.output)
        XCTAssertEqual(try? String(contentsOf: h.project.appendingPathComponent("restored.txt"), encoding: .utf8),
                       "restored consent")
        let command = await launch.call(binding, "runCommand", .init(path: ".", command: "printf restored"))
        XCTAssertTrue(command.success, command.output)
        let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(command.output.utf8)) as? [String: Any])
        XCTAssertEqual(receipt["output"] as? String, "restored")
        XCTAssertEqual(receipt["exitCode"] as? Int, 0)
        XCTAssertEqual(receipt["launched"] as? Bool, true)
        XCTAssertEqual(launch.mutationLeases, 1)
        XCTAssertEqual(launch.commandLeases, 1)
        XCTAssertEqual(launch.pickerCount, 0)
        XCTAssertEqual(launch.reviewCount, 0)
        XCTAssertFalse(launch.owner.isChoosingFolder)
        await launch.close()
    }

    func testSelectingConfirmedChatAfterSiblingRestoresSameFolderDoesNotNeedAnotherPicker() async throws {
        let h = try await Restored74UFixture.make()
        defer { h.dispose() }
        try await h.rememberProjectAndMode(.fullAccess)
        let sibling = try await h.library.createThread(project: h.reference)
        let launch = try await h.launch(threadID: sibling.id)
        XCTAssertTrue(launch.workspace.agentAccess(for: launch.paneID).allowsEditing)
        XCTAssertTrue(launch.workspace.agentAccess(for: launch.paneID).allowsCommands)
        XCTAssertEqual(launch.workspace.agentAccess(for: launch.paneID).approvalMode, .askForApproval)
        XCTAssertNotEqual(try launch.binding().configuration.allowsOutsidePaths, true)
        let restoredSelection = try XCTUnwrap(launch.owner.selection)

        launch.workspace.selectChat(threadID: h.threadID)
        try await launch.settle(threadID: h.threadID)
        XCTAssertEqual(launch.owner.selection, restoredSelection)
        let binding = try launch.binding()
        XCTAssertTrue(binding.configuration.tools.contains("createFile"))
        XCTAssertTrue(binding.configuration.tools.contains("runCommand"))
        let result = await launch.call(binding, "createFile", .init(path: "after-sibling.txt", text: "own consent"))
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(launch.pickerCount, 0)
        await launch.close()
    }

    func test75MAskApproveDefaultAndLegacyModesRestoreScopedToolsWithoutFullAuthority() async throws {
        for mode in ["ask", "approve", "default-full", "legacy", "unconfirmed"] {
            let h = try await Restored74UFixture.make()
            defer { h.dispose() }
            try await h.rememberProjectAndMode(mode == "ask" ? .askForApproval : mode == "approve" ? .approveForMe : nil)
            if mode == "default-full" { NativeAgentApprovalSettings(defaults: h.defaults).setMode(.fullAccess) }
            if mode == "legacy" || mode == "unconfirmed" {
                h.defaults.set(mode == "legacy" ? "fullAccess" : NativeAgentApprovalMode.fullAccess.rawValue,
                    forKey: "fusion.native.chatApprovalMode.v1.\(h.key.owner).\(h.key.thread)")
            }
            let launch = try await h.launch()
            let access = launch.workspace.agentAccess(for: launch.paneID)
            XCTAssertTrue(access.allowsEditing, mode)
            XCTAssertTrue(access.allowsCommands, mode)
            XCTAssertNotEqual(access.approvalMode, .fullAccess, mode)
            XCTAssertFalse(launch.workspace.chatApprovalPreferences.hasConfirmedFullAccess(for: h.key), mode)
            let binding = try launch.binding()
            XCTAssertNotEqual(binding.configuration.allowsOutsidePaths, true, mode)
            XCTAssertTrue(binding.configuration.tools.contains("runCommand"), mode)
            let result = await launch.call(binding, "createFile", .init(path: "scoped.txt", text: mode),
                                           approveReview: true)
            XCTAssertTrue(result.success, mode + ": " + result.output)
            XCTAssertEqual(launch.reviewCount, access.approvalMode == .askForApproval ? 1 : 0, mode)
            XCTAssertEqual(try String(contentsOf: h.project.appendingPathComponent("scoped.txt"), encoding: .utf8), mode)
            XCTAssertEqual(launch.mutationLeases, 1, mode)
            XCTAssertEqual(launch.pickerCount, 0, mode)
            await launch.close()
        }
    }

    func testStaleMovedReplacedRemovedAndLegacyBookmarksNeverRestoreMutationAuthority() async throws {
        for change in ["stale", "moved", "replaced", "removed", "legacy-identity"] {
            let h = try await Restored74UFixture.make()
            defer { h.dispose() }
            try await h.rememberProjectAndMode(.fullAccess)
            if change == "moved" || change == "replaced" {
                try FileManager.default.moveItem(at: h.project, to: h.root.appendingPathComponent("moved-project"))
            }
            if change == "replaced" {
                try FileManager.default.createDirectory(at: h.project, withIntermediateDirectories: false)
            }
            if change == "removed" { try FileManager.default.trashItem(at: h.project, resultingItemURL: nil) }
            let bookmarks = Restored74UBookmarks(stale: change == "stale", omitIdentity: change == "legacy-identity")
            let launch = try await h.launch(bookmarks: bookmarks)
            let access = launch.workspace.agentAccess(for: launch.paneID)
            XCTAssertFalse(access.allowsEditing, change)
            XCTAssertFalse(access.allowsCommands, change)
            if let selection = launch.owner.selection,
               let binding = try access.binding(selection: selection, isCurrent: { true }) {
                let denied = await launch.call(binding, "createFile", .init(path: "denied.txt", text: change))
                XCTAssertFalse(denied.success, change)
            }
            XCTAssertEqual(launch.mutationLeases, 0, change)
            XCTAssertEqual(launch.commandLeases, 0, change)
            XCTAssertEqual(launch.pickerCount, 0, change)
            let chat = try XCTUnwrap(launch.workspace.chatStore(for: launch.paneID))
            chat.draft = "Keep the unavailable project's draft"
            let loss = try XCTUnwrap(launch.workspace.lostChatProjectAccess(for: chat), change)
            XCTAssertFalse(launch.workspace.canSubmitChat(from: chat.paneID), change)
            XCTAssertFalse(chat.send(), change)
            XCTAssertEqual(chat.draft, "Keep the unavailable project's draft", change)
            launch.workspace.regrantLostProjectAccess(from: chat, loss: loss)
            XCTAssertTrue(launch.owner.isChoosingFolder, change)
            XCTAssertTrue(launch.owner.isChatAgentFolderConsent, change)
            launch.owner.pickerCancelled(request: try XCTUnwrap(launch.owner.requestID))
            await launch.close()
        }
    }

    func test75MSwitchingAwayFromFullRevokesCapturedBindingAndRestoresOnlyScopedTools() async throws {
        let h = try await Restored74UFixture.make()
        defer { h.dispose() }
        try await h.rememberProjectAndMode(.fullAccess)
        let launch = try await h.launch()
        let old = try launch.binding()
        XCTAssertTrue(old.configuration.tools.contains("runCommand"))
        let chat = try XCTUnwrap(launch.workspace.chatStore(for: launch.paneID))
        launch.workspace.chooseChatApprovalMode(.askForApproval, paneID: launch.paneID, threadID: h.threadID,
            selectionGeneration: chat.selectionGeneration)
        XCTAssertFalse(launch.workspace.agentAccess(for: launch.paneID).allowsEditing,
                       "Downgrade must revoke the restored capability immediately")
        XCTAssertFalse(launch.workspace.agentAccess(for: launch.paneID).allowsCommands)
        XCTAssertFalse(old.publicationFence.authorize(grantID: old.configuration.grantId))
        let stale = await launch.call(old, "createFile", .init(path: "old-binding.txt", text: "denied"))
        XCTAssertFalse(stale.success)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.project.appendingPathComponent("old-binding.txt").path))
        await launch.close()
        let restarted = try await h.launch()
        XCTAssertEqual(restarted.workspace.chatApprovalMode(for: restarted.paneID), .askForApproval)
        XCTAssertTrue(restarted.workspace.agentAccess(for: restarted.paneID).allowsEditing)
        XCTAssertTrue(restarted.workspace.agentAccess(for: restarted.paneID).allowsCommands)
        XCTAssertEqual(restarted.workspace.agentAccess(for: restarted.paneID).approvalMode, .askForApproval)
        XCTAssertNotEqual(try restarted.binding().configuration.allowsOutsidePaths, true)
        await restarted.close()
    }

    func test75BExplicitApproveAfterFullKeepsRestrictedModeAcrossGrantRecovery() async throws {
        let h = try await Restored74UFixture.make()
        defer { h.dispose() }
        try await h.rememberProjectAndMode(.fullAccess)
        let launch = try await h.launch()
        let old = try launch.binding()
        let chat = try XCTUnwrap(launch.workspace.chatStore(for: launch.paneID))
        launch.workspace.chooseChatApprovalMode(.approveForMe, paneID: launch.paneID, threadID: h.threadID,
            selectionGeneration: chat.selectionGeneration)
        XCTAssertEqual(launch.workspace.chatApprovalMode(for: launch.paneID), .approveForMe)
        XCTAssertFalse(old.publicationFence.authorize(grantID: old.configuration.grantId))
        XCTAssertFalse(launch.workspace.agentAccess(for: launch.paneID).allowsEditing)
        XCTAssertFalse(launch.workspace.agentAccess(for: launch.paneID).allowsCommands)
        await launch.close()

        // The old confirmation and project pin remain, but the later explicit
        // Approve choice must win even against a Full access default on recovery.
        NativeAgentApprovalSettings(defaults: h.defaults).setMode(.fullAccess)
        let restarted = try await h.launch()
        XCTAssertTrue(restarted.workspace.chatProjectMatchesSelection(paneID: restarted.paneID))
        XCTAssertTrue(restarted.workspace.chatApprovalPreferences.hasConfirmedFullAccess(for: h.key))
        XCTAssertEqual(restarted.workspace.chatApprovalMode(for: restarted.paneID), .approveForMe)
        XCTAssertEqual(ChatComposerAccessButtonLabel.displayedTitle(
            mode: restarted.workspace.chatApprovalMode(for: restarted.paneID), effectiveAccessTitle: nil), "Approve for me")
        let binding = try restarted.binding()
        XCTAssertFalse(binding.configuration.allowsOutsidePaths == true)
        XCTAssertTrue(binding.configuration.tools.contains("createFile"))
        XCTAssertTrue(binding.configuration.tools.contains("runCommand"))
        XCTAssertEqual(restarted.pickerCount, 0)
        await restarted.close()
    }

    func testForgetInAnotherWindowRevokesRestoredPublicationAndToolAuthorization() async throws {
        let h = try await Restored74UFixture.make()
        defer { h.dispose() }
        try await h.rememberProjectAndMode(.fullAccess)
        let first = try await h.launch()
        let second = try await h.launch(access: first.service)
        let old = try first.binding()
        let other = try second.binding()
        XCTAssertTrue(old.configuration.tools.contains("createFile"))
        XCTAssertTrue(other.configuration.tools.contains("runCommand"))
        let record = try XCTUnwrap(second.owner.remembered.first)

        await second.owner.forget(record)

        XCTAssertFalse(old.publicationFence.authorize(grantID: old.configuration.grantId),
                       "The first window cannot publish after another window forgets the shared grant")
        XCTAssertFalse(other.publicationFence.authorize(grantID: other.configuration.grantId))
        let denied = await first.call(old, "createFile", .init(path: "cross-window.txt", text: "denied"))
        XCTAssertFalse(denied.success)
        let command = await first.call(old, "runCommand", .init(path: ".", command: "printf denied"))
        XCTAssertFalse(command.success)
        XCTAssertEqual(first.mutationLeases, 0)
        XCTAssertEqual(first.commandLeases, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.project.appendingPathComponent("cross-window.txt").path))
        await first.close()
        await second.close()
        let restarted = try await h.launch()
        XCTAssertNil(restarted.owner.selection)
        XCTAssertFalse(restarted.workspace.agentAccess(for: restarted.paneID).allowsCommands)
        await restarted.close()
    }

    func test75MFreshFullAccessOnOpenFolderIsRevokedWhenAnotherWindowForgetsTheSharedProject() async throws {
        let h = try await Restored74UFixture.make()
        defer { h.dispose() }
        try await h.rememberProjectAndMode(nil)
        let first = try await h.launch()
        let second = try await h.launch(access: first.service)
        XCTAssertTrue(first.workspace.agentAccess(for: first.paneID).allowsEditing)
        XCTAssertNotEqual(try first.binding().configuration.allowsOutsidePaths, true)
        first.workspace.projectToolsPickerOverride = nil
        let session = first.workspace.chatAccess.session(for: h.key)
        session.folderChoiceOverride = { done in
            first.pickerCount += 1
            done(h.project)
        }
        let chat = try XCTUnwrap(first.workspace.chatStore(for: first.paneID))
        first.workspace.chooseChatApprovalMode(.fullAccess, paneID: first.paneID, threadID: h.threadID,
            selectionGeneration: chat.selectionGeneration)
        first.workspace.confirmFullAccess(try XCTUnwrap(first.workspace.pendingFullAccessConfirmation))
        first.workspace.fullAccessWarningDidDismiss(paneID: first.paneID)
        try await first.settle(threadID: h.threadID)
        XCTAssertEqual(first.pickerCount, 0)
        XCTAssertTrue(session.allowsEditing)
        XCTAssertTrue(session.allowsCommands)
        let direct = try first.binding()
        XCTAssertTrue(direct.configuration.tools.contains("createFile"))
        XCTAssertTrue(direct.configuration.tools.contains("runCommand"))
        XCTAssertTrue(direct.publicationFence.authorize(grantID: direct.configuration.grantId))

        await second.owner.forget(try XCTUnwrap(second.owner.remembered.first))

        XCTAssertFalse(direct.publicationFence.authorize(grantID: direct.configuration.grantId),
                       "Fresh Full hosts must share the service's cross-window revocation lifetime")
        let denied = await first.call(direct, "createFile", .init(path: "fresh-picker.txt", text: "denied"))
        XCTAssertFalse(denied.success)
        let command = await first.call(direct, "runCommand", .init(path: ".", command: "printf denied"))
        XCTAssertFalse(command.success)
        XCTAssertEqual(first.mutationLeases, 0)
        XCTAssertEqual(first.commandLeases, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.project.appendingPathComponent("fresh-picker.txt").path))
        session.folderChoiceOverride = nil
        await first.close()
        await second.close()
    }

    func testNewRememberedReplacementAtSamePathCannotInheritPreviouslyPinnedFullAccess() async throws {
        let h = try await Restored74UFixture.make()
        defer { h.dispose() }
        try await h.rememberProjectAndMode(.fullAccess)
        let first = try await h.launch()
        XCTAssertTrue(first.workspace.agentAccess(for: first.paneID).allowsCommands)
        let originalIdentity = try XCTUnwrap(first.owner.selection?.rootIdentity)
        let pin = try XCTUnwrap(h.defaults.string(forKey: h.projectBindingKey))
        XCTAssertFalse(pin.isEmpty)
        await first.close()

        try FileManager.default.moveItem(at: h.project, to: h.root.appendingPathComponent("original-project"))
        try FileManager.default.createDirectory(at: h.project, withIntermediateDirectories: false)
        let replacement = try await h.launch()
        XCTAssertNil(replacement.owner.selection)
        let request = try XCTUnwrap(replacement.owner.chooseFolder())
        replacement.owner.pickerCompleted(.success([h.project]), request: request)
        replacement.owner.confirmConsent()
        await replacement.owner.waitForOpening()
        XCTAssertNotEqual(replacement.owner.selection?.rootIdentity, originalIdentity)
        XCTAssertEqual(replacement.owner.selection?.persistence, .remembered)
        XCTAssertEqual(replacement.owner.selection?.allowsAgentReading, true)
        await replacement.close()

        let reopened = try await h.launch()
        XCTAssertNotNil(reopened.owner.selection, "The replacement has its own valid remembered working-folder grant")
        XCTAssertNotEqual(reopened.owner.selection?.rootIdentity, originalIdentity)
        XCTAssertEqual(h.defaults.string(forKey: h.projectBindingKey), pin)
        XCTAssertTrue(reopened.workspace.agentAccess(for: reopened.paneID).allowsEditing)
        XCTAssertTrue(reopened.workspace.agentAccess(for: reopened.paneID).allowsCommands)
        XCTAssertEqual(reopened.workspace.agentAccess(for: reopened.paneID).approvalMode, .askForApproval)
        reopened.workspace.selectChat(threadID: h.threadID)
        try await reopened.settle(threadID: h.threadID)
        let binding = try reopened.binding()
        XCTAssertNotEqual(binding.configuration.allowsOutsidePaths, true)
        let scoped = await reopened.call(binding, "createFile", .init(path: "replacement.txt", text: "scoped"),
                                         approveReview: true)
        XCTAssertTrue(scoped.success, scoped.output)
        XCTAssertEqual(reopened.reviewCount, 1)
        XCTAssertEqual(try String(contentsOf: h.project.appendingPathComponent("replacement.txt"), encoding: .utf8), "scoped")
        XCTAssertEqual(reopened.mutationLeases, 1)
        XCTAssertEqual(reopened.pickerCount, 0)
        reopened.workspace.projectToolsPickerOverride = nil
        let chat = try XCTUnwrap(reopened.workspace.chatStore(for: reopened.paneID))
        reopened.workspace.chooseChatApprovalMode(.fullAccess, paneID: reopened.paneID, threadID: h.threadID,
            selectionGeneration: chat.selectionGeneration)
        try await reopened.settle(threadID: h.threadID)
        XCTAssertEqual(reopened.pickerCount, 0, "Explicit Full selection pins the verified replacement without another picker")
        XCTAssertFalse(binding.publicationFence.authorize(grantID: binding.configuration.grantId))
        XCTAssertEqual(try reopened.binding().configuration.allowsOutsidePaths, true)
        let selection = try XCTUnwrap(reopened.owner.selection)
        let resolved = await reopened.owner.rememberedAgentProject(for: selection)
        let project = try XCTUnwrap(resolved)
        XCTAssertNotEqual(project.binding, pin)
        XCTAssertTrue(reopened.workspace.chatApprovalPreferences.restoreFullAccessProject(project, for: h.key))
        await reopened.close()
    }

    func test75MCancelledFullWarningKeepsScopedAccessAndRemainsUnconfirmedAfterRestart() async throws {
        let h = try await Restored74UFixture.make()
        defer { h.dispose() }
        try await h.rememberProjectAndMode(nil)
        let launch = try await h.launch()
        launch.workspace.projectToolsPickerOverride = nil
        let chat = try XCTUnwrap(launch.workspace.chatStore(for: launch.paneID))
        launch.workspace.chooseChatApprovalMode(.fullAccess, paneID: launch.paneID, threadID: h.threadID,
            selectionGeneration: chat.selectionGeneration)
        XCTAssertNotNil(launch.workspace.pendingFullAccessConfirmation)
        launch.workspace.cancelFullAccessConfirmation()
        XCTAssertEqual(launch.pickerCount, 0)
        try await launch.settle(threadID: h.threadID)
        XCTAssertTrue(launch.workspace.agentAccess(for: launch.paneID).allowsEditing)
        XCTAssertTrue(launch.workspace.agentAccess(for: launch.paneID).allowsCommands)
        XCTAssertFalse(launch.workspace.chatApprovalPreferences.hasConfirmedFullAccess(for: h.key))
        XCTAssertNotEqual(try launch.binding().configuration.allowsOutsidePaths, true)
        await launch.close()

        let restarted = try await h.launch()
        XCTAssertEqual(restarted.workspace.chatApprovalMode(for: restarted.paneID), .askForApproval)
        XCTAssertTrue(restarted.workspace.agentAccess(for: restarted.paneID).allowsEditing)
        XCTAssertTrue(restarted.workspace.agentAccess(for: restarted.paneID).allowsCommands)
        XCTAssertFalse(restarted.workspace.chatApprovalPreferences.hasConfirmedFullAccess(for: h.key))
        XCTAssertEqual(restarted.pickerCount, 0)
        let binding = try restarted.binding()
        XCTAssertNotEqual(binding.configuration.allowsOutsidePaths, true)
        XCTAssertNil(h.defaults.object(forKey: h.projectGrantKey))
        await restarted.close()
    }

    func test75MFullConfirmationPinsAlreadyOpenProjectBeforePublishingFullTools() async throws {
        let h = try await Restored74UFixture.make()
        defer { h.dispose() }
        try await h.rememberProjectAndMode(nil)
        let launch = try await h.launch()
        launch.workspace.projectToolsPickerOverride = nil
        let configure = launch.workspace.chatAccess.configure
        launch.workspace.chatAccess.configure = { access in
            configure(access)
            access.folderChoiceOverride = { done in done(h.project) }
        }
        // Reconfigure the existing per-chat session as well as future sessions.
        launch.workspace.chatAccess.configure(launch.workspace.chatAccess.session(for: h.key))
        let chat = try XCTUnwrap(launch.workspace.chatStore(for: launch.paneID))
        launch.workspace.chooseChatApprovalMode(.fullAccess, paneID: launch.paneID, threadID: h.threadID,
            selectionGeneration: chat.selectionGeneration)
        launch.workspace.confirmFullAccess(try XCTUnwrap(launch.workspace.pendingFullAccessConfirmation))
        launch.workspace.fullAccessWarningDidDismiss(paneID: launch.paneID)
        try await launch.settle(threadID: h.threadID)
        XCTAssertTrue(launch.workspace.agentAccess(for: launch.paneID).allowsCommands)
        XCTAssertEqual(try launch.binding().configuration.allowsOutsidePaths, true)
        XCTAssertNotNil(h.defaults.data(forKey: h.projectGrantKey))
        XCTAssertEqual(launch.pickerCount, 0)
        await launch.close()

        let restarted = try await h.launch()
        XCTAssertTrue(restarted.workspace.agentAccess(for: restarted.paneID).allowsEditing)
        XCTAssertTrue(restarted.workspace.agentAccess(for: restarted.paneID).allowsCommands)
        XCTAssertEqual(restarted.pickerCount, 0)
        await restarted.close()
    }

    func testChangingSelectedProjectCannotTransferTheChatsRestoredAuthority() async throws {
        let h = try await Restored74UFixture.make()
        defer { h.dispose() }
        try await h.rememberProjectAndMode(.fullAccess)
        let launch = try await h.launch()
        let old = try launch.binding()
        let other = h.root.appendingPathComponent("other-project")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let request = try XCTUnwrap(launch.owner.chooseFolder())
        launch.owner.pickerCompleted(.success([other]), request: request)
        launch.owner.confirmConsent()
        await launch.owner.waitForOpening()
        try await launch.settle(threadID: h.threadID)

        XCTAssertFalse(launch.workspace.chatProjectMatchesSelection(paneID: launch.paneID))
        XCTAssertFalse(old.publicationFence.authorize(grantID: old.configuration.grantId))
        let stale = await launch.call(old, "createFile", .init(path: "stale.txt", text: "denied"))
        XCTAssertFalse(stale.success)
        XCTAssertFalse(launch.workspace.agentAccess(for: launch.paneID).allowsEditing)
        XCTAssertFalse(launch.workspace.agentAccess(for: launch.paneID).allowsCommands)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.project.appendingPathComponent("stale.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.appendingPathComponent("stale.txt").path))
        await launch.close()
    }

    func test75MVolatileConfirmationCannotUpgradeScopedToolsToFullForTheSameOwnerAndThread() async throws {
        let h = try await Restored74UFixture.make()
        defer { h.dispose() }
        try await h.rememberProjectAndMode(nil)
        let volatile = NativeChatModelSelectionKey(ownerID: h.ownerID, threadID: h.threadID, isVolatile: true)
        let ephemeral = NativeChatApprovalPreferences(defaults: h.defaults)
        ephemeral.confirmFullAccess(for: volatile)
        XCTAssertEqual(ephemeral.selection(for: volatile), .fullAccess)

        let launch = try await h.launch()
        XCTAssertNil(launch.workspace.chatApprovalPreferences.selection(for: volatile))
        XCTAssertTrue(launch.workspace.agentAccess(for: launch.paneID).allowsEditing)
        XCTAssertTrue(launch.workspace.agentAccess(for: launch.paneID).allowsCommands)
        XCTAssertFalse(launch.workspace.chatApprovalPreferences.hasConfirmedFullAccess(for: h.key))
        let binding = try launch.binding()
        XCTAssertNotEqual(binding.configuration.allowsOutsidePaths, true)
        let scoped = await launch.call(binding, "createFile", .init(path: "volatile.txt", text: "scoped"),
                                       approveReview: true)
        XCTAssertTrue(scoped.success, scoped.output)
        XCTAssertEqual(launch.reviewCount, 1)
        XCTAssertEqual(launch.mutationLeases, 1)
        await launch.close()
    }

    func testForgetRevokesCapturedBindingAndPreventsNextLaunchRestoration() async throws {
        let h = try await Restored74UFixture.make()
        defer { h.dispose() }
        try await h.rememberProjectAndMode(.fullAccess)
        let launch = try await h.launch()
        let old = try launch.binding()
        XCTAssertTrue(old.configuration.tools.contains("runCommand"))
        let record = try XCTUnwrap(launch.owner.remembered.first)
        await launch.owner.forget(record)
        XCTAssertFalse(old.publicationFence.authorize(grantID: old.configuration.grantId))
        let stale = await launch.call(old, "createFile", .init(path: "forgotten.txt", text: "denied"))
        XCTAssertFalse(stale.success)
        XCTAssertNil(launch.owner.selection)
        await launch.close()
        let restarted = try await h.launch()
        XCTAssertNil(restarted.owner.selection)
        XCTAssertFalse(restarted.workspace.agentAccess(for: restarted.paneID).allowsEditing)
        XCTAssertFalse(restarted.workspace.agentAccess(for: restarted.paneID).allowsCommands)
        await restarted.close()
    }

    func test75CRestoredFullAccessKeepsFreshFullOutsideAuthorityAndRecoveryProtection() async throws {
        let h = try await Restored74UFixture.make()
        defer { h.dispose() }
        try await h.rememberProjectAndMode(.fullAccess)
        let outside = h.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let launch = try await h.launch(runCommand: true)
        let binding = try launch.binding()
        let access = launch.workspace.agentAccess(for: launch.paneID)
        var choices = 0
        access.outsideEditChoiceOverride = { url, done in
            XCTAssertEqual(url.path, outside.path)
            choices += 1
            done(nil)
        }
        let first = await launch.call(binding, "createFile", .init(path: outside.appendingPathComponent("first.txt").path, text: "one call"))
        XCTAssertTrue(first.success, first.output)
        let second = await launch.call(binding, "createFile", .init(path: outside.appendingPathComponent("second.txt").path, text: "denied"))
        XCTAssertTrue(second.success, second.output)
        XCTAssertEqual(choices, 0, "A verified restored Full grant has the same authority as a fresh Full picker")
        let command = await launch.call(binding, "runCommand", .init(path: ".",
            command: "printf full > '\(outside.appendingPathComponent("command.txt").path)'"))
        XCTAssertTrue(command.success, command.output)
        XCTAssertEqual(try String(contentsOf: outside.appendingPathComponent("command.txt"), encoding: .utf8), "full")
        let recovery = h.project.appendingPathComponent(".fusion-agent-recovery-fixture")
        try FileManager.default.createDirectory(at: recovery, withIntermediateDirectories: false)
        let protected = recovery.appendingPathComponent("original")
        try Data("preserved".utf8).write(to: protected)
        let denied = await launch.call(binding, "runCommand", .init(path: ".",
            command: "printf denied > .fusion-agent-recovery-fixture/original"))
        XCTAssertFalse(denied.success)
        XCTAssertEqual(try String(contentsOf: protected, encoding: .utf8), "preserved")
        XCTAssertEqual(launch.reviewCount, 0)
        await launch.close()
    }
}

@MainActor
private final class Restored74UFixture {
    let root: URL
    let project: URL
    let suite: String
    let defaults: UserDefaults
    let ownerID: LocalProfileID
    let library: NativeChatLibraryService
    let threadID: UUID
    let reference: NativeChatProjectReference
    var key: NativeChatModelSelectionKey { .init(ownerID: ownerID, threadID: threadID) }
    var projectBindingKey: String { "fusion.native.chatFullAccessProject.v1.\(key.owner).\(key.thread)" }
    var projectGrantKey: String { "fusion.native.chatProjectGrant.v1.\(key.owner).\(key.thread)" }

    private init(root: URL, suite: String, defaults: UserDefaults, ownerID: LocalProfileID,
                 library: NativeChatLibraryService, threadID: UUID, reference: NativeChatProjectReference) {
        self.root = root; project = root.appendingPathComponent("project")
        self.suite = suite; self.defaults = defaults; self.ownerID = ownerID
        self.library = library; self.threadID = threadID; self.reference = reference
    }

    static func make() async throws -> Restored74UFixture {
        let root = FusionTestHomeVolume.baseDirectory
            .appendingPathComponent("Fusion74U-" + UUID().uuidString, isDirectory: true)
        let project = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let suite = "FusionMacTests.Restored74U." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let ownerID = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: ownerID, profile: ChatCleanupTestProfile(ownerID),
                                               storage: NativeChatThreadMemoryStorage())
        await library.load()
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(project, displayName: "project"))
        let thread = try await library.createThread(project: reference)
        return Restored74UFixture(root: root, suite: suite, defaults: defaults, ownerID: ownerID,
                                  library: library, threadID: thread.id, reference: reference)
    }

    func rememberProjectAndMode(_ mode: NativeAgentApprovalMode?) async throws {
        let launch = try await launch()
        if let mode {
            let chat = try XCTUnwrap(launch.workspace.chatStore(for: launch.paneID))
            launch.workspace.chooseChatApprovalMode(mode, paneID: launch.paneID, threadID: threadID,
                selectionGeneration: chat.selectionGeneration)
            if mode == .fullAccess {
                launch.workspace.confirmFullAccess(try XCTUnwrap(launch.workspace.pendingFullAccessConfirmation))
            }
        }
        let request = try XCTUnwrap(launch.owner.chooseFolder())
        launch.owner.pickerCompleted(.success([project]), request: request)
        launch.owner.confirmConsent()
        await launch.owner.waitForOpening()
        XCTAssertEqual(launch.owner.selection?.persistence, .remembered)
        XCTAssertEqual(launch.owner.selection?.allowsAgentReading, true)
        XCTAssertEqual(launch.owner.remembered.count, 1)
        if mode == .fullAccess {
            // A modern Full grant records its exact project binding through
            // the production picker path. Legacy missing-pin coverage is explicit.
            launch.workspace.projectToolsPickerOverride = nil
            launch.workspace.chatAccess.session(for: key).folderChoiceOverride = { done in done(self.project) }
            let chat = try XCTUnwrap(launch.workspace.chatStore(for: launch.paneID))
            launch.workspace.chooseChatApprovalMode(.fullAccess, paneID: launch.paneID, threadID: threadID,
                selectionGeneration: chat.selectionGeneration)
            try await launch.settle(threadID: threadID)
            XCTAssertTrue(launch.workspace.agentAccess(for: launch.paneID).allowsCommands)
            // Retain the 74U/75C fixtures as explicit legacy-migration coverage.
            // The 75E tests above use grant75E to exercise modern receipts.
            let selected = try XCTUnwrap(launch.owner.selection)
            let resolvedLegacy = await launch.owner.rememberedAgentProject(for: selected)
            let legacyProject = try XCTUnwrap(resolvedLegacy)
            XCTAssertTrue(launch.workspace.chatApprovalPreferences.rememberFullAccessProject(legacyProject, for: key))
            defaults.removeObject(forKey: projectGrantKey)
            _ = defaults.synchronize()
            XCTAssertFalse(try XCTUnwrap(defaults.string(forKey: projectBindingKey)).isEmpty)
        }
        await launch.close()
    }

    func launch(threadID: UUID? = nil, bookmarks: Restored74UBookmarks = .init(),
                access: ProjectAccessService? = nil, runCommand: Bool = false) async throws -> Restored74ULaunch {
        let workspace = WorkspaceStore(agentApprovalSettings: NativeAgentApprovalSettings(defaults: defaults),
            chatApprovalPreferences: NativeChatApprovalPreferences(defaults: defaults))
        workspace.nativeCloseIsProtected = { true }; workspace.nativeCompositionIsClear = { true }
        workspace.bindChatLibrary(library)
        let selected = threadID ?? self.threadID
        workspace.selectChat(threadID: selected)
        let budget = ProjectResourceBudget()
        let service = access ?? ProjectAccessService(storage: ProjectGrantStorage(rootURL: root.appendingPathComponent("grants"), budget: budget),
            bookmarks: bookmarks, budget: budget, profileID: ownerID)
        let owner = ProjectWindowStore(access: service,
            reader: RecoveryReaderStub(label: "74u", gates: RecoveryTestGates()), budget: budget)
        let result = Restored74ULaunch(workspace: workspace, owner: owner, service: service, runCommand: runCommand)
        workspace.projects = owner
        try await result.settle(threadID: selected)
        return result
    }

    func dispose() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.trashItem(at: root, resultingItemURL: nil)
    }
}

@MainActor
private final class Restored74ULaunch {
    let workspace: WorkspaceStore
    let owner: ProjectWindowStore
    let service: ProjectAccessService
    var paneID: UUID { workspace.layout.workPanel.primaryPaneID }
    var pickerCount = 0
    var mutationLeases = 0
    var commandLeases = 0
    var reviewCount = 0

    init(workspace: WorkspaceStore, owner: ProjectWindowStore, service: ProjectAccessService, runCommand: Bool) {
        self.workspace = workspace; self.owner = owner; self.service = service
        workspace.projectToolsPickerOverride = { [weak self] _, _, _ in self?.pickerCount += 1 }
        workspace.configureAgentLeases(mutation: { [weak self] _, _ in
            self?.mutationLeases += 1
            return NativeAgentEditorMutationLease {}
        }, command: { [weak self] _ in
            self?.commandLeases += 1
            if runCommand { return NativeAgentEditorMutationLease {} }
            throw NativeAgentEditorMutationError.busy
        })
        let configure = workspace.chatAccess.configure
        workspace.chatAccess.configure = { [weak self] access in
            configure(access)
            access.checkpointStore = nil
            access.folderChoiceOverride = { done in
                self?.pickerCount += 1
                done(nil)
            }
        }
        for access in workspace.chatAccess.all { workspace.chatAccess.configure(access) }
    }

    func settle(threadID: UUID) async throws {
        for _ in 0..<300 {
            if workspace.focusedChatThreadID == threadID, owner.phase == .idle,
               owner.selection != nil || owner.errorMessage != nil,
               !workspace.chatAccess.all.contains(where: \.isPreparingProjectAccess) {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("74U project restoration did not settle")
        throw NativeRuntimeError.timedOut
    }

    func binding() throws -> NativeWorkspaceRunBinding {
        let selected = try XCTUnwrap(owner.selection, owner.errorMessage ?? "No restored selection")
        return try XCTUnwrap(workspace.agentAccess(for: paneID).binding(selection: selected, isCurrent: { true }))
    }

    func call(_ binding: NativeWorkspaceRunBinding, _ tool: String,
              _ arguments: NativeWorkspaceToolArguments, approveReview: Bool = false) async -> NativeWorkspaceToolResult {
        var result: NativeWorkspaceToolResult?
        let task = Task { result = await binding.handler(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: tool, arguments: arguments), .unmanaged) }
        for _ in 0..<300 {
            if result != nil { break }
            for access in workspace.chatAccess.all where access.pendingReview != nil || access.pendingCommandReview != nil {
                reviewCount += 1
                access.resolveReview(approved: approveReview)
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        for access in workspace.chatAccess.all { access.resolveReview(approved: false) }
        await task.value
        return result!
    }

    func close() async { _ = await workspace.finishNativeClose()?.value }
}

/// Real bookmark bytes and identity verification; only the two invalid-bookmark
/// cases alter the resolver output. No fabricated selection or identity is used.
private final class Restored74ULiveBookmarkLoss: @unchecked Sendable {
    private let lock = NSLock()
    private var invalidated = false
    var isStale: Bool { lock.withLock { invalidated } }
    func invalidate() { lock.withLock { invalidated = true } }
    func resolveFreshBookmark() { lock.withLock { invalidated = false } }
}

private struct Restored74UBookmarks: SecurityScopedBookmarking {
    var stale = false
    var omitIdentity = false
    var liveLoss: Restored74ULiveBookmarkLoss?
    private let base = SecurityScopedBookmarks()
    func start(_ url: URL) -> Bool { base.start(url) }
    func stop(_ url: URL) { base.stop(url) }
    func createReadOnly(_ url: URL) throws -> Data { try base.createReadOnly(url) }
    func createReadWrite(_ url: URL) throws -> Data { try base.createReadWrite(url) }
    func createProjectBookmark(_ url: URL, opened: ProjectOpenedRoot) throws -> Data {
        try base.createProjectBookmark(url, opened: opened)
    }
    func resolve(_ data: Data) throws -> ProjectBookmarkResolution {
        let resolved = try base.resolve(data)
        return .init(url: resolved.url, isStale: stale || liveLoss?.isStale == true || resolved.isStale,
                     rootIdentity: omitIdentity ? nil : resolved.rootIdentity)
    }
}
