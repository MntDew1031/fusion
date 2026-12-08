import AppKit
import Observation
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor final class ChatModelChooserRefreshTests: XCTestCase {
    func testOpeningAndChangingConnectionsChecksCatalogWithoutChoosingOrSending() async throws {
        _ = NSApplication.shared
        let fixture = RefreshFixture()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 580),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Fusion catalog refresh — synthetic component"
        window.contentView = NSHostingView(rootView: RefreshPanel(fixture: fixture))
        window.orderFront(nil)
        defer { window.close() }
        try await settle { fixture.checks.count == 1 }
        XCTAssertEqual(fixture.checks, [.init(provider: .codex, connection: .managedCodex)])

        fixture.provider = .claude
        try await settle { fixture.checks.count == 2 }
        XCTAssertEqual(fixture.checks.last?.provider, .claude)

        fixture.provider = .codex
        try await settle { fixture.checks.count == 3 }
        let account = NativeCodexConnectionReference.chatGPTRegistration(UUID())
        fixture.connection = account
        try await settle { fixture.checks.count == 4 }
        XCTAssertEqual(fixture.checks.last, .init(provider: .codex, connection: account))

        fixture.title = "Updated model label"
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(fixture.checks.count, 4, "Catalog rendering must not cause a refresh loop")

        window.contentView = NSHostingView(rootView: RefreshPanel(fixture: fixture))
        try await settle { fixture.checks.count == 5 }
        XCTAssertEqual(fixture.checks.last, .init(provider: .codex, connection: account))
        XCTAssertEqual(fixture.explicitRefreshes, 0)
        XCTAssertEqual(fixture.selections, 0)
    }

    private func settle(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Native panel lifecycle event did not arrive")
                throw CocoaError(.coderInvalidValue)
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

@MainActor @Observable private final class RefreshFixture {
    struct Check: Equatable {
        let provider: NativeLocalProviderKind
        let connection: NativeCodexConnectionReference
    }
    var provider: NativeLocalProviderKind = .codex
    var connection: NativeCodexConnectionReference = .managedCodex
    var title = "Synthetic model"
    var checks: [Check] = []
    var explicitRefreshes = 0
    var selections = 0
}

@MainActor private struct RefreshPanel: View {
    @Bindable var fixture: RefreshFixture
    var body: some View {
        let model = NativeChatModelOption(id: "synthetic-model", displayName: fixture.title)
        let presentation = ChatModelChooserPresentation(provider: fixture.provider,
            connection: nil, chosen: model.id, catalog: [model], loading: false, error: nil,
            connected: true, credentialPending: false, credentialFailed: false)
        ChatModelChooserPanel(provider: $fixture.provider, destinations: [:], chosen: model.id,
            models: [model], catalogIDs: [model.wireID], presentation: presentation,
            canChoose: true, canRefresh: true, choose: { _ in fixture.selections += 1 },
            refresh: { fixture.explicitRefreshes += 1 }, settings: {},
            checkForCatalogUpdates: {
                fixture.checks.append(.init(provider: fixture.provider, connection: fixture.connection))
            }, codexConnection: fixture.connection)
    }
}
