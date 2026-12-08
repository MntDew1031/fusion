import Foundation

/// Navigation policy for the retained browser: HTTP(S) websites and local
/// previews. Keep platform TLS validation; do not accept embedded credentials or
/// privileged/custom schemes. This governs frame navigations and responses, not
/// every asynchronous subresource request made by a page.
enum LocalPreviewURLPolicy {
    static let allowedHosts: Set<String> = [
        "localhost",
        "127.0.0.1",
        "[::1]",
        "::1"
    ]

    static let allowedSchemes: Set<String> = [
        "http",
        "https"
    ]

    enum PolicyViolation: LocalizedError, Equatable {
        case invalidScheme(String)
        case credentialsNotPermitted
        case invalidPort(Int?)
        case malformedURL

        var errorDescription: String? {
            switch self {
            case .invalidScheme(let scheme):
                return "Scheme '\(scheme)' is not permitted. The browser supports http:// and https:// addresses."
            case .credentialsNotPermitted:
                return "URLs containing credentials (user:password@) are not permitted."
            case .invalidPort(let port):
                return "Port '\(port.map(String.init) ?? "none")' is invalid. Port must be between 1 and 65535."
            case .malformedURL:
                return "The provided address is not a valid URL."
            }
        }
    }

    /// Normalizes and validates user input for navigation.
    static func normalizeAndValidate(_ rawInput: String) -> Result<URL, PolicyViolation> {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }) else {
            return .failure(.malformedURL)
        }

        // Check if input is a scheme-less loopback authority (e.g. "localhost:3000", "127.0.0.1:8080", "[::1]:8000")
        let stringToParse: String
        if isSchemeLessLoopbackAuthority(trimmed) {
            stringToParse = "http://" + trimmed
        } else if trimmed.hasPrefix("//") {
            stringToParse = "https:" + trimmed
        } else if !trimmed.prefix(while: { !"/?#".contains($0) }).contains(":") || isSchemeLessHostWithPort(trimmed) {
            stringToParse = "https://" + trimmed
        } else {
            stringToParse = trimmed
        }

        guard let components = URLComponents(string: stringToParse) else {
            return .failure(.malformedURL)
        }

        return validate(components: components)
    }

    /// Validates an existing URL (e.g. from WKNavigationAction or WKNavigationResponse).
    static func validate(_ url: URL) -> Result<URL, PolicyViolation> {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return .failure(.malformedURL)
        }
        return validate(components: components)
    }

    private static func isSchemeLessLoopbackAuthority(_ input: String) -> Bool {
        let lower = input.lowercased()
        let loopbackPrefixes = ["localhost", "127.0.0.1", "[::1]"]
        for prefix in loopbackPrefixes {
            if lower.hasPrefix(prefix) {
                let remainder = lower.dropFirst(prefix.count)
                if remainder.isEmpty || remainder.hasPrefix(":") || remainder.hasPrefix("/") || remainder.hasPrefix("?") || remainder.hasPrefix("#") {
                    return true
                }
            }
        }
        return false
    }

    private static func isSchemeLessHostWithPort(_ input: String) -> Bool {
        let authority = input.prefix { !"/?#".contains($0) }
        guard let colon = authority.lastIndex(of: ":"),
              authority[..<colon].contains("."),
              !authority.contains("@"),
              !authority.contains("\\") else { return false }
        let port = authority[authority.index(after: colon)...]
        return !port.isEmpty && port.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func validate(components: URLComponents) -> Result<URL, PolicyViolation> {
        // 1. Scheme check
        guard let scheme = components.scheme?.lowercased(), allowedSchemes.contains(scheme) else {
            return .failure(.invalidScheme(components.scheme ?? "none"))
        }

        // 2. Credentials check
        if components.user != nil || components.password != nil {
            return .failure(.credentialsNotPermitted)
        }

        // 3. Host check
        guard let host = components.host?.lowercased(), !host.isEmpty,
              !host.contains(where: { "/\\@?#".contains($0) || $0.isWhitespace }),
              !host.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return .failure(.malformedURL)
        }

        // 4. Port check
        let port = components.port ?? (scheme == "https" ? 443 : 80)
        guard (1...65535).contains(port) else {
            return .failure(.invalidPort(components.port))
        }

        guard let validURL = components.url else {
            return .failure(.malformedURL)
        }

        return .success(validURL)
    }
}
