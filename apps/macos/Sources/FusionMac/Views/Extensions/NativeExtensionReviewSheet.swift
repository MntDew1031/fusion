import SwiftUI

extension View {
    func reviewingExtensionCalls(_ approval: NativeExtensionApproval) -> some View {
        modifier(NativeExtensionReviewSheet(approval: approval))
    }
}

private struct NativeExtensionReviewSheet: ViewModifier {
    let approval: NativeExtensionApproval

    func body(content: Content) -> some View {
        content.sheet(item: Binding(get: { approval.pending }, set: { value in
            if value == nil, let review = approval.pending { approval.resolve(review.id, approved: false) }
        })) { review in
            VStack(alignment: .leading, spacing: 14) {
                Text("Allow this MCP call?").font(.headline)
                Text("\(review.server) · \(review.tool)")
                Text(review.destination).foregroundStyle(.secondary)
                Text(review.reason).foregroundStyle(.secondary)
                ScrollView {
                    Text(review.arguments)
                        .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 180)
                HStack {
                    Button("Deny") { approval.resolve(review.id, approved: false) }
                        .keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Allow this call") { approval.resolve(review.id, approved: true) }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(20).frame(width: 490)
        }
    }
}
