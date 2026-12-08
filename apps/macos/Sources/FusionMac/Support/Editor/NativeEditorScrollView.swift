import AppKit

/// NSTextFinder chooses a fallback responder before hiding its bar. Restore
/// the owning editor after that native action, rather than relying on the
/// fallback selected by the surrounding SwiftUI hierarchy.
@MainActor
final class NativeEditorScrollView: NSScrollView {
    var didCloseFindBar: (() -> Void)?

    override var isFindBarVisible: Bool {
        get { super.isFindBarVisible }
        set {
            let closed = super.isFindBarVisible && !newValue
            super.isFindBarVisible = newValue
            if closed { didCloseFindBar?() }
        }
    }
}
