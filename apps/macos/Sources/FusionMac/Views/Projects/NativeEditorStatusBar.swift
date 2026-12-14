import SwiftUI

struct NativeEditorStatusBar: View {
    let session: NativeEditorSession

    var body: some View {
        let line = session.cursorLine
        let column = session.cursorColumn
        let language = session.languageName
        let encoding = session.encodingName
        let lineEnding = session.lineEndingName
        let position = Text("Ln \(line), Col \(column)").monospacedDigit().fixedSize()
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                position
                Spacer(minLength: 8)
                Text(language)
                Text(encoding)
                Text(lineEnding)
            }
            HStack(spacing: 8) { position; Spacer(minLength: 0); Text(language) }
            position
        }
        .font(.system(size: 12)).foregroundStyle(Spectrum.secondary)
        .padding(.horizontal, 12).frame(height: 24)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: "Line \(line), column \(column). \(language). \(encoding), \(lineEnding)."))
    }
}
