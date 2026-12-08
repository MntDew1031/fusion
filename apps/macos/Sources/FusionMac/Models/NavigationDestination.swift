import FusionCore

enum NavigationDestination: String, CaseIterable, Identifiable {
    case chat, code, browser, memory

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chat: "Chats"
        case .code: "Code workspace"
        case .browser: "Browser"
        case .memory: "Memory Galaxy"
        }
    }

    var symbol: String {
        switch self {
        case .chat: "bubble.left.and.bubble.right"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .browser: "globe"
        case .memory: "point.3.connected.trianglepath.dotted"
        }
    }

    var paneKind: PaneKind? {
        switch self {
        case .chat: .chat
        case .code: .code
        case .browser: .browser
        case .memory: nil
        }
    }

    init(kind: PaneKind) {
        switch kind {
        case .chat: self = .chat
        case .code, .terminal, .localWorker: self = .code
        case .browser: self = .browser
        }
    }
}

extension PaneKind {
    var title: String {
        switch self {
        case .chat: "Chat"
        case .code: "Code"
        case .browser: "Browser"
        case .terminal: "Terminal"
        case .localWorker: "Local Tasks"
        }
    }

    var symbol: String {
        switch self {
        case .terminal: "terminal"
        case .localWorker: "cpu"
        default: NavigationDestination(kind: self).symbol
        }
    }
}

extension LayoutPreset {
    var title: String {
        switch self {
        case .chat: "Chat only"
        case .code: "Code only"
        case .browser: "Browser only"
        case .chatCode: "Chat + Code"
        case .chatBrowser: "Chat + Browser"
        case .codeBrowser: "Code + Browser"
        case .allThree: "Chat + Code + Browser"
        case .twoChats: "Two chats"
        case .twoEditors: "Two editors"
        }
    }
}
