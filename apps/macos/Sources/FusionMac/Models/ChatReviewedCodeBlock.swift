import Foundation
import FusionCore

struct ChatReviewedCodeBlock {
    let text: String
    var pathHint: String?
    var deletesFile = false

    static func fence(_ info: String?) -> (language: String?, path: String?) {
        guard let info else { return (nil, nil) }
        let parts = info.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard parts.count == 2 else { return (info, nil) }
        var suffix = String(parts[1])
        let hasExplicitPath = suffix.lowercased().hasPrefix("path=") || suffix.lowercased().hasPrefix("file=")
        if hasExplicitPath { suffix.removeFirst(5) }
        if let quote = suffix.first, quote == "\"" || quote == "'", suffix.last == quote {
            suffix = String(suffix.dropFirst().dropLast())
        }
        guard hasExplicitPath || (!suffix.contains(where: \.isWhitespace) && (suffix.contains("/") || suffix.contains("."))) else {
            return (info, nil)
        }
        return (String(parts[0]), (try? relativePath(suffix)) == nil ? nil : suffix)
    }

    static func isEligible(language: String?, path: String?, hasEditorSelection: Bool) -> Bool {
        if path != nil { return true }
        guard hasEditorSelection, let language else { return false }
        switch language.lowercased() {
        case "", "text", "plaintext", "output", "console", "terminal": return false
        default: return true
        }
    }

    static func precedingPath(_ line: String?) -> String? {
        guard let line else { return nil }
        let pieces = line.split(separator: "`", omittingEmptySubsequences: false)
        guard pieces.count == 3 else { return nil }
        let path = String(pieces[1])
        guard path.contains("/") || path.contains("."), (try? relativePath(path)) != nil else { return nil }
        return path
    }

    static func relativePath(_ path: String) throws -> ProjectRelativePath {
        guard NativeWorkspaceToolLimits.validPath(path),
              ChatFileReference.fromGitPath(Data(path.utf8)) != nil else { throw ProjectError.invalidPath }
        return try .checkpointPath(path)
    }

    /// The panel's result is inert until the approved root descriptor opens it.
    static func pickedPath(_ url: URL, root: URL) throws -> ProjectRelativePath {
        let prefix = root.path + "/"
        guard url.isFileURL, url.path.hasPrefix(prefix) else { throw ProjectError.invalidPath }
        return try relativePath(String(url.path.dropFirst(prefix.count)))
    }
}
