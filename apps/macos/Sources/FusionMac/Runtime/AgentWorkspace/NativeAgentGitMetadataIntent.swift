import Foundation

/// A closed, prospective route for Git metadata requests. This never parses
/// general shell syntax or turns an observed sandbox denial into authority.
enum NativeAgentGitMetadataIntent: Equatable, Sendable {
    case initializeRepository
    case reviewStagedCommit(message: String)
    case unsupported

    static func classify(_ command: String) -> Self? {
        let text = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.range(of: #"^git[ \t]+(?:init|commit)(?:$|[ \t\r\n;&|])"#,
                         options: .regularExpression) != nil else { return nil }
        if text == "git init" { return .initializeRepository }
        let prefix = "git commit -m "
        guard text.hasPrefix(prefix) else { return .unsupported }
        let literal = String(text.dropFirst(prefix.count))
        let message: String
        if literal.hasPrefix("'"), literal.hasSuffix("'"), literal.count >= 2 {
            message = String(literal.dropFirst().dropLast())
            guard !message.contains("'") else { return .unsupported }
        } else if literal.hasPrefix("\""), literal.hasSuffix("\""), literal.count >= 2 {
            message = String(literal.dropFirst().dropLast())
            guard !message.contains(where: { "\"\\$`".contains($0) }) else { return .unsupported }
        } else {
            message = literal
            guard !message.contains(where: { $0.isWhitespace || "'\"\\$`;&|()<>".contains($0) }) else {
                return .unsupported
            }
        }
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !message.utf8.contains(0), !message.contains(where: \.isNewline) else { return .unsupported }
        return .reviewStagedCommit(message: message)
    }
}
