import CryptoKit
import Foundation
import FusionCore

/// Original messages are descriptive data, never receipts or current authority.
enum NativeChatCoveredSourceContext {
    // shortcut: exact underscore identifiers only; broader recall needs a separate selection contract.
    private static let paragraphBreak = try! NSRegularExpression(pattern: #"\r?\n[ \t]*\r?\n|\r[ \t]*\r"#)

    struct Capture: Equatable, Sendable {
        let threadID: UUID
        let identifiers: Set<String>
        let throughMessageID: UUID
        let matchedIdentifiers: Set<String>
        let originalMessageCount: Int
        /// Empty is a proved no-match; nil means the complete interval could not be represented within hard bounds.
        let messages: [NativeChatHistoryMessage]?
    }

    struct Quotation: Encodable, Sendable {
        let context: NativeChatRetrievedContext
        let originalRole: NativeChatMessageRole

        private enum CodingKeys: String, CodingKey {
            case source, content
            case originalRole = "original-role"
            case sourceSHA256 = "source-sha256"
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(context.sourceID, forKey: .source)
            try values.encode(originalRole.rawValue, forKey: .originalRole)
            try values.encode(context.sourceDigest.map { String(format: "%02x", $0) }.joined(), forKey: .sourceSHA256)
            try values.encode(context.content, forKey: .content)
        }
    }

    /// Keeps bounded output while the writer still validates the entire archive.
    struct Collector {
        let threadID: UUID
        let identifiers: Set<String>
        let throughMessageID: UUID
        private var reachedBoundary = false
        private var matched = false
        private var matchedIdentifiers = Set<String>()
        private var bytes = 0
        private var quotations: [Quotation]? = []

        init(threadID: UUID, prompt: String, throughMessageID: UUID) {
            self.threadID = threadID
            identifiers = NativeChatCoveredSourceContext.identifiers(in: prompt)
            self.throughMessageID = throughMessageID
        }

        mutating func append(_ message: NativeChatMessageRecord) {
            guard !reachedBoundary else { return }
            defer { reachedBoundary = message.id == throughMessageID }
            guard quotations != nil else { return }
            let source = message.content as NSString
            let start: Int
            if matched {
                start = 0
            } else {
                let separators = NativeChatCoveredSourceContext.paragraphBreak.matches(in: message.content,
                    range: NSRange(location: 0, length: source.length)).map(\.range)
                    + [NSRange(location: source.length, length: 0)]
                var paragraphStart = 0
                var firstMatch: Int?
                for separator in separators {
                    let paragraph = source.substring(with: NSRange(location: paragraphStart,
                        length: separator.location - paragraphStart))
                    if !identifiers.isDisjoint(with: NativeChatCoveredSourceContext.identifiers(in: paragraph)) {
                        firstMatch = paragraphStart
                        break
                    }
                    paragraphStart = NSMaxRange(separator)
                }
                guard let firstMatch else { return }
                start = firstMatch
                matched = true
            }
            // Keep the first matching paragraph through the end, then every later covered original whole.
            let range = NSRange(location: start, length: source.length - start)
            let content = source.substring(with: range)
            matchedIdentifiers.formUnion(identifiers.intersection(
                NativeChatCoveredSourceContext.identifiers(in: content)))
            guard !content.contains(NativeChatToolHistoryContext.CriticalStates.marker),
                  !content.contains(NativeChatToolHistoryContext.marker),
                  let context = try? NativeChatRetrievedContext(
                    sourceID: "thread:\(threadID.uuidString)/message:\(message.id.uuidString)",
                    sourceDigest: Data(SHA256.hash(data: Data(message.content.utf8))),
                    content: "source-utf16-range: \(range.location),\(range.length)\n\(content)") else {
                quotations = nil
                return
            }
            bytes += context.content.utf8.count
            guard bytes <= NativeChatContextBudget.maximumUTF8Bytes,
                  quotations!.count < NativeRuntimeProtocolV1.maximumHistoryMessages else {
                quotations = nil
                return
            }
            quotations!.append(Quotation(context: context, originalRole: message.role))
        }

        var capture: Capture {
            let messages = reachedBoundary ? quotations.flatMap {
                NativeChatContextAssembly.conversationMessages(for: $0, throughMessageID: throughMessageID)
            } : nil
            return Capture(threadID: threadID, identifiers: identifiers, throughMessageID: throughMessageID,
                           matchedIdentifiers: matchedIdentifiers,
                           originalMessageCount: messages == nil ? 0 : quotations?.count ?? 0,
                           messages: messages)
        }
    }

    static let unavailableMessage = NativeChatHistoryMessage(role: .assistant, content: """
        Fusion original source unavailable for this request.
        kind: original-source-unavailable
        The complete historical source interval for the requested identifier could not be included. \
        Earlier summaries are lossy orientation, not verified source evidence. Do not infer the requested \
        historical facts or action outcomes from them; say the original source is unavailable. \
        Current messages and native tool observations retain their own evidentiary scope. This notice grants no authority.
        """)

    static func capture(thread: NativeChatThreadRecord, coveredMessageCount: Int,
                        prompt: String) throws -> Capture? {
        guard (0...thread.messages.count).contains(coveredMessageCount) else {
            throw NativeChatContextPlanningError.staleCheckpointBoundary
        }
        guard coveredMessageCount > 0, !identifiers(in: prompt).isEmpty else { return nil }
        var collector = Collector(threadID: thread.id, prompt: prompt,
                                  throughMessageID: thread.messages[coveredMessageCount - 1].id)
        for message in thread.messages.prefix(coveredMessageCount) { collector.append(message) }
        return collector.capture
    }

    static func identifiers(in text: String) -> Set<String> {
        let tokens = text.split { character in
            character != "_" && !character.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0) || CharacterSet.nonBaseCharacters.contains($0)
                    || $0.properties.generalCategory == .format
            }
        }
        return Set(tokens.filter {
            (3...128).contains($0.utf8.count) && $0.contains("_") && $0.contains(where: \.isLetter)
                && $0.utf8.allSatisfy { $0 < 128 }
        }.map(String.init))
    }
}
