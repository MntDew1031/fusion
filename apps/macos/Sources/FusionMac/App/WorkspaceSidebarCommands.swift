import SwiftUI

struct WorkspaceSidebarVisibilityFocusKey: FocusedValueKey {
    typealias Value = Binding<NavigationSplitViewVisibility>
}

extension FocusedValues {
    var workspaceSidebarVisibility: Binding<NavigationSplitViewVisibility>? {
        get { self[WorkspaceSidebarVisibilityFocusKey.self] }
        set { self[WorkspaceSidebarVisibilityFocusKey.self] = newValue }
    }
}

struct WorkspaceSidebarCommands: Commands {
    @FocusedValue(\.workspaceSidebarVisibility) private var visibility

    var body: some Commands {
        CommandGroup(replacing: .sidebar) {
            Button(Self.title(for: visibility?.wrappedValue)) {
                if let visibility { Self.toggle(visibility) }
            }
            .keyboardShortcut("s", modifiers: [.control, .command])
            .disabled(visibility == nil)
        }
    }

    static func title(for visibility: NavigationSplitViewVisibility?) -> String {
        visibility == .detailOnly ? "Show Sidebar" : "Hide Sidebar"
    }

    static func toggle(_ visibility: Binding<NavigationSplitViewVisibility>) {
        visibility.wrappedValue = visibility.wrappedValue == .detailOnly ? .all : .detailOnly
    }
}
