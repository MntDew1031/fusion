import SwiftUI

/// Notices keep their intrinsic height; the destination owns all remaining space.
struct WorkspaceDestinationStack<Notices: View, Content: View>: View {
    let notices: Notices
    let content: Content
    init(@ViewBuilder notices: () -> Notices, @ViewBuilder content: () -> Content) {
        self.notices = notices(); self.content = content()
    }
    var body: some View {
        GeometryReader { _ in
            VStack(spacing: 0) {
                notices.fixedSize(horizontal: false, vertical: true)
                content.frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}
