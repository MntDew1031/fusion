import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class TerminalPaneRoutingTests: XCTestCase {
    func testTerminalHasDistinctPresentationButSharesCodeNavigation() {
        XCTAssertEqual(PaneKind.terminal.title, "Terminal")
        XCTAssertEqual(PaneKind.terminal.symbol, "terminal")
        XCTAssertEqual(NavigationDestination(kind: .terminal), .code)
        XCTAssertEqual(NavigationDestination.code.paneKind, .code)
        XCTAssertFalse(NavigationDestination.allCases.contains { $0.rawValue == "terminal" })
    }

    func testTerminalLayoutRoundTripPreservesIdentityWithoutLaunchingOrResolvingHelper() throws {
        var resolutions = 0
        let terminals = WorkspaceTerminalStore(resolveHelper: {
            resolutions += 1
            throw BundledTerminalHelperLocator.Failure.invalidSignature
        })
        let workspace = WorkspaceStore(terminals: terminals)
        workspace.add(.terminal)
        let terminal = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .terminal })
        XCTAssertEqual(workspace.destination, .code)
        XCTAssertEqual(workspace.layout.workPanel.selectedTabID, terminal.id)
        let bytes = try JSONEncoder().encode(workspace.layout)
        let restored = try JSONDecoder().decode(WorkspaceLayout.self, from: bytes)
        XCTAssertEqual(restored, workspace.layout)
        XCTAssertEqual(restored.panes.first { $0.kind == .terminal }?.id, terminal.id)
        XCTAssertEqual(resolutions, 0); XCTAssertEqual(terminals.occupiedCount, 0)
        XCTAssertTrue(terminals.renderers.isEmpty)
    }
}
