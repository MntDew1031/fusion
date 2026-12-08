import SwiftUI

struct NativeEditorStatusBar: View {
    let session: NativeEditorSession

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                position
                Spacer(minLength: 8)
                Text(session.languageName)
                Text(session.encodingName)
                Text(session.lineEndingName)
            }
            HStack(spacing: 8) { position; Spacer(minLength: 0); Text(session.languageName) }
            position
        }
        .font(.system(size: 12)).foregroundStyle(Spectrum.secondary)
        .padding(.horizontal, 12).frame(height: 24)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Line \(session.cursorLine), column \(session.cursorColumn). \(session.languageName). \(session.encodingName), \(session.lineEndingName).")
    }

    private var position: some View {
        Text("Ln \(session.cursorLine), Col \(session.cursorColumn)").monospacedDigit().fixedSize()
    }
}
