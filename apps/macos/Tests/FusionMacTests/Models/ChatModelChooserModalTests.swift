import AppKit
import Foundation
import Observation
import os
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

/// Native modal/input contract, not a full SwiftUI Commands or installed-app test.
/// One UI lifetime keeps expected RED assertions separate from activation churn.
@MainActor
final class ChatModelChooserModalTests: XCTestCase {
    func testOwnedModalChooserAndSendAdmission() async throws {
        let fixture = try ChooserModalFixture()
        do {
            try await fixture.prepare()
            try await fixture.exerciseSendBoundary()
            await fixture.exerciseSheetObservationOwnership()
            try await fixture.exerciseProductionPicker()
            try await fixture.exerciseSupplementalPicker()
        } catch {
            XCTFail("\(error); \(fixture.diagnostic)")
        }
        await fixture.close()
    }
}

@MainActor
private final class ChooserModalFixture {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }
    static let sentinel = "QA modal composer must remain unchanged"
    private static var unsettled: [ChooserModalFixture] = []
    let suite: String
    let defaults: UserDefaults
    let runtime = ChooserModalRuntime()
    let local: NativeModelConnectionStore
    let selection: NativeChatModelSelectionStore
    let library: NativeChatLibraryService
    let workspace: WorkspaceStore
    let codex = NativeCodexSubscriptionStore(factory: {
        XCTFail("Unexpected account connection"); throw ChooserModalOffline.unexpected
    }, openBrowser: { _ in XCTFail("Unexpected browser action"); return false })
    let claude = NativeClaudeSubscriptionStore(factory: {
        XCTFail("Unexpected account connection"); throw ChooserModalOffline.unexpected
    }, openBrowser: { _ in XCTFail("Unexpected browser action"); return false })
    private var target: UUID?
    private var sibling: UUID?
    private var window: NSWindow?
    private var host: NSHostingView<ChooserModalRoot>?
    private var extras: [NSWindow] = []
    private var chooser: NSWindow?
    private var confirmations: [NSWindow] = []
    private var unobservedConfirmation = false
    private var chooserRequested = false
    private var policy: NSApplication.ActivationPolicy?
    private var closeOutcome: ProjectProfileDrainOutcome?
    var diagnostic: String {
        "parent=\(window?.windowNumber ?? -1) globalKey=\(NSApp?.keyWindow?.windowNumber ?? -1) " +
        "sheet=\(window?.attachedSheet?.windowNumber ?? -1) chooser=\(chooser?.windowNumber ?? -1) calls=\(runtime.calls)"
    }
    init() throws {
        suite = "ChooserModalTests-" + UUID().uuidString
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        local = NativeModelConnectionStore(preferences: PerChatMemoryPreferences(),
            vault: ChooserModalVault(), catalog: ChooserModalCatalog(), contextProbe: ChooserModalContextProbe())
        selection = NativeChatModelSelectionStore(defaults: defaults)
        let owner = LocalProfileID()
        library = NativeChatLibraryService(ownerID: owner, profile: ChooserModalProfile(owner),
            storage: NativeChatThreadMemoryStorage())
        workspace = WorkspaceStore(makeChatRuntime: { [runtime] in runtime },
            agentApprovalSettings: NativeAgentApprovalSettings(defaults: defaults))
    }
    func prepare() async throws {
        await local.load()
        try await local.save(kind: .litellm, baseURL: "http://127.0.0.1:31031/v1",
            modelID: "qa-alpha", apiKeyUpdate: .unchanged)
        selection.load(local: local)
        try selection.setOutputAllowance("1024", for: nil)
        await library.load()
        target = try await library.createThread().id
        sibling = try await library.createThread().id
        try selection.initializeLibrary(library)
        workspace.bindChatLibrary(library)
        workspace.bindChatModels(selection, local: local, codex: codex, claude: claude)
        workspace.selectChat(threadID: try XCTUnwrap(target))
    }
    private var chat: NativeChatPaneStore? { workspace.chatStore(for: workspace.layout.focusedPaneID) }
    private func require(_ value: Bool, _ message: String) throws {
        if !value { throw Failure(description: message) }
    }
    private func sendStats() throws -> [Int] {
        let thread = try XCTUnwrap(library.thread(id: try XCTUnwrap(target)))
        return [runtime.calls, thread.executions.count, thread.messages.count]
    }
    private var admissionDiagnostic: String {
        let canStart = target.map { library.canStartRun(threadID: $0) } ?? false
        let cleanup = target.flatMap { library.runtimeCleanupState(threadID: $0) }
        return "workspaceCanSend=\(workspace.canSendFocusedChat) chatCanSend=\(chat?.canSend ?? false) " +
            "canMutate=\(library.canMutate) canStart=\(canStart) cleanup=\(String(describing: cleanup)) " +
            "nativeCompositionClear=\(workspace.nativeCompositionIsClear()) nativeLeaseCurrent=\(workspace.nativeCloseIsProtected()) " +
            "pendingConfirmation=\(workspace.hasPendingConfirmation) request=\(workspace.chatModelChooserRequest != nil) " +
            "ownedSheet=\(window?.attachedSheet != nil)"
    }
    private func readyBeforeBoundary(_ phase: String) async throws {
        let chat = try XCTUnwrap(chat)
        chat.draft = Self.sentinel
        let ready = await until { self.workspace.canSendFocusedChat }
        print("CHOOSER-MODAL-READY phase=\(phase) \(admissionDiagnostic)")
        try require(ready, "SETUP Send not ready before boundary \(phase): \(admissionDiagnostic)")
    }
    private func attemptSend(allowed: Bool, phase: String) async throws {
        let chat = try XCTUnwrap(chat)
        chat.draft = Self.sentinel
        let before = try sendStats()
        print("CHOOSER-MODAL-ARMED phase=\(phase) \(admissionDiagnostic)")
        try require(chat.canSend && workspace.nativeCompositionIsClear() && !workspace.hasPendingConfirmation &&
            (window == nil || workspace.nativeCloseIsProtected()),
            "SETUP unrelated admission precondition changed during \(phase): \(admissionDiagnostic)")
        XCTAssertEqual(workspace.canSendFocusedChat, allowed, "SEND-ADMISSION \(phase): \(admissionDiagnostic)")
        workspace.sendFocusedChat() // Same real entry point as Command-Return.
        await boundary()
        let threadID = try XCTUnwrap(target)
        let settled = await until {
            chat.state == .idle && !chat.isRunning && self.library.canStartRun(threadID: threadID) &&
                self.library.runtimeCleanupState(threadID: threadID) == nil
        }
        try require(settled, "SETUP runtime failed to settle during \(phase): \(admissionDiagnostic)")
        let after = try sendStats()
        if allowed {
            try require(after == [before[0] + 1, before[1] + 1, before[2] + 2],
                "SETUP positive Send control did not complete during \(phase): \(admissionDiagnostic)")
        } else {
            XCTAssertEqual(after, before, "BEHAVIOR no runtime/message/execution may be created: \(phase)")
            XCTAssertEqual(chat.draft, Self.sentinel, "BEHAVIOR modal Send must preserve draft: \(phase)")
        }
        print("CHOOSER-MODAL-SEND phase=\(phase) expectedAllowed=\(allowed) before=\(before) after=\(after)")
    }
    func exerciseSendBoundary() async throws {
        try await readyBeforeBoundary("headless-without-modal")
        try await attemptSend(allowed: true, phase: "headless-without-modal")
        try await readyBeforeBoundary("keyboard-request-before-native-attachment")
        workspace.requestFocusedChatModelChooser()
        let request = try XCTUnwrap(workspace.chatModelChooserRequest)
        try await attemptSend(allowed: false, phase: "keyboard-request-before-native-attachment")
        workspace.retireChatModelChooserRequest(request.requestID)
        try await mount()
        let parent = try XCTUnwrap(window)
        let unrelated = makeWindow(), otherSheet = makeWindow(), ownedSheet = makeWindow()
        extras = [unrelated, otherSheet, ownedSheet]
        try await readyBeforeBoundary("different-window-sheet-does-not-block-owner")
        unrelated.orderFront(nil)
        unrelated.beginSheet(otherSheet, completionHandler: nil)
        let otherAttached = await until { unrelated.attachedSheet === otherSheet }
        try require(otherAttached, "SETUP unrelated native sheet did not attach")
        try await attemptSend(allowed: true, phase: "different-window-sheet-does-not-block-owner")
        unrelated.endSheet(otherSheet); otherSheet.orderOut(nil)
        let otherEnded = await until { unrelated.attachedSheet == nil }
        try require(otherEnded, "SETUP unrelated native sheet did not end")
        unrelated.orderOut(nil)
        try await readyBeforeBoundary("exact-current-owner-native-sheet")
        let beginChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = workspace.canSubmitChat(from: workspace.layout.focusedPaneID)
        } onChange: { beginChanged.withLock { $0 = true } }
        parent.beginSheet(ownedSheet, completionHandler: nil)
        let attached = await until { parent.attachedSheet === ownedSheet && ownedSheet.sheetParent === parent }
        try require(attached, "SETUP owned native sheet did not attach")
        let beginPublished = await until { beginChanged.withLock { $0 } }
        try require(beginPublished, "BEHAVIOR Send consumer must invalidate when its owned sheet begins")
        try await attemptSend(allowed: false, phase: "exact-current-owner-native-sheet")
        let sheetDraft = try XCTUnwrap(chat).draft
        let sheetStats = try sendStats()
        try require(workspace.chatModelChooserRequest == nil && !workspace.canSendFocusedChat,
            "SETUP raw sheet must be the sole modal Send exclusion")
        let admissionChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = workspace.canSubmitChat(from: workspace.layout.focusedPaneID)
        } onChange: {
            admissionChanged.withLock { $0 = true }
        }
        // No draft, request or model mutation may refresh the consumer here.
        parent.endSheet(ownedSheet); ownedSheet.orderOut(nil)
        let ended = await until { parent.attachedSheet == nil }
        try require(ended, "SETUP owned native sheet did not end")
        let directReady = await until { self.workspace.canSendFocusedChat }
        try require(directReady, "SETUP direct admission did not recover after raw sheet dismissal")
        try require(chat?.draft == sheetDraft && workspace.chatModelChooserRequest == nil &&
            (try sendStats()) == sheetStats, "BEHAVIOR dismissal changed draft/request/run state")
        let observed = await until { admissionChanged.withLock { $0 } }
        print("CHOOSER-MODAL-OBSERVATION directReady=\(directReady) invalidated=\(observed) \(diagnostic)")
        XCTAssertTrue(observed, "BEHAVIOR Send admission consumer must invalidate when its owned sheet ends without another edit")
        try await readyBeforeBoundary("owner-sheet-ended")
        try await attemptSend(allowed: true, phase: "owner-sheet-ended")
    }
    func exerciseSheetObservationOwnership() async {
        // Reuse the plain-window attachment pattern from NativeWindowCloseProxyTests.
        let first = makeWindow(), second = makeWindow(), subject = WorkspaceStore()
        defer { first.close(); second.close() }
        func bind(_ window: NSWindow, order: UInt64) {
            NativeWindowCloseProxy.install(in: window, order: order, ownerID: ObjectIdentifier(subject),
                onShouldClose: { _ in false }, onClose: {},
                onAttach: { subject.bindNativeWindowCloseAttachment($0) })
        }
        func observe() -> OSAllocatedUnfairLock<Bool> {
            let changed = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking {
                _ = subject.canSubmitChat(from: subject.layout.focusedPaneID)
            } onChange: { changed.withLock { $0 = true } }
            return changed
        }
        bind(first, order: 1)
        await boundary()
        let unrelated = observe()
        NotificationCenter.default.post(name: NSWindow.didEndSheetNotification, object: second)
        let unrelatedPublished = await until { unrelated.withLock { $0 } }
        XCTAssertFalse(unrelatedPublished, "An unrelated window must not publish Send admission changes")

        // Queue before the order refresh, then observe after its legitimate setters.
        NotificationCenter.default.post(name: NSWindow.didEndSheetNotification, object: first)
        bind(first, order: 2)
        let refreshed = observe()
        let refreshedPublished = await until { refreshed.withLock { $0 } }
        XCTAssertTrue(refreshedPublished, "Same-lease order refresh must consult the current attachment slot")

        // Away-and-back must reject work queued under the older binding generation.
        NotificationCenter.default.post(name: NSWindow.willBeginSheetNotification, object: first)
        let bindingChanged = observe()
        bind(second, order: 1)
        XCTAssertTrue(bindingChanged.withLock { $0 }, "A different native window binding must invalidate admission")
        let returnedBindingChanged = observe()
        bind(first, order: 3)
        XCTAssertTrue(returnedBindingChanged.withLock { $0 }, "Returning to the earlier window is a new binding")
        let replaced = observe()
        let replacementPublished = await until { replaced.withLock { $0 } }
        XCTAssertFalse(replacementPublished, "Queued old binding must not publish after replacement and return")

        NotificationCenter.default.post(name: NSWindow.didEndSheetNotification, object: first)
        let drain = subject.finishNativeClose() // Closes synchronously before queued delivery.
        let closed = observe() // Exclude legitimate close mutations from the witness.
        let closedPublished = await until { closed.withLock { $0 } }
        XCTAssertFalse(closedPublished, "Queued sheet work must not publish after owner close")
        if let drain { _ = await drain.value }
        print("CHOOSER-MODAL-OWNERSHIP unrelated=\(unrelatedPublished) refresh=\(refreshedPublished) replaced=\(replacementPublished) closed=\(closedPublished)")
    }

    private func mount() async throws {
        let testBundle = Bundle(for: ChatModelChooserModalTests.self)
        try require(testBundle.bundleURL.pathExtension == "xctest" &&
            !(Bundle.main.bundleIdentifier ?? "").hasPrefix("com.obsidian-raven.fusion.mac") &&
            !Bundle.main.bundleURL.pathComponents.contains("Fusion.app"), "SETUP refusing non-test/Fusion host")
        _ = NSApplication.shared
        policy = NSApp.activationPolicy()
        try require(policy == .regular || NSApp.setActivationPolicy(.regular), "SETUP test activation policy")
        let parent = makeWindow()
        window = parent
        let root = ChooserModalRoot(workspace: workspace, chat: try XCTUnwrap(chat),
            local: local, selection: selection, codex: codex, claude: claude, defaults: defaults, ownerID: library.ownerID)
        let view = NSHostingView(rootView: root)
        host = view; parent.contentView = view
        NativeWindowCloseProxy.install(in: parent, order: 1, ownerID: ObjectIdentifier(workspace),
            onShouldClose: { _ in false }, onClose: {}, onAttach: { [workspace] attachment in
                workspace.bindNativeWindowCloseAttachment(attachment)
            })
        NSApp.activate(ignoringOtherApps: true)
        parent.makeKeyAndOrderFront(nil)
        let attached = await until { parent.isVisible && view.window === parent && NSApp.isActive }
        try require(attached, "SETUP test host did not attach/activate")
    }
    func exerciseProductionPicker() async throws {
        let parent = try XCTUnwrap(window), chat = try XCTUnwrap(chat)
        chat.draft = Self.sentinel
        parent.makeKeyAndOrderFront(nil) // Initial parent setup only, before opening.
        workspace.focus(workspace.layout.focusedPaneID)
        let focused = await until { (parent.firstResponder as? NSTextView)?.string == Self.sentinel }
        try require(focused, "SETUP parent composer was not established")
        let known = Set(NSApp.windows.map(ObjectIdentifier.init))
        workspace.requestFocusedChatModelChooser()
        let request = try XCTUnwrap(workspace.chatModelChooserRequest)
        chooserRequested = true
        try require(workspace.admitsChatModelChooserRequest(request, paneID: chat.paneID, chat: chat), "SETUP chooser request not admitted")
        var search: NSTextField?
        let appeared = await until {
            let fields = NSApp.windows.filter { !known.contains(ObjectIdentifier($0)) && $0.isVisible }
                .compactMap(\.contentView).flatMap(self.descendants).compactMap { $0 as? NSTextField }
                .filter { $0.placeholderString == "Find a model…" && !$0.isHiddenOrHasHiddenAncestor && $0.bounds.width > 0 && $0.bounds.height > 0 }
            guard fields.count == 1 else { return false }
            search = fields[0]; self.chooser = fields[0].window
            return true
        }
        try require(appeared && search?.window != nil, "SETUP actual production chooser field missing/ambiguous")
        print("CHOOSER-MODAL-ADMITTED \(diagnostic)")
        // Deliberate native input-ownership contract: d900's admitted popover
        // fails here. This is not a full command-dispatch reproduction claim.
        try require(parent.attachedSheet === chooser && chooser?.sheetParent === parent,
            "BEHAVIOR production chooser must own its parent's native modal input")
        let key = NativeChatModelSelectionKey(ownerID: library.ownerID, threadID: try XCTUnwrap(target))
        let siblingKey = NativeChatModelSelectionKey(ownerID: library.ownerID, threadID: try XCTUnwrap(sibling))
        let siblingBefore = selection.choices(for: siblingKey), defaultsBefore = selection.choices(for: nil)
        let statsBefore = try sendStats()
        let catalogReady = await until {
            self.selection.currentCatalog(for: .litellm, local: self.local)?.map(\.id).sorted() == ["qa-alpha", "qa-beta"]
        }
        try require(catalogReady && selection.choice(for: key)?.modelID == "qa-alpha" &&
            selection.choice(for: key)?.manualContextLimit == nil,
            "SETUP expected alpha/automatic context and complete synthetic catalog: \(choiceDiagnostic(key, search: search))")
        let searchField = try XCTUnwrap(search)
        try await requireQueryKeyReady(searchField, phase: "production-initial")
        try sendKey("b", code: 11)
        let first = await until { search?.stringValue == "b" }
        try require(first && chat.draft == Self.sentinel, "BEHAVIOR first query key missed chooser or changed composer")
        for (text, code) in [("e", UInt16(14)), ("t", UInt16(17)), ("a", UInt16(0))] { try sendKey(text, code: code) }
        let query = await until { search?.stringValue == "beta" }
        try require(query, "BEHAVIOR query did not reach production field")
        // The native editor value can precede SwiftUI's query/highlight transaction.
        await boundary()
        print("CHOOSER-MODAL-RETURN before \(choiceDiagnostic(key, search: search))")
        try sendKey("\r", code: 36)
        print("CHOOSER-MODAL-RETURN immediate \(choiceDiagnostic(key, search: search))")
        let selected = await until { self.selection.choice(for: key)?.modelID == "qa-beta" && parent.attachedSheet == nil }
        print("CHOOSER-MODAL-RETURN settled=\(selected) committed=\(selection.choice(for: key)?.modelID == "qa-beta") dismissed=\(parent.attachedSheet == nil) \(choiceDiagnostic(key, search: search))")
        try require(selected, "BEHAVIOR Return did not choose filtered beta and dismiss: \(choiceDiagnostic(key, search: search))")
        XCTAssertEqual(selection.choices(for: siblingKey), siblingBefore)
        XCTAssertEqual(selection.choices(for: nil), defaultsBefore)
        XCTAssertEqual(chat.draft, Self.sentinel)
        XCTAssertEqual(try sendStats(), statsBefore, "Chooser Return must not Send")
        let retired = await until { self.workspace.chatModelChooserRequest == nil }
        XCTAssertTrue(retired)
    }
    func exerciseSupplementalPicker() async throws {
        let parent = try XCTUnwrap(window), chat = try XCTUnwrap(chat)
        let targetID = try XCTUnwrap(target), siblingID = try XCTUnwrap(sibling)
        let key = NativeChatModelSelectionKey(ownerID: library.ownerID, threadID: targetID)
        let siblingKey = NativeChatModelSelectionKey(ownerID: library.ownerID, threadID: siblingID)
        let beta = try XCTUnwrap(selection.choices(for: key))
        let siblingBefore = selection.choices(for: siblingKey), defaultsBefore = selection.choices(for: nil)
        let statsBefore = try sendStats()
        var search = try await reopenChooser()
        try await typeAlpha(into: search)
        try sendKey("\u{1b}", code: 53)
        try await requireChooserClosed()
        XCTAssertEqual(selection.choices(for: key), beta)
        XCTAssertEqual(chat.draft, Self.sentinel)
        print("CHOOSER-SUPPLEMENT escape preserved choice/draft")

        _ = try await reopenChooser()
        let cancelButtons = nativeButtons(in: try XCTUnwrap(chooser), title: "Cancel")
        if cancelButtons.count == 1 {
            try require(cancelButtons[0].isEnabled, "BEHAVIOR materialized chooser Cancel must be enabled")
            cancelButtons[0].performClick(nil)
            print("CHOOSER-SUPPLEMENT visible native Cancel invoked")
        } else {
            print("HOST-LIMIT visible Cancel not uniquely materialized as NSButton; action not covered")
            try sendKey("\u{1b}", code: 53) // Close only; this does not substitute for button coverage.
        }
        try await requireChooserClosed()
        XCTAssertEqual(selection.choices(for: key), beta)
        XCTAssertEqual(chat.draft, Self.sentinel)

        _ = try await reopenChooser()
        let firstRequest = try XCTUnwrap(workspace.chatModelChooserRequest), firstSheet = try XCTUnwrap(chooser)
        workspace.requestFocusedChatModelChooser()
        let secondRequest = try XCTUnwrap(workspace.chatModelChooserRequest)
        try require(firstRequest.requestID != secondRequest.requestID, "SETUP repeated request must have a fresh identity")
        workspace.retireChatModelChooserRequest(firstRequest.requestID)
        await boundary()
        try require(workspace.chatModelChooserRequest == secondRequest && parent.attachedSheet === firstSheet &&
            firstSheet.sheetParent === parent, "BEHAVIOR stale retirement dismissed/replaced current chooser")
        workspace.selectChat(threadID: siblingID)
        try await requireChooserClosed()
        try require(chat.selectedThreadID == siblingID, "SETUP sibling chat was not selected")
        workspace.selectChat(threadID: targetID)
        await boundary()
        XCTAssertNil(workspace.chatModelChooserRequest)
        XCTAssertNil(parent.attachedSheet)
        XCTAssertEqual(selection.choices(for: key), beta)
        XCTAssertEqual(selection.choices(for: siblingKey), siblingBefore)
        XCTAssertEqual(chat.draft, Self.sentinel)
        print("CHOOSER-SUPPLEMENT repeated/stale request and chat transition settled without replay")

        // Synthetic composition and later dialog-key experiments are preserved
        // externally; real IME and post-Cancel keyboard behavior remain app checks.
        try require(selection.choice(for: key)?.modelID == "qa-beta" && selection.choice(for: key)?.manualContextLimit == nil,
            "SETUP manual confirmation requires beta with automatic context")
        try selection.setContextLimit("65536", for: key)
        let manual = try XCTUnwrap(selection.choices(for: key))
        search = try await reopenChooser(phase: "manual-query")
        try await typeAlpha(into: search)
        try await requireQueryKeyReady(search, phase: "manual-return-1")
        manualStage("return-1-before")
        unobservedConfirmation = true
        try sendKey("\r", code: 36)
        manualStage("return-1-after")
        let confirmation = try await ownedConfirmation()
        XCTAssertEqual(selection.choices(for: key), manual)
        let dialogCancel = try XCTUnwrap(nativeButtons(in: confirmation, title: "Cancel").first)
        try require(dialogCancel.isEnabled, "HOST-LIMIT confirmation Cancel is disabled")
        manualStage("cancel-before", dialog: confirmation)
        dialogCancel.performClick(nil)
        manualStage("cancel-after", dialog: confirmation)
        let cancelled = await until { !confirmation.isVisible && confirmation.sheetParent == nil && confirmation.parent == nil }
        try require(cancelled && parent.attachedSheet === chooser, "BEHAVIOR confirmation Cancel did not preserve chooser")
        XCTAssertEqual(selection.choices(for: key), manual)
        try require(selection.choices(for: key) == manual &&
            selection.choice(for: key)?.modelID == "qa-beta" && selection.choice(for: key)?.manualContextLimit == 65536,
            "BEHAVIOR confirmation Cancel changed model or manual context")
        try require(selection.choices(for: siblingKey) == siblingBefore && selection.choices(for: nil) == defaultsBefore &&
            chat.draft == Self.sentinel, "BEHAVIOR confirmation Cancel changed composer or another owner")
        try require(try sendStats() == statsBefore, "BEHAVIOR confirmation Cancel must not Send")
        // close() retires this exact request and drains owned windows without
        // another keyboard action. Key restoration/Escape/Switch need real App proof.
        print("CHOOSER-SUPPLEMENT first manual Cancel preserved state; owned teardown only")
    }

    private func reopenChooser(phase: String = "supplemental-reopen") async throws -> NSTextField {
        let parent = try XCTUnwrap(window)
        try require(parent.attachedSheet == nil && workspace.chatModelChooserRequest == nil, "SETUP previous chooser still attached")
        chooser = nil; chooserRequested = true
        workspace.requestFocusedChatModelChooser()
        _ = try XCTUnwrap(workspace.chatModelChooserRequest)
        var field: NSTextField?
        let appeared = await until {
            guard let sheet = parent.attachedSheet, sheet.sheetParent === parent, sheet.isVisible,
                  let content = sheet.contentView else { return false }
            self.chooser = sheet
            let fields = self.descendants(content).compactMap { $0 as? NSTextField }.filter {
                $0.placeholderString == "Find a model…" && !$0.isHiddenOrHasHiddenAncestor && $0.bounds.width > 0 && $0.bounds.height > 0
            }
            guard fields.count == 1 else { return false }; field = fields[0]; return true
        }
        try require(appeared, "SETUP reopened owned chooser field missing/ambiguous")
        let result = try XCTUnwrap(field)
        try await requireQueryKeyReady(result, phase: phase)
        return result
    }
    private func requireQueryKeyReady(_ field: NSTextField, phase: String) async throws {
        let parent = try XCTUnwrap(window), owner = try XCTUnwrap(chooser)
        let key = NativeChatModelSelectionKey(ownerID: library.ownerID, threadID: try XCTUnwrap(target))
        print("CHOOSER-KEY-READY phase=\(phase) before active=\(NSApp.isActive) \(choiceDiagnostic(key, search: field))")
        let ready = await until {
            guard NSApp.isActive, NSApp.keyWindow === owner, parent.attachedSheet === owner,
                  owner.sheetParent === parent, owner.isVisible, field.window === owner,
                  !field.isHiddenOrHasHiddenAncestor, field.bounds.width > 0, field.bounds.height > 0,
                  let editor = field.currentEditor() as? NSTextView else { return false }
            return owner.firstResponder === editor && editor.window === owner && !editor.hasMarkedText()
        }
        print("CHOOSER-KEY-READY phase=\(phase) after ready=\(ready) active=\(NSApp.isActive) \(choiceDiagnostic(key, search: field))")
        try require(ready, "HOST-LIMIT natural owned query/key readiness failed at \(phase)")
    }
    private func manualStage(_ phase: String, dialog: NSWindow? = nil) {
        let dialog = dialog ?? chooser?.attachedSheet
        print("CHOOSER-MANUAL phase=\(phase) dialog=\(dialog?.windowNumber ?? -1) dialogParent=\(dialog?.parent?.windowNumber ?? -1) dialogSheetParent=\(dialog?.sheetParent?.windowNumber ?? -1) active=\(NSApp.isActive) \(diagnostic)")
    }
    private func typeAlpha(into field: NSTextField) async throws {
        try require(field.stringValue.isEmpty, "SETUP reopened query was not empty")
        for (text, code) in [("a", UInt16(0)), ("l", UInt16(37)), ("p", UInt16(35)), ("h", UInt16(4)), ("a", UInt16(0))] { try sendKey(text, code: code) }
        let typed = await until { field.stringValue == "alpha" }
        try require(typed, "BEHAVIOR supplemental query did not reach native field")
        await boundary()
    }
    private func requireChooserClosed() async throws {
        let closed = await until { self.window?.attachedSheet == nil && self.chooser?.sheetParent == nil &&
            self.chooser?.isVisible != true && self.workspace.chatModelChooserRequest == nil &&
            self.confirmations.allSatisfy { !$0.isVisible && $0.sheetParent == nil && $0.parent == nil } }
        try require(closed, "BEHAVIOR chooser/request did not settle after dismissal")
    }
    private func nativeButtons(in window: NSWindow, title: String) -> [NSButton] {
        guard let content = window.contentView else { return [] }
        return descendants(content).compactMap { $0 as? NSButton }.filter { $0.title == title && !$0.isHiddenOrHasHiddenAncestor }
    }
    private func ownedConfirmation() async throws -> NSWindow {
        let owner = try XCTUnwrap(chooser)
        var found: NSWindow?
        let appeared = await until {
            let candidates = ([owner.attachedSheet].compactMap { $0 } + (owner.childWindows ?? []))
                .filter { $0.isVisible && ($0.sheetParent === owner || $0.parent === owner) }
            for candidate in candidates where !self.confirmations.contains(where: { $0 === candidate }) {
                self.confirmations.append(candidate)
            }
            let matches = Dictionary(grouping: candidates, by: ObjectIdentifier.init).values.compactMap(\.first)
                .filter { self.nativeButtons(in: $0, title: "Switch model").count == 1 && self.nativeButtons(in: $0, title: "Cancel").count == 1 }
            guard matches.count == 1 else { return false }; found = matches[0]; return true
        }
        try require(appeared, "HOST-LIMIT real confirmation with native buttons not witnessed on exact chooser owner")
        unobservedConfirmation = false
        return try XCTUnwrap(found)
    }
    private func choiceDiagnostic(_ key: NativeChatModelSelectionKey, search: NSTextField?) -> String {
        let choice = selection.choice(for: key)
        let editor = search?.currentEditor() as? NSTextView
        let child = chooser?.attachedSheet
        return "selected=\(choice?.modelID ?? "nil") revision=\(selection.choices(for: key)?.revision.uuidString ?? "nil") " +
            "manual=\(String(describing: choice?.manualContextLimit)) query=\(search?.stringValue ?? "nil") " +
            "editor=\(editor.map { String(describing: type(of: $0)) } ?? "nil") editorExists=\(editor != nil) " +
            "editorOwnsResponder=\(editor != nil && chooser?.firstResponder === editor) marked=\(editor?.hasMarkedText() ?? false) " +
            "fieldWindow=\(search?.window?.windowNumber ?? -1) chooserParent=\(chooser?.sheetParent?.windowNumber ?? -1) " +
            "child=\(child?.windowNumber ?? -1) childParent=\(child?.sheetParent?.windowNumber ?? -1) " +
            "request=\(workspace.chatModelChooserRequest?.requestID.uuidString ?? "nil") \(diagnostic)"
    }
    private func makeWindow() -> NSWindow {
        let value = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 740, height: 640),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        value.isReleasedWhenClosed = false
        return value
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func sendKey(_ text: String, code: UInt16) throws {
        let parent = try XCTUnwrap(window), destination = try XCTUnwrap(chooser)
        try require(parent.attachedSheet === destination && destination.sheetParent === parent &&
            destination.isVisible && NSApp.keyWindow === destination,
            "SETUP synthetic key requires the exact fixture-owned chooser")
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: destination.windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
            NSApp.sendEvent(event)
        }
    }
    private func pump() {
        for _ in 0..<64 {
            guard let event = NSApp.nextEvent(matching: [.appKitDefined, .applicationDefined, .systemDefined], until: Date(), inMode: .default, dequeue: true) else { break }
            NSApp.sendEvent(event)
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    }
    private func boundary() async { if NSApp != nil { pump() }; await Task.yield() }
    private func until(_ predicate: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        repeat { if predicate() { return true }; await boundary() } while ContinuousClock.now < deadline
        return predicate()
    }
    func close() async {
        for confirmation in confirmations {
            if let owner = confirmation.sheetParent { owner.endSheet(confirmation) }
            confirmation.orderOut(nil)
        }
        if let request = workspace.chatModelChooserRequest { workspace.retireChatModelChooserRequest(request.requestID) }
        var settled = (!chooserRequested || chooser != nil) && !unobservedConfirmation
        if chooser != nil { let ended = await until { self.chooser?.isVisible != true }; settled = settled && ended }
        let ownedWindows = [window].compactMap({ $0 }) + extras + confirmations
        for parent in ownedWindows {
            if let sheet = parent.attachedSheet { parent.endSheet(sheet); sheet.orderOut(nil) }
        }
        let detached = await until { ownedWindows.allSatisfy { $0.attachedSheet == nil && $0.sheetParent == nil } && self.chooser?.sheetParent == nil && confirmations.allSatisfy { $0.parent == nil } }
        settled = settled && detached
        if let drain = workspace.finishNativeClose() {
            Task { @MainActor in self.closeOutcome = await drain.value }
            let drained = await until { self.closeOutcome != nil }
            settled = settled && drained && closeOutcome?.cleanupWarning == false
        } else { settled = false }
        for value in ownedWindows { value.orderOut(nil); value.close() }
        let closed = await until { ownedWindows.allSatisfy { !$0.isVisible && $0.attachedSheet == nil && $0.sheetParent == nil } && self.chooser?.isVisible != true && self.chooser?.sheetParent == nil && confirmations.allSatisfy { $0.parent == nil } }
        settled = settled && closed
        if settled { window?.contentView = nil; host = nil; defaults.removePersistentDomain(forName: suite) }
        else { Self.unsettled.append(self); XCTFail("SETUP cleanup unsettled; fixture retained: \(diagnostic)") }
        if let policy, NSApp.activationPolicy() != policy { _ = NSApp.setActivationPolicy(policy) }
    }
}

@MainActor
private struct ChooserModalRoot: View {
    let workspace: WorkspaceStore
    let chat: NativeChatPaneStore
    let local: NativeModelConnectionStore
    let selection: NativeChatModelSelectionStore
    let codex: NativeCodexSubscriptionStore
    let claude: NativeClaudeSubscriptionStore
    let defaults: UserDefaults
    let ownerID: LocalProfileID
    @FocusState private var composerFocused: Bool
    var body: some View {
        let request = workspace.chatModelChooserRequest
        VStack {
            TextEditor(text: Binding(get: { chat.draft }, set: { chat.draft = $0 }))
                .focused($composerFocused).frame(height: 120)
            ChatModelPicker(disabled: workspace.isInputFrozen || chat.state == .closed,
                chatKey: chat.selectedThreadID.map { .init(ownerID: ownerID, threadID: $0) },
                keyboardOpenRequest: request,
                keyboardOpenAdmitted: request.map { workspace.admitsChatModelChooserRequest($0, paneID: chat.paneID, chat: chat) } ?? false,
                retireKeyboardOpenRequest: { workspace.retireChatModelChooserRequest($0) })
            Spacer()
        }.padding(20)
        .environment(local).environment(selection).environment(codex).environment(claude)
        .defaultAppStorage(defaults)
        .onChange(of: workspace.keyboardFocusRequest?.requestID) { _, _ in composerFocused = true }
    }
}
private enum ChooserModalOffline: Error { case unexpected }
private struct ChooserModalVault: NativeModelCredentialVault {
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { nil }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws { throw ChooserModalOffline.unexpected }
}
private struct ChooserModalCatalog: NativeModelCatalog {
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] {
        guard kind == .litellm && baseURL == "http://127.0.0.1:31031/v1" && apiKey == nil else { throw ChooserModalOffline.unexpected }
        return ["qa-alpha", "qa-beta"]
    }
}
private struct ChooserModalContextProbe: NativeModelContextProbing {
    func prove(_ snapshot: NativeModelRunConfigurationSnapshot) async throws -> NativeModelContextLiveProof {
        XCTFail("Unexpected provider/context probe"); throw ChooserModalOffline.unexpected
    }
}
private actor ChooserModalProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1; return try NativeChatMutationID(sequence: sequence)
    }
}
private final class ChooserModalRuntime: LegacyPreparedTestRuntime, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var calls: Int { lock.withLock { count } }
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        lock.withLock { count += 1 }
        return AsyncThrowingStream { $0.yield(.completed(text: "Synthetic completed response", finishReason: "stop", usage: nil)); $0.finish() }
    }
    func cancel(requestID: String) async {}
}
