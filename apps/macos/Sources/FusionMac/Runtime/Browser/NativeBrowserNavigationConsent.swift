import Foundation
import Observation

/// Browsing cues affect whether Ask mode needs a question. Tool availability is independent.
enum NativeBrowserIntent {
    static func isExplicit(_ message: String) -> Bool {
        guard !prohibitsBrowsing(message) else { return false }
        let cue = #"\b(?:brows(?:e|er|ing)|web|online|internet|search(?:ing)?|googl(?:e|ing)|look up|website|site)\b(?!\.[\p{L}\p{N}])|\b(?:navega\w*|busc\w*|navegad\w*|recherch\w*|navigat\w*|suche\w*|suchst|suchen|naveg\w*|pesquis\w*|браузер\w*|интернет\w*|поиск\w*)\b|ウェブ|ブラウザ|検索|浏览器|浏览|搜索|網頁|網路|瀏覽|搜尋|브라우저|검색|인터넷|الويب|متصفح|الإنترنت|इंटरनेट|ब्राउज़र"#
        let address = #"\bhttps?://[^\s]+|\b(?:[a-z0-9-]+\.)+(?:com|org|net|edu|gov|io|dev|app|co|ai|me|info|uk|de|fr|ca|jp|cn|local|xyz)\b|\blocalhost\b|\b(?:\d{1,3}\.){3}\d{1,3}\b|\[[0-9a-f]*:[0-9a-f:.]+\]"#
        return contains(cue, in: message) || contains(address, in: message)
    }

    static func prohibitsBrowsing(_ message: String) -> Bool {
        contains(#"\b(?:do not|don't|don’t|never|without)\s+(?:use\s+(?:(?:a|the|your)\s+)?browser|open(?:ing)?\s+(?:(?:a|the|your)\s+)?browser|brows(?:e|ing)|search(?:ing)?\s+(?:online|the web))\b"#,
                 in: message)
    }

    private static func contains(_ expression: String, in message: String) -> Bool {
        message.range(of: expression, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

@MainActor @Observable
final class NativeBrowserNavigationReview {
    struct Question: Identifiable {
        let id = UUID()
        let text: String
    }

    private(set) var pending: Question?
    @ObservationIgnored private var continuation: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var pendingOwner: UUID?

    func ask(_ text: String, owner: UUID) async -> Bool {
        guard pending == nil, !Task.isCancelled else { return false }
        let question = Question(text: text)
        return await withTaskCancellationHandler {
            await withCheckedContinuation {
                continuation = $0
                pendingOwner = owner
                pending = question
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resolve(question.id, allow: false) }
        }
    }

    func resolve(_ id: UUID, allow: Bool) {
        guard pending?.id == id else { return }
        let waiting = continuation
        pending = nil
        pendingOwner = nil
        continuation = nil
        waiting?.resume(returning: allow)
    }

    func cancel(owner: UUID) {
        if pendingOwner == owner, let pending { resolve(pending.id, allow: false) }
    }
}

@MainActor
final class NativeBrowserNavigationConsent {
    private let mode: NativeAgentApprovalMode
    private let userMessage: String
    private let projectAddresses: [String]
    private let review: NativeBrowserNavigationReview
    private let isCurrent: @MainActor () -> Bool
    private let id = UUID()
    private var openingDecision: Bool?
    private var localDecisions: [String: Bool] = [:]
    private var asking = false
    private var cancelled = false

    init(mode: NativeAgentApprovalMode, userMessage: String, projectAddresses: [String],
         review: NativeBrowserNavigationReview, isCurrent: @escaping @MainActor () -> Bool) {
        self.mode = mode
        self.userMessage = userMessage
        self.projectAddresses = projectAddresses
        self.review = review
        self.isCurrent = isCurrent
    }

    private var isActive: Bool {
        !cancelled && isCurrent() && !Task.isCancelled
    }

    func allowsNavigation(to url: URL, userAddress: URL?) -> Bool {
        guard NativeBrowserPrivateNetwork.isPrivate(url) else { return true }
        return allowsLocal(url, userAddress: userAddress)
    }

    private func allowsLocal(_ url: URL, userAddress: URL?) -> Bool {
        guard isActive else { return false }
        if let userAddress, let host = NativeBrowserPrivateNetwork.canonicalHost(of: url),
           host == NativeBrowserPrivateNetwork.canonicalHost(of: userAddress) { return true }
        if let host = NativeBrowserPrivateNetwork.canonicalHost(of: url), let decision = localDecisions[host] {
            return decision
        }
        return NativeBrowserPrivateNetwork.explicitlyNamesHost(of: url, inUserMessage: userMessage,
                                                               projectAddresses: projectAddresses)
    }

    func authorize(_ url: URL, opening: Bool = false, search: String? = nil, userAddress: URL? = nil) async -> Bool {
        guard isActive, !asking else { return false }
        if opening, NativeBrowserIntent.prohibitsBrowsing(userMessage) || openingDecision == false { return false }
        let localHost = NativeBrowserPrivateNetwork.isPrivate(url)
            ? NativeBrowserPrivateNetwork.canonicalHost(of: url) : nil
        let needsLocalReview = localHost != nil && !allowsLocal(url, userAddress: userAddress)
        if let localHost, needsLocalReview, localDecisions[localHost] == false { return false }
        let needsOpeningReview = opening && mode == .askForApproval && openingDecision == nil
            && !NativeBrowserIntent.isExplicit(userMessage)
        guard needsLocalReview || needsOpeningReview else { return true }

        let question: String
        if let localHost, needsLocalReview {
            question = "Open \(localHost) on your local network?"
        } else if let search {
            let query = search.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            question = String(localized: "Open a browser to search for \(query)?")
        } else {
            question = String(localized: "Open a browser to visit \(url.host ?? "")?")
        }
        asking = true
        defer { asking = false }
        let allowed = await review.ask(question, owner: id)
        guard isActive else { return false }
        if opening { openingDecision = allowed }
        if let localHost, needsLocalReview { localDecisions[localHost] = allowed }
        return allowed
    }

    func cancel() {
        cancelled = true
        if asking { review.cancel(owner: id) }
    }
}
