import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class WorkspaceSidebarCommandsTests: XCTestCase {
    func testFocusedBindingChangesTitleAndVisibility() {
        var visibility = NavigationSplitViewVisibility.all
        let binding = Binding(get: { visibility }, set: { visibility = $0 })

        XCTAssertEqual(WorkspaceSidebarCommands.title(for: binding.wrappedValue), "Hide Sidebar")
        WorkspaceSidebarCommands.toggle(binding)
        XCTAssertEqual(visibility, .detailOnly)
        XCTAssertEqual(WorkspaceSidebarCommands.title(for: binding.wrappedValue), "Show Sidebar")
        WorkspaceSidebarCommands.toggle(binding)
        XCTAssertEqual(visibility, .all)
        XCTAssertEqual(WorkspaceSidebarCommands.title(for: nil), "Hide Sidebar")
    }
}
