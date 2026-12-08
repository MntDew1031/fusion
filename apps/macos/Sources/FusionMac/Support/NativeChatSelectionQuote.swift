import Foundation

enum NativeChatSelectionQuote {
    static func appending(_ selection: String, to draft: String) -> String? {
        let bytesLimit = NativeRuntimeProtocolV1.maximumGeneralRequestFrameBytes
        let charactersLimit = NativeRuntimeProtocolV1.maximumPromptCharacters
        guard selection.utf8.count <= bytesLimit, draft.utf8.count <= bytesLimit,
              !selection.utf8.contains(0),
              !selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let lines = selection.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        let quote = lines.map { "> " + $0 }.joined(separator: "\n")
        let proposed = draft.isEmpty ? quote : draft + "\n\n" + quote
        guard proposed.utf8.count <= bytesLimit, proposed.utf16.count <= charactersLimit else { return nil }
        return proposed
    }
}
