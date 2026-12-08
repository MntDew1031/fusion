import Foundation

/// Text prepared for an explicit human Run action, never a model tool call.
struct ShellSnippet: Equatable, Sendable {
    let payload: String

    init?(code: String, language: String?) {
        guard code.utf8.count <= 65_536,
              let language = language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              ["sh", "bash", "zsh", "shell", "console"].contains(language) else { return nil }
        let lines = code.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let first = lines.first(where: { !$0.isEmpty }) ?? ""
        let prompted = first.hasPrefix("$ ") || first.hasPrefix("% ")
        let content: String
        if prompted {
            var commands: [String] = []
            for line in lines {
                if line.isEmpty { commands.append(""); continue }
                guard line.hasPrefix("$ ") || line.hasPrefix("% ") || line.hasPrefix("> ") else { return nil }
                commands.append(String(line.dropFirst(2)))
            }
            content = commands.joined(separator: "\n")
        } else {
            content = code
        }
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !content.unicodeScalars.contains(where: { scalar in
                  switch scalar.properties.generalCategory {
                  case .control, .format, .lineSeparator, .paragraphSeparator:
                      scalar.value != 9 && scalar.value != 10
                  default: false
                  }
              }) else { return nil }
        let payload = content.hasSuffix("\n") ? content : content + "\n"
        guard payload.utf8.count <= 65_536 else { return nil }
        self.payload = payload
    }
}
