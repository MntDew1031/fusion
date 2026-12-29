import Foundation

enum BrowserSearchEngine: String, CaseIterable, Identifiable {
    case duckDuckGo = "duckduckgo"
    case google
    case bing

    static let preferenceKey = "browser.searchEngine"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .duckDuckGo: "DuckDuckGo"
        case .google: "Google"
        case .bing: "Bing"
        }
    }

    static var current: Self {
        Self(rawValue: UserDefaults.standard.string(forKey: preferenceKey) ?? "") ?? .duckDuckGo
    }

    func resolve(_ input: String) -> Result<URL, LocalPreviewURLPolicy.PolicyViolation> {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty,
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return .failure(.malformedURL)
        }
        let authority = value.prefix { !"/?#".contains($0) }
        let explicitAddress = value.hasPrefix("//") ||
            value.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:"#, options: .regularExpression) != nil
        let hasWhitespace = value.unicodeScalars.contains { CharacterSet.whitespacesAndNewlines.contains($0) }
        let bareAddress = !hasWhitespace && (authority.contains(".") || authority.contains(":") ||
            authority.hasPrefix("[") || authority.lowercased() == "localhost")
        let looksLikeAddress = explicitAddress || bareAddress
        if looksLikeAddress { return LocalPreviewURLPolicy.normalizeAndValidate(value) }
        return search(for: value)
    }

    func search(for value: String) -> Result<URL, LocalPreviewURLPolicy.PolicyViolation> {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, value.utf8.count <= 2_048,
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let base = URL(string: searchURL),
              var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return .failure(.malformedURL)
        }
        parts.queryItems = [URLQueryItem(name: "q", value: value)]
        guard let url = parts.url else { return .failure(.malformedURL) }
        return LocalPreviewURLPolicy.validate(url)
    }

    private var searchURL: String {
        switch self {
        case .duckDuckGo: "https://duckduckgo.com/"
        case .google: "https://www.google.com/search"
        case .bing: "https://www.bing.com/search"
        }
    }
}
