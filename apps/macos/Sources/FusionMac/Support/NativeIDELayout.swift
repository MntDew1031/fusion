import Foundation

/// The Explorer must never consume the editor's useful typing area. Narrow
/// panes keep their editor and expose the same Explorer in a toolbar popover.
struct NativeIDELayout: Equatable {
    static let minimumExplorerWidth: CGFloat = 160
    static let minimumEditorWidth: CGFloat = 400
    let availableWidth: CGFloat
    let preferredExplorerWidth: CGFloat
    var supportsExplorer: Bool { availableWidth >= Self.minimumExplorerWidth + Self.minimumEditorWidth + 1 }
    var maximumExplorerWidth: CGFloat { max(Self.minimumExplorerWidth, min(360, availableWidth - Self.minimumEditorWidth - 1)) }
    var explorerWidth: CGFloat {
        let preferred = preferredExplorerWidth.isFinite && preferredExplorerWidth > 0 ? preferredExplorerWidth : 260
        return min(max(preferred, Self.minimumExplorerWidth), maximumExplorerWidth)
    }
}
