public enum LayoutPreset: String, CaseIterable, Codable, Hashable, Sendable {
    case chat
    case code
    case browser
    case chatCode
    case chatBrowser
    case codeBrowser
    case allThree
    case twoChats
    case twoEditors

    public var paneKinds: [PaneKind] {
        switch self {
        case .chat: [.chat]
        case .code: [.code]
        case .browser: [.browser]
        case .chatCode: [.chat, .code]
        case .chatBrowser: [.chat, .browser]
        case .codeBrowser: [.code, .browser]
        case .allThree: [.chat, .code, .browser]
        case .twoChats: [.chat, .chat]
        case .twoEditors: [.code, .code]
        }
    }
}
