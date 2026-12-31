import SwiftUI

/// One setting that search can find and show.
enum NativeSetting: String, CaseIterable, Identifiable {
    case provider, apiKey, modelID, modelLimits, chatLimits, homeNetwork, chatGPT, claudeCode
    case monthlyRequests, monthlyTokens, dailyRequests, dailyTokens
    case approval
    case mcpServers, runbooks
    case skills, newSkill
    case folderAccess
    case shellSetup
    case sshHosts
    case cloudServer, syncChats, linkedPhones, linkedAgents, sharing, citationReceipts, savedAccounts
    case appearance, accentColor, monospacedComposer, reasoning, showRaven, homeBrief, keyboardShortcuts, appIcon, searchEngine, websiteData
    case updateProfile, automaticUpdates, checkForUpdates
    case notificationPermission, completedReplies, pendingApprovals
    case cliDiagnostics, workspaceRejections, invalidToolCalls

    var id: String { rawValue }

    var tab: NativeSettingsTab {
        switch self {
        case .provider, .apiKey, .modelID, .modelLimits, .chatLimits, .homeNetwork, .chatGPT, .claudeCode: .models
        case .monthlyRequests, .monthlyTokens, .dailyRequests, .dailyTokens: .usage
        case .approval: .agentAccess
        case .mcpServers, .runbooks: .extensions
        case .skills, .newSkill: .skills
        case .folderAccess: .folderAccess
        case .shellSetup: .terminal
        case .sshHosts: .connectedServers
        case .cloudServer, .syncChats, .linkedPhones, .linkedAgents, .sharing, .citationReceipts, .savedAccounts: .account
        case .appearance, .accentColor, .monospacedComposer, .reasoning, .showRaven, .homeBrief, .keyboardShortcuts, .appIcon,
             .searchEngine, .websiteData, .updateProfile, .automaticUpdates, .checkForUpdates: .general
        case .notificationPermission, .completedReplies, .pendingApprovals: .notifications
        case .cliDiagnostics, .workspaceRejections, .invalidToolCalls: .diagnostics
        }
    }

    /// The label the setting has on its page.
    var title: String {
        switch self {
        case .provider: "Provider"
        case .apiKey: "API key"
        case .modelID: "Exact model ID"
        case .modelLimits: "Advanced model limits"
        case .chatLimits: "Chat context & reply reserve"
        case .homeNetwork: "Home network and away routing"
        case .chatGPT: "ChatGPT"
        case .claudeCode: "Claude Code"
        case .monthlyRequests: "Monthly requests"
        case .monthlyTokens: "Monthly input tokens"
        case .dailyRequests: "Daily requests"
        case .dailyTokens: "Daily input tokens"
        case .approval: "Approval mode"
        case .mcpServers: "MCP servers"
        case .skills: "Skills"
        case .newSkill: "New skill"
        case .runbooks: "Runbooks"
        case .folderAccess: "Manage folder access"
        case .shellSetup: "Shell setup"
        case .sshHosts: "Add SSH Host"
        case .cloudServer: "Server and sign-in"
        case .syncChats: "Sync chats with Cloud"
        case .linkedPhones: "Allow linked phones"
        case .linkedAgents: "Linked agents"
        case .sharing: "Sharing"
        case .citationReceipts: "Local citation receipts"
        case .savedAccounts: "Saved accounts on this Mac"
        case .appearance: "Appearance"
        case .accentColor: "Accent color"
        case .monospacedComposer: "Use monospaced composer text"
        case .reasoning: "Expand reasoning by default"
        case .showRaven: "Show Raven"
        case .homeBrief: "Daily Brief"
        case .keyboardShortcuts: "Keyboard shortcuts"
        case .appIcon: "App icon"
        case .searchEngine: "Search engine"
        case .websiteData: "Website data"
        case .updateProfile: "Update Profile"
        case .automaticUpdates: "Check for updates automatically"
        case .checkForUpdates: "Check for updates now"
        case .notificationPermission: "Notification permission"
        case .completedReplies: "Completed replies"
        case .pendingApprovals: "Pending approvals"
        case .cliDiagnostics: "CLI compatibility"
        case .workspaceRejections: "Claude workspace rejections"
        case .invalidToolCalls: "Invalid model tool calls"
        }
    }

    /// Other plain words people use for it.
    var keywords: String {
        switch self {
        case .provider: "model connection local AI Ollama LM Studio vLLM OpenAI Anthropic endpoint address URL"
        case .apiKey: "token secret password credential"
        case .modelID: "choose model name pick"
        case .modelLimits: "context window longest reply length size tokens"
        case .chatLimits: "this chat default new chats context reply reserve tokens"
        case .homeNetwork: "Tailscale VPN away travel remote Wi-Fi location"
        case .chatGPT: "Codex OpenAI subscription sign in log in connect disconnect plan"
        case .claudeCode: "Anthropic subscription sign in log in connect disconnect plan"
        case .monthlyRequests, .dailyRequests: "usage limit cap maximum budget"
        case .monthlyTokens, .dailyTokens: "usage limit cap maximum budget"
        case .approval: "permission ask first safety allow agent access automatic"
        case .mcpServers: "tools connector plugin"
        case .skills: "instructions plugin slash command"
        case .newSkill: "create a skill import a skill add write instructions"
        case .runbooks: "workflow automation steps"
        case .folderAccess: "project permission forget directory files"
        case .shellSetup: "terminal zsh prompt profile command line"
        case .sshHosts: "remote computer connect server"
        case .cloudServer: "account log in login address cloud"
        case .syncChats: "backup devices cloud history"
        case .linkedPhones: "iPhone mobile pair pairing link"
        case .linkedAgents: "Raven pair pairing link sidebar"
        case .sharing: "share public link cloud citations"
        case .citationReceipts: "sources"
        case .savedAccounts: "remove reconnect log out switch user"
        case .appearance: "dark mode light mode night theme system"
        case .accentColor: "colour theme highlight tint button blue violet purple magenta pink orange green teal graphite gray"
        case .monospacedComposer: "font typing code message box text"
        case .reasoning: "thinking show steps chat"
        case .showRaven: "hide Raven sidebar visibility"
        case .homeBrief: "home daily morning brief good news weather Raven cards forecast"
        case .keyboardShortcuts: "keys hotkey commands"
        case .appIcon: "Dock logo picture galaxy drops"
        case .searchEngine: "browser Google DuckDuckGo web"
        case .websiteData: "browser cookies private privacy history clear"
        case .updateProfile: "beta stable developer version channel release"
        case .automaticUpdates: "upgrade new version download"
        case .checkForUpdates: "upgrade new version installed"
        case .notificationPermission: "alerts allow banner sound"
        case .completedReplies: "notify alert finished done answer notification"
        case .pendingApprovals: "notify alert waiting notification"
        case .cliDiagnostics: "Codex Claude version problem troubleshoot"
        case .workspaceRejections: "error problem troubleshoot log"
        case .invalidToolCalls: "error problem troubleshoot log"
        }
    }

    var requiresVisibleRaven: Bool { self == .homeBrief || self == .linkedAgents }

    /// Why the setting can be missing from its page.
    var requirement: String? {
        switch self {
        case .apiKey, .modelID: "Click Edit on a connection, or use Add connection to set one up."
        case .syncChats: "Sign in to your Cloud server first. Chat sync appears here after that."
        case .linkedPhones: "Sign in to a Cloud server that supports linked phones first. The setting appears here after that."
        case .linkedAgents: "Sign in to a Cloud server that supports Raven first. The setting appears here after that."
        case .searchEngine, .websiteData: "Browser settings appear here when your local profile is open."
        case .updateProfile, .automaticUpdates, .checkForUpdates: "This copy of Fusion does not update itself."
        case .chatGPT, .claudeCode: "This copy of Fusion does not offer subscription accounts."
        case .monthlyRequests, .monthlyTokens, .dailyRequests, .dailyTokens: "Usage limits appear here when your local profile is open."
        default: nil
        }
    }
}

enum NativeSettingsSearch {
    struct Match: Equatable {
        let tab: NativeSettingsTab
        let settings: [NativeSetting]
    }

    /// Words that say nothing about which setting is meant.
    private static let filler: Set<String> = ["a", "the", "my", "to", "how", "do", "i", "is", "where", "change", "set", "setting", "settings", "turn", "on", "off", "of", "for"]

    static func words(in query: String) -> [String] {
        let words = query.split { !$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "." }.map(String.init)
        let telling = words.filter { !filler.contains($0.lowercased()) }
        return telling.isEmpty ? words : telling
    }

    static func matches(_ query: String, tabs: [NativeSettingsTab], includeRavenSettings: Bool = true,
                        sectionWords: (NativeSettingsTab) -> String) -> [Match] {
        let words = words(in: query)
        guard !words.isEmpty else { return tabs.map { Match(tab: $0, settings: []) } }
        func has(_ text: String) -> Bool { words.allSatisfy { text.localizedStandardContains($0) } }
        return tabs.compactMap { tab in
            let settings = NativeSetting.allCases.filter { setting in
                setting.tab == tab && (includeRavenSettings || !setting.requiresVisibleRaven)
            }
            // A match in the visible label comes before one that needed the other words.
            let named = settings.filter { has($0.title) }
            let found = named + settings.filter { !named.contains($0) && has("\($0.title) \($0.keywords)") }
            guard !found.isEmpty || has("\(tab.title) \(sectionWords(tab))") else { return nil }
            return Match(tab: tab, settings: found)
        }
    }

    /// What Return opens: a setting whose label matches, then a section, then any other setting.
    static func best(_ query: String, in matches: [Match]) -> (tab: NativeSettingsTab, setting: NativeSetting?)? {
        let words = words(in: query)
        guard !words.isEmpty else { return nil }
        func has(_ text: String) -> Bool { words.allSatisfy { text.localizedStandardContains($0) } }
        if let tab = matches.first(where: { has($0.tab.title) })?.tab { return (tab, nil) }
        if let setting = matches.lazy.flatMap(\.settings).first(where: { has($0.title) }) { return (setting.tab, setting) }
        if let setting = matches.lazy.flatMap(\.settings).first { return (setting.tab, setting) }
        return matches.first.map { ($0.tab, nil) }
    }
}

/// Carries the chosen search result to its page.
@MainActor @Observable
final class NativeSettingsReveal {
    struct Request: Equatable { let id = UUID(); let setting: NativeSetting }
    private(set) var request: Request?
    private(set) var highlighted: NativeSetting?
    private(set) var missing: NativeSetting?
    @ObservationIgnored private(set) var onPage: [NativeSetting: Int] = [:]
    /// Where each row is in the window, so it can be checked that a result is really in view.
    @ObservationIgnored var frames: [NativeSetting: CGRect] = [:]

    func show(_ setting: NativeSetting) { highlighted = nil; missing = nil; request = .init(setting: setting) }
    func clear() { request = nil; highlighted = nil; missing = nil }
    func appeared(_ setting: NativeSetting) { onPage[setting, default: 0] += 1 }
    func disappeared(_ setting: NativeSetting) { onPage[setting, default: 1] -= 1 }

    /// The page may still be loading, so this waits a moment before saying a setting is not there.
    func perform(_ request: Request, scroll: (NativeSetting) -> Void) async {
        for _ in 0..<20 where onPage[request.setting, default: 0] < 1 {
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return }
        }
        guard self.request == request else { return }
        guard onPage[request.setting, default: 0] > 0 else { missing = request.setting; return }
        scroll(request.setting)
        // Opened groups change the height of the page, so settle on the final position.
        try? await Task.sleep(for: .milliseconds(120))
        guard !Task.isCancelled, self.request == request else { return }
        scroll(request.setting)
        highlighted = request.setting
        try? await Task.sleep(for: .seconds(2))
        if !Task.isCancelled, highlighted == request.setting { highlighted = nil }
    }
}

private struct NativeSettingAnchor: ViewModifier {
    let setting: NativeSetting
    @Environment(NativeSettingsReveal.self) private var reveal: NativeSettingsReveal?
    @Environment(\.fusionReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let highlighted = reveal?.highlighted == setting
        content
            .background {
                RoundedRectangle(cornerRadius: Spectrum.Radius.sm, style: .continuous)
                    .fill(Spectrum.accent.opacity(highlighted ? 0.16 : 0))
                    .padding(.horizontal, -Spectrum.Space.sm)
                    .padding(.vertical, -Spectrum.Space.xs)
                    .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: highlighted)
                    .allowsHitTesting(false)
            }
            .background {
                GeometryReader { place in
                    Color.clear.onChange(of: place.frame(in: .global), initial: true) { _, frame in reveal?.frames[setting] = frame }
                }
            }
            .id(setting)
            .onAppear { reveal?.appeared(setting) }
            .onDisappear { reveal?.disappeared(setting) }
    }
}

extension View {
    /// Marks the row that Settings search scrolls to and highlights.
    func settingsAnchor(_ setting: NativeSetting) -> some View { modifier(NativeSettingAnchor(setting: setting)) }
}

/// A section that search finds by its heading.
struct NativeSettingSection<Content: View>: View {
    let title: String
    let setting: NativeSetting
    private let content: Content

    init(_ title: String, _ setting: NativeSetting, @ViewBuilder content: () -> Content) {
        self.title = title; self.setting = setting; self.content = content()
    }

    var body: some View {
        Section { content } header: { Text(title).settingsAnchor(setting) }
    }
}
