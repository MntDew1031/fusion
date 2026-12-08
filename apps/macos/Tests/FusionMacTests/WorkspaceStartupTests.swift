import AppKit
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceStartupTests: XCTestCase {
    func testPendingCredentialReadDoesNotBlockLocalWorkspaceAndCannotSend() async throws {
        try await exercise(closeWhileLoading: false)
    }

    func testClosingWhileCredentialReadWaitsDoesNotBindModelsAfterClose() async throws {
        try await exercise(closeWhileLoading: true)
    }

    func testSurvivingWindowFinishesSharedModelLoadingAfterFirstWindowCloses() async throws {
        try await exercise(closeWhileLoading: true, survivingWindow: true)
    }

    private func exercise(closeWhileLoading: Bool, survivingWindow: Bool = false) async throws {
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: StartupProfile(owner), storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("FusionStartup-\(UUID())")
        let projects = NativeProjectServices(profileID: owner,
            projectStorage: ProjectGrantStorage(rootURL: root, budget: ProjectResourceBudget()))
        let suite = "FusionStartup-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        // A disconnected subscription prevents automatic model discovery from
        // reaching any live local endpoint when the synthetic wait is released.
        defaults.set(Data(#"{"version":1,"provider":"codex","models":{}}"#.utf8),
            forKey: NativeChatModelSelectionStore.preferencesKey)
        defer { defaults.removePersistentDomain(forName: suite) }
        let vault = StartupWaitingVault()
        defer { Task { await vault.release() } }
        let models = NativeModelConnectionStore(preferences: StartupPreferences(), vault: vault)
        let selection = NativeChatModelSelectionStore(defaults: defaults)
        let workspace = WorkspaceStore()
        let quit = NativeQuitCoordinator(present: { _, decide in decide(.cancel) })
        let codex = NativeCodexSubscriptionStore(), claude = NativeClaudeSubscriptionStore()
        let connection = NativeConnectionStore()
        // WorkspaceRootView consumes process-owned device services for presentation
        // and Local Worker coordination even when this fixture injects its own
        // project and chat services. Keep the device container inert; the test owns
        // startup explicitly through the injected services below.
        let device = NativeDeviceServices(rootURL: root)
        let rootView = { (workspace: WorkspaceStore) in
            WorkspaceRootView(workspace: workspace)
                .environment(projects).environment(library).environment(models).environment(selection)
                .environment(codex).environment(claude)
                .environment(connection).environment(device).environment(quit).defaultAppStorage(defaults)
        }
        let hosting = NSHostingView(rootView: rootView(workspace))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 820),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.orderOut(nil); _ = workspace.finishNativeClose() }
        hosting.layoutSubtreeIfNeeded()
        try await until { await vault.isWaiting }
        XCTAssertTrue(models.isLoaded)
        try await until { selection.isLoaded }
        XCTAssertTrue(models.pendingCredentials.contains(.ollama))
        XCTAssertThrowsError(try models.configuration()) { error in
            XCTAssertEqual(error as? NativeModelConnectionError, .credentialPending)
        }
        XCTAssertTrue(workspace.canCreateChat)
        XCTAssertTrue(workspace.projects?.canChooseFolder == true)
        let paneID = try XCTUnwrap(workspace.layout.panes.first?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        XCTAssertEqual(chat.selectedThreadID, thread.id)
        chat.draft = "Must not reach inference during startup"
        XCTAssertFalse(chat.send())
        XCTAssertTrue(chat.messages.isEmpty)
        let preparation = try XCTUnwrap(workspace.prepareForNativeQuit())
        preparation.cancel()
        let second = WorkspaceStore()
        let secondWindow = NSWindow(contentRect: window.frame, styleMask: [.titled], backing: .buffered, defer: false)
        secondWindow.isReleasedWhenClosed = false
        defer { secondWindow.orderOut(nil); _ = second.finishNativeClose() }
        if survivingWindow {
            secondWindow.contentView = NSHostingView(rootView: rootView(second))
            secondWindow.contentView?.layoutSubtreeIfNeeded()
            try await until { second.canCreateChat }
        }
        if closeWhileLoading { _ = workspace.finishNativeClose() }
        await vault.release()
        try await until { models.pendingCredentials.isEmpty }
        if closeWhileLoading, !survivingWindow {
            // Drain the main actor continuation after load publishes isLoaded.
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertTrue(selection.isLoaded)
            XCTAssertTrue(workspace.isClosed)
        } else {
            try await until { selection.isLoaded }
            XCTAssertEqual(selection.selectedProvider, .codex)
            XCTAssertTrue(survivingWindow ? second.canCreateChat : workspace.canCreateChat)
        }
    }

    private func until(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let satisfied = await condition()
        XCTAssertTrue(satisfied)
        if !satisfied { throw StartupFailure.timeout }
    }
}

private enum StartupFailure: Error { case timeout }

@MainActor private struct StartupPreferences: NativeModelPreferences {
    func read() throws -> Data? { nil }
    func write(_ value: Data) throws {}
}
private actor StartupWaitingVault: NativeModelCredentialVault {
    private var continuation: CheckedContinuation<String?, Never>?
    var isWaiting: Bool { continuation != nil }
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? {
        await withCheckedContinuation { continuation = $0 }
    }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {}
    func release() { continuation?.resume(returning: nil); continuation = nil }
}
private actor StartupProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}
