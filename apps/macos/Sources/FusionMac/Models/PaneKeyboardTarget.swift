import Foundation

/// One window canvas owns this focus value. Switching panes replaces a single
/// target rather than racing independent true/false bindings in sibling views.
enum PaneKeyboardTarget: Hashable {
    case composer(UUID)
    case header(UUID)

    var paneID: UUID {
        switch self {
        case .composer(let id), .header(let id): id
        }
    }
}
