import SwiftUI

/// Compact status and user-initiated controls for the window-owned Swift
/// language service. The supplied actions retain all authority checks.
struct NativeLanguageServiceControl: View {
    enum Action: Equatable {
        case enable, retry, stop

        var title: String {
            switch self {
            case .enable: "Enable Swift Language Services"
            case .retry: "Retry Swift Language Services"
            case .stop: "Turn Off Swift Language Services"
            }
        }
    }
    enum Tone: Equatable { case secondary, info, success, warning }

    struct Presentation: Equatable {
        let status: String
        let symbol: String
        let tone: Tone
        let action: Action?
        let actionEnabled: Bool
        let detail: String?
        let isInert: Bool
    }

    let phase: ProjectLanguageServiceCoordinator.Phase?
    let canEnable: Bool
    let canStop: Bool
    let onEnable: () -> Void
    let onStop: () -> Void

    var body: some View {
        let presentation = Self.presentation(phase: phase, canEnable: canEnable, canStop: canStop)
        Menu {
            if let action = presentation.action {
                Button(action.title) { perform(action) }
                    .disabled(!presentation.actionEnabled)
            }
            if let detail = presentation.detail {
                Text(detail)
            }
            Divider()
            Text("Local Swift completion and diagnostics can read the selected project.")
            Text("Source is not sent to a model.")
            Text("Requires installed Apple developer tools.")
        } label: {
            Label(presentation.status, systemImage: presentation.symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(color(presentation.tone))
                .fixedSize()
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(presentation.isInert)
        .help(help(presentation))
        .accessibilityLabel(presentation.status)
        .accessibilityHint(help(presentation))
    }

    static func presentation(phase: ProjectLanguageServiceCoordinator.Phase?,
                             canEnable: Bool, canStop: Bool) -> Presentation {
        switch phase {
        case nil:
            return .init(status: "Swift · No Project", symbol: "curlybraces", tone: .secondary,
                         action: nil, actionEnabled: false, detail: "Open a project to use Swift language services.", isInert: true)
        case .disabled:
            return .init(status: "Swift · Off", symbol: "curlybraces", tone: .secondary,
                         action: .enable, actionEnabled: canEnable, detail: nil, isInert: false)
        case .starting:
            return .init(status: "Swift · Starting", symbol: "hourglass", tone: .info,
                         action: .stop, actionEnabled: canStop, detail: nil, isInert: false)
        case .ready:
            return .init(status: "Swift · Ready", symbol: "checkmark.circle.fill", tone: .success,
                         action: .stop, actionEnabled: canStop, detail: nil, isInert: false)
        case .stopping:
            return .init(status: "Swift · Stopping", symbol: "hourglass", tone: .warning,
                         action: nil, actionEnabled: false, detail: "Cleanup is in progress.", isInert: false)
        case .unavailable where canEnable:
            return .init(status: "Swift · Unavailable", symbol: "exclamationmark.triangle.fill", tone: .warning,
                         action: .retry, actionEnabled: true, detail: nil, isInert: false)
        case .unavailable:
            return .init(status: "Swift · Unavailable", symbol: "exclamationmark.triangle.fill", tone: .warning,
                         action: nil, actionEnabled: false, detail: "Actions are unavailable in the current workspace.", isInert: false)
        case .closed:
            return .init(status: "Swift · Closed", symbol: "curlybraces", tone: .secondary,
                         action: nil, actionEnabled: false, detail: "Swift language services are unavailable for this closed project.", isInert: true)
        }
    }

    private func perform(_ action: Action) {
        switch action {
        case .enable, .retry: onEnable()
        case .stop: onStop()
        }
    }

    private func color(_ tone: Tone) -> Color {
        switch tone {
        case .secondary: Spectrum.secondary
        case .info: Spectrum.info
        case .success: Spectrum.success
        case .warning: Spectrum.warning
        }
    }

    private func help(_ presentation: Presentation) -> String {
        if let detail = presentation.detail { return "\(presentation.status). \(detail)" }
        return "\(presentation.status). Local Swift completion and diagnostics; source is not sent to a model."
    }
}
