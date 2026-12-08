import AppKit
import SwiftUI

struct NativeSetupGuideWindow: View {
    let router: NativeSettingsWorkspaceRouter
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        NativeSetupGuideView(canOpenProject: router.canManageFolderAccess,
            openProject: router.openProjectFromSetupGuide,
            openSettings: { tab in
                router.requestSettingsTab(tab)
                openWindow(id: FusionSettingsView.windowID)
            }, close: { dismissWindow(id: NativeSetupGuideView.windowID) })
            .background(SetupGuideWindowRestoration())
    }
}

/// The profile startup offer and the Help command control this window.
private struct SetupGuideWindowRestoration: NSViewRepresentable {
    func makeNSView(context: Context) -> Observer { Observer() }
    func updateNSView(_ view: Observer, context: Context) {}

    final class Observer: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.isRestorable = false
        }
    }
}

struct NativeSetupGuideView: View {
    static let windowID = "fusion-setup-guide"

    enum Step: Int, CaseIterable {
        case welcome, models, project, sync

        var title: String {
            switch self {
            case .welcome: "Welcome to Fusion"
            case .models: "Choose a model"
            case .project: "Open a project folder"
            case .sync: "Sync (optional)"
            }
        }

        var symbol: String {
            switch self {
            case .welcome: "desktopcomputer"
            case .models: "cpu"
            case .project: "folder"
            case .sync: "arrow.triangle.2.circlepath"
            }
        }
    }

    let canOpenProject: Bool
    let openProject: () -> Bool
    let openSettings: (NativeSettingsTab) -> Void
    let close: () -> Void
    @State private var step: Step = .welcome

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.lg) {
            Label(step.title, systemImage: step.symbol)
                .font(.system(size: Spectrum.TypeSize.largeHeading, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            detail
                .font(.system(size: Spectrum.TypeSize.body))
                .foregroundStyle(Spectrum.secondary)
                .fixedSize(horizontal: false, vertical: true)
            actions
            Spacer(minLength: 0)
            Divider()
            HStack {
                if step != .sync {
                    Button("Skip setup", action: close)
                }
                Spacer()
                if let previous = Step(rawValue: step.rawValue - 1) {
                    Button("Back") { step = previous }
                }
                if let next = Step(rawValue: step.rawValue + 1) {
                    Button(step == .welcome ? "Continue" : "Skip") { step = next }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Not now", action: close)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(Spectrum.Space.xxl)
        .frame(width: 540, height: 332, alignment: .topLeading)
        .foregroundStyle(Spectrum.text)
        .background(Spectrum.canvas)
        .accessibilityIdentifier("setupGuide")
        .onDisappear { step = .welcome }
    }

    @ViewBuilder private var detail: some View {
        switch step {
        case .welcome:
            Text("Fusion is a local-first agent app for your own models. You can chat, work on files and use your memory vault on this Mac without a Fusion server or account.")
        case .models:
            VStack(alignment: .leading, spacing: Spectrum.Space.sm) {
                Text("Use a local model server such as Ollama, LM Studio or any OpenAI-compatible URL.")
                Text("You can also add an API key, or use a Codex or Claude subscription.")
            }
        case .project:
            Text("Open a project folder to browse and edit files, use Git and run a terminal. You can do this later from the sidebar.")
        case .sync:
            Text("Connect to your own Fusion server if you want to sync chats and memory with the web app and your other devices. You can set it up later in Account settings.")
        }
    }

    @ViewBuilder private var actions: some View {
        switch step {
        case .welcome:
            EmptyView()
        case .models:
            Button("Open Models settings") {
                step = .project
                openSettings(.models)
            }
        case .project:
            Button("Open a project…") {
                if openProject() { step = .sync }
            }
            .disabled(!canOpenProject)
        case .sync:
            Button("Set up sync") {
                openSettings(.account)
                close()
            }
        }
    }

}

struct NativeSetupGuideAutomaticPresentation: ViewModifier {
    let device: NativeDeviceServices
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onChange(of: device.setupGuideAutoOfferProfileID, initial: true) { _, _ in
            if device.claimSetupGuideAutomaticOffer() {
                openWindow(id: NativeSetupGuideView.windowID)
            }
        }
    }
}

struct NativeSetupGuideCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .help) {
            Button("Fusion Setup Guide…") { openWindow(id: NativeSetupGuideView.windowID) }
        }
    }
}
