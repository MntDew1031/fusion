import AppKit
import SwiftUI

struct NativeFullAccessConfirmationView: View {
    static let message = "Full access: commands and edits run without asking. They can read, change or delete anything your Mac account can, including Fusion's own chats, settings and saved logins, and can use the network. Fusion recovery and checkpoint records remain protected."

    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.lg) {
            HStack(alignment: .top, spacing: Spectrum.Space.md) {
                Image(systemName: "exclamationmark.shield")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Spectrum.warning)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                    Text("Turn on Full access?")
                        .font(.headline)
                        .foregroundStyle(Spectrum.text)
                    Text(Self.message)
                        .font(.body)
                        .foregroundStyle(Spectrum.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: Spectrum.Space.md) {
                Spacer()
                FullAccessDefaultCancelButton(onCancel: onCancel)
                Button("Turn on Full access", action: onConfirm)
                    .tint(Spectrum.warning)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("chat.fullAccessConfirm.confirm")
            }
        }
        .padding(Spectrum.Space.xl)
        .frame(width: 460)
        .onExitCommand(perform: onCancel)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.fullAccessConfirm")
    }
}

/// A real AppKit default button makes Return's safe action visible through
/// AXDefaultButton as well as through the keyboard responder chain.
private struct FullAccessDefaultCancelButton: NSViewRepresentable {
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCancel: onCancel) }

    func makeNSView(context: Context) -> DefaultCancelNSButton {
        let button = DefaultCancelNSButton(title: "Cancel", target: context.coordinator,
                                           action: #selector(Coordinator.cancel))
        button.bezelStyle = .rounded
        button.keyEquivalent = "\r"
        button.keyEquivalentModifierMask = []
        button.setAccessibilityIdentifier("chat.fullAccessConfirm.cancel")
        return button
    }

    func updateNSView(_ button: DefaultCancelNSButton, context: Context) {
        context.coordinator.onCancel = onCancel
    }

    static func dismantleNSView(_ button: DefaultCancelNSButton, coordinator: Coordinator) {
        button.restorePreviousDefaultButton()
        button.target = nil
        button.action = nil
    }

    final class Coordinator: NSObject {
        var onCancel: () -> Void
        init(onCancel: @escaping () -> Void) { self.onCancel = onCancel }
        @objc func cancel(_ sender: NSButton) { onCancel() }
    }
}

private final class DefaultCancelNSButton: NSButton {
    private weak var installedWindow: NSWindow?
    private var previousDefaultCell: NSButtonCell?
    private var previousAccessibilityDefaultButton: Any?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.type == .keyDown, modifiers.isEmpty,
           event.charactersIgnoringModifiers == "\u{1b}",
           let window, event.windowNumber == window.windowNumber {
            performClick(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { restorePreviousDefaultButton() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, window !== installedWindow,
              let cell = cell as? NSButtonCell else { return }
        previousDefaultCell = window.defaultButtonCell
        previousAccessibilityDefaultButton = window.accessibilityDefaultButton()
        window.defaultButtonCell = cell
        window.setAccessibilityDefaultButton(self)
        installedWindow = window
    }

    func restorePreviousDefaultButton() {
        if let installedWindow, installedWindow.defaultButtonCell === cell {
            installedWindow.defaultButtonCell = previousDefaultCell
        }
        if let installedWindow,
           (installedWindow.accessibilityDefaultButton() as AnyObject?) === self {
            installedWindow.setAccessibilityDefaultButton(previousAccessibilityDefaultButton)
        }
        installedWindow = nil
        previousDefaultCell = nil
        previousAccessibilityDefaultButton = nil
    }
}
