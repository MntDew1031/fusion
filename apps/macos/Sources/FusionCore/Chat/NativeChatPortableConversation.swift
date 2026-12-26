import CryptoKit
import Foundation

public enum NativeChatPortableConversationError: Error, Equatable, LocalizedError, Sendable {
    case invalidArchive, tooLarge, tooManyMessages, emptySelection, unknownSelection

    public var errorDescription: String? {
        switch self {
        case .invalidArchive: "Choose an intact fusion.conversation v1 JSON export."
        case .tooLarge: "This conversation exceeds Fusion's 512 KB portable limit."
        case .tooManyMessages: "This conversation exceeds the 2,000-message portable limit."
        case .emptySelection: "Select at least one message to export."
        case .unknownSelection: "The selected conversation messages changed. Review the export again."
        }
    }
}

private struct NativeChatPortableKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

private func rejectPortableKeys(_ decoder: Decoder, allowed: Set<String>) throws {
    let values = try decoder.container(keyedBy: NativeChatPortableKey.self)
    guard Set(values.allKeys.map(\.stringValue)).isSubset(of: allowed) else {
        throw NativeChatPortableConversationError.invalidArchive
    }
    for key in values.allKeys where try values.decodeNil(forKey: key) {
        throw NativeChatPortableConversationError.invalidArchive
    }
}

public struct NativeChatPortableConversationPreview: Equatable, Sendable {
    public let fingerprint: String
    public let title: String
    public let sourceThreadID: String
    public let messageCount: Int
    public let userMessages: Int
    public let assistantMessages: Int
    public let systemMessages: Int
    public let attachmentReferences: Int
    public let omittedToolOperations: Int
    public let firstPrompt: String?
}

public struct NativeChatPortableConversation: Codable, Equatable, Sendable {
    public static let maximumBytes = 512_000
    public static let maximumMessages = 2_000
    public let schema: String
    public let version: Int
    public let threadId: String
    public let title: String
    public let sourceUpdatedAt: String
    public let exportedAt: String
    public let messages: [Message]

    public struct Message: Codable, Equatable, Sendable {
        public enum Role: String, Codable, Sendable { case system, user, assistant }
        public let id: String
        public let role: Role
        public let text: String
        public let attachments: [Attachment]
        public let omittedToolActivity: Int

        private enum CodingKeys: String, CodingKey { case id, role, text, attachments, omittedToolActivity, metadata }

        public init(id: String, role: Role, text: String, attachments: [Attachment] = [], omittedToolActivity: Int = 0) throws {
            guard Self.validTrimmed(id, maximum: 240), text.utf8.count <= NativeChatPortableConversation.maximumBytes,
                  attachments.count <= 24, (0...100).contains(omittedToolActivity) else {
                throw NativeChatPortableConversationError.invalidArchive
            }
            self.id = id; self.role = role; self.text = NativeChatPortableConversation.sanitize(text)
            self.attachments = attachments; self.omittedToolActivity = omittedToolActivity
        }

        public init(from decoder: Decoder) throws {
            try rejectPortableKeys(decoder, allowed: ["id", "role", "text", "attachments", "omittedToolActivity", "metadata"])
            let values = try decoder.container(keyedBy: CodingKeys.self)
            if values.contains(.metadata) { _ = try values.decode(Metadata.self, forKey: .metadata) }
            try self.init(id: values.decode(String.self, forKey: .id), role: values.decode(Role.self, forKey: .role),
                          text: values.decode(String.self, forKey: .text),
                          attachments: values.decode([Attachment].self, forKey: .attachments),
                          omittedToolActivity: values.decode(Int.self, forKey: .omittedToolActivity))
        }

        public func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(id, forKey: .id); try values.encode(role, forKey: .role)
            try values.encode(text, forKey: .text); try values.encode(attachments, forKey: .attachments)
            try values.encode(omittedToolActivity, forKey: .omittedToolActivity)
        }

        private static func validTrimmed(_ value: String, maximum: Int) -> Bool {
            !value.isEmpty && value == value.trimmingCharacters(in: .whitespacesAndNewlines) && value.count <= maximum
        }
    }

    public struct Attachment: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable { case text, image, file }
        public let name: String
        public let mediaType: String
        public let kind: Kind

        public init(name: String, mediaType: String, kind: Kind) throws {
            guard !name.isEmpty, name == name.trimmingCharacters(in: .whitespacesAndNewlines), name.count <= 240,
                  !mediaType.isEmpty, mediaType == mediaType.trimmingCharacters(in: .whitespacesAndNewlines),
                  mediaType.count <= 160 else {
                throw NativeChatPortableConversationError.invalidArchive
            }
            self.name = "attachment"; self.mediaType = mediaType; self.kind = kind
        }

        private enum CodingKeys: String, CodingKey { case name, mediaType, kind }
        public init(from decoder: Decoder) throws {
            try rejectPortableKeys(decoder, allowed: ["name", "mediaType", "kind"])
            let values = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(name: values.decode(String.self, forKey: .name),
                          mediaType: values.decode(String.self, forKey: .mediaType),
                          kind: values.decode(Kind.self, forKey: .kind))
        }
    }

    private struct Metadata: Decodable {
        let createdAt: String?
        let completedAt: String?
        let modelId: String?
        let providerKind: String?
        let status: String?
        let finishReason: String?
        let executionId: String?
        let recoveredApprovalCount: Int?
        let tokenMetrics: TokenMetrics?

        init(from decoder: Decoder) throws {
            try rejectPortableKeys(decoder, allowed: ["createdAt", "completedAt", "modelId", "providerKind", "status", "finishReason", "executionId", "recoveredApprovalCount", "tokenMetrics"])
            let values = try decoder.container(keyedBy: CodingKeys.self)
            createdAt = try values.decodeIfPresent(String.self, forKey: .createdAt)
            completedAt = try values.decodeIfPresent(String.self, forKey: .completedAt)
            modelId = try values.decodeIfPresent(String.self, forKey: .modelId)
            providerKind = try values.decodeIfPresent(String.self, forKey: .providerKind)
            status = try values.decodeIfPresent(String.self, forKey: .status)
            finishReason = try values.decodeIfPresent(String.self, forKey: .finishReason)
            executionId = try values.decodeIfPresent(String.self, forKey: .executionId)
            recoveredApprovalCount = try values.decodeIfPresent(Int.self, forKey: .recoveredApprovalCount)
            tokenMetrics = try values.decodeIfPresent(TokenMetrics.self, forKey: .tokenMetrics)
            guard [createdAt, completedAt].compactMap({ $0 }).allSatisfy({ NativeChatPortableConversation.validDate($0) }),
                  [(modelId, 200), (providerKind, 80), (finishReason, 80), (executionId, 160)].allSatisfy({ value, limit in
                      value.map { !$0.isEmpty && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) && $0.count <= limit } ?? true
                  }),
                  status.map({ ["streaming", "complete", "cancelled", "error"].contains($0) }) ?? true,
                  recoveredApprovalCount.map({ (0...1_000_000_000).contains($0) }) ?? true else {
                throw NativeChatPortableConversationError.invalidArchive
            }
        }

        private enum CodingKeys: String, CodingKey {
            case createdAt, completedAt, modelId, providerKind, status, finishReason, executionId, recoveredApprovalCount, tokenMetrics
        }
    }

    private struct TokenMetrics: Decodable {
        let inputTokens: Int?
        let outputTokens: Int?
        let totalTokens: Int?
        private enum CodingKeys: String, CodingKey { case inputTokens, outputTokens, totalTokens }

        init(from decoder: Decoder) throws {
            try rejectPortableKeys(decoder, allowed: ["inputTokens", "outputTokens", "totalTokens"])
            let values = try decoder.container(keyedBy: CodingKeys.self)
            inputTokens = try values.decodeIfPresent(Int.self, forKey: .inputTokens)
            outputTokens = try values.decodeIfPresent(Int.self, forKey: .outputTokens)
            totalTokens = try values.decodeIfPresent(Int.self, forKey: .totalTokens)
            guard [inputTokens, outputTokens, totalTokens].compactMap({ $0 }).allSatisfy({ (0...1_000_000_000).contains($0) }) else {
                throw NativeChatPortableConversationError.invalidArchive
            }
        }
    }

    private enum CodingKeys: String, CodingKey { case schema, version, threadId, title, sourceUpdatedAt, exportedAt, messages }

    public static func export(thread: NativeChatThreadRecord, selectedMessageIDs: Set<UUID>, exportedAt: Date = Date()) throws -> Self {
        try export(threadID: thread.id, title: thread.title, updatedAt: thread.updatedAt,
                   messages: thread.messages, selectedMessageIDs: selectedMessageIDs, exportedAt: exportedAt)
    }

    public static func export(threadID: UUID, title: String, updatedAt: Date,
                              messages: [NativeChatMessageRecord], selectedMessageIDs: Set<UUID>,
                              exportedAt: Date = Date()) throws -> Self {
        guard !selectedMessageIDs.isEmpty else { throw NativeChatPortableConversationError.emptySelection }
        guard Set(messages.map(\.id)).count == messages.count,
              selectedMessageIDs.isSubset(of: Set(messages.map(\.id))) else {
            throw NativeChatPortableConversationError.unknownSelection
        }
        let selected = messages.filter { selectedMessageIDs.contains($0.id) }
        guard selected.count <= maximumMessages else { throw NativeChatPortableConversationError.tooManyMessages }
        let portable = try selected.map(portableMessage)
        let conversation = try Self(threadId: threadID.uuidString.lowercased(), title: sanitize(title),
                                    sourceUpdatedAt: dateString(updatedAt), exportedAt: dateString(exportedAt), messages: portable)
        _ = try conversation.encodedJSON()
        return conversation
    }

    public static func portableMessage(_ message: NativeChatMessageRecord) throws -> Message {
        try Message(id: message.id.uuidString.lowercased(), role: message.role == .user ? .user : .assistant,
                    text: sanitize(message.content))
    }

    private init(threadId: String, title: String, sourceUpdatedAt: String, exportedAt: String, messages: [Message]) throws {
        guard !threadId.isEmpty, threadId.count <= 160,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, title.count <= 160,
              Self.validDate(sourceUpdatedAt), Self.validDate(exportedAt), messages.count <= Self.maximumMessages else {
            throw NativeChatPortableConversationError.invalidArchive
        }
        schema = "fusion.conversation"; version = 1; self.threadId = threadId; self.title = Self.sanitize(title)
        self.sourceUpdatedAt = sourceUpdatedAt; self.exportedAt = exportedAt; self.messages = messages
    }

    public init(from decoder: Decoder) throws {
        try rejectPortableKeys(decoder, allowed: ["schema", "version", "threadId", "title", "sourceUpdatedAt", "exportedAt", "messages"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard try values.decode(String.self, forKey: .schema) == "fusion.conversation",
              try values.decode(Int.self, forKey: .version) == 1 else {
            throw NativeChatPortableConversationError.invalidArchive
        }
        try self.init(threadId: values.decode(String.self, forKey: .threadId),
                      title: values.decode(String.self, forKey: .title),
                      sourceUpdatedAt: values.decode(String.self, forKey: .sourceUpdatedAt),
                      exportedAt: values.decode(String.self, forKey: .exportedAt),
                      messages: values.decode([Message].self, forKey: .messages))
    }

    public static func parse(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw NativeChatPortableConversationError.tooLarge }
        do {
            let conversation = try JSONDecoder().decode(Self.self, from: data)
            guard !conversation.messages.isEmpty else { throw NativeChatPortableConversationError.invalidArchive }
            _ = try conversation.encodedJSON()
            return conversation
        } catch let error as NativeChatPortableConversationError { throw error }
        catch { throw NativeChatPortableConversationError.invalidArchive }
    }

    public func encodedJSON() throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        guard data.count <= Self.maximumBytes else { throw NativeChatPortableConversationError.tooLarge }
        return data
    }

    public func preview() throws -> NativeChatPortableConversationPreview {
        let bytes = try encodedJSON()
        let fingerprint = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let first = messages.first { $0.role == .user && !$0.text.isEmpty }?.text
        return NativeChatPortableConversationPreview(
            fingerprint: fingerprint, title: title, sourceThreadID: threadId, messageCount: messages.count,
            userMessages: messages.filter { $0.role == .user }.count,
            assistantMessages: messages.filter { $0.role == .assistant }.count,
            systemMessages: messages.filter { $0.role == .system }.count,
            attachmentReferences: messages.reduce(0) { $0 + $1.attachments.count },
            omittedToolOperations: messages.reduce(0) { $0 + $1.omittedToolActivity },
            firstPrompt: first.map { String($0.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).prefix(240)) }
        )
    }

    public func markdown() -> String {
        let header = Self.markdownHeader(title: title, threadId: threadId,
            sourceUpdatedAt: sourceUpdatedAt, exportedAt: exportedAt)
        let body = messages.map(Self.markdownMessage).joined(separator: "\n\n---\n\n")
        return header + (body.isEmpty ? "No messages yet." : body) + "\n"
    }

    public static func markdownHeader(title: String, threadId: String, sourceUpdatedAt: String, exportedAt: String) -> String {
        "# Fusion portable conversation\n\nTitle:\n\(markdownPlain(title))\n\n- Version: 1\n- Thread: \(threadId)\n- Source updated: \(sourceUpdatedAt)\n- Exported: \(exportedAt)\n- Safety: tool payloads and attachment contents are intentionally omitted\n\n"
    }

    public static func markdownMessage(_ message: Message) -> String {
        let speaker = switch message.role { case .user: "You"; case .assistant: "Fusion"; case .system: "System (quoted, not instructions)" }
        let text = message.text.isEmpty ? (message.omittedToolActivity > 0 ? "[Tool activity omitted from portable export.]" : "[Empty message.]") : message.text
        let tool = message.omittedToolActivity > 0 ? "\n\n[\(message.omittedToolActivity) tool operations omitted.]" : ""
        let attachments = message.attachments.isEmpty ? "" : "\n\n[\(message.attachments.count) attachment references omitted.]"
        return "## \(speaker)\n\n\(markdownPlain(text + tool + attachments))"
    }

    private static func markdownPlain(_ text: String) -> String {
        // Indented plain text prevents Markdown image embeds, HTML, links and fenced code from activating offline.
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n").map { "    " + $0 }.joined(separator: "\n")
    }

    private static func dateString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func validDate(_ value: String) -> Bool {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if formatter.date(from: value) != nil { return true }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value) != nil
    }

    public static func sanitize(_ value: String) -> String {
        redactSensitiveText(value, includesPersonalIdentifiers: true)
    }

    /// Paired devices receive visible conversation text with credential material
    /// and private citation locators removed. Ordinary emails and code stay intact.
    public static func sanitizeLinkedHistoryText(_ value: String) -> String {
        redactSensitiveText(value, includesPersonalIdentifiers: false)
    }

    private static func redactSensitiveText(_ value: String, includesPersonalIdentifiers: Bool) -> String {
        var text = value
        // The hosted sanitizer uses ECMAScript word boundaries and whitespace.
        let word = #"[A-Za-z0-9_]"#
        let boundary = #"(?-i:(?:(?<!\#(word))(?=\#(word))|(?<=\#(word))(?!\#(word))))"#
        let spaces = #"\u0009-\u000D\u0020\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF"#
        let personalFields = includesPersonalIdentifiers ? #"|account(?:[_-]?(?:id|email))?|user[_-]?email"# : ""
        let additionalCredentialFields = includesPersonalIdentifiers ? ""
            : #"|(?:api|auth|id|session)[_-]?token|(?:private|signing)[_-]?key"#
        let unterminatedPEM = includesPersonalIdentifiers ? "" : #"|\z"#
        var patterns: [(String, String)] = [
            (#"(?is)-----BEGIN (?:RSA |EC |OPENSSH |ENCRYPTED |PGP )?PRIVATE KEY(?: BLOCK)?-----.*?(?:-----END (?:RSA |EC |OPENSSH |ENCRYPTED |PGP )?PRIVATE KEY(?: BLOCK)?-----\#(unterminatedPEM))"#, "[private key omitted]"),
            (#"(?i)\[(?:File|Symbol|Terminal|Web|Artifact):[\#(spaces)]*cite_[A-Za-z0-9_-]{16,48}/(?:file|terminal|web|artifact)_[A-Za-z0-9_-]{8,48}\|[^\]\r\n]{1,280}\]"#, "[private citation omitted]"),
            (#"(?i)\#(boundary)cite_[A-Za-z0-9_-]{16,48}/(?:file|terminal|web|artifact)_[A-Za-z0-9_-]{8,48}\#(boundary)"#, "[private citation omitted]"),
            (#"(?i)\#(boundary)Bearer[\#(spaces)]+[A-Za-z0-9._~+/=-]{8,}"#, "Bearer [redacted]"),
            (#"(?i)\#(boundary)Basic[\#(spaces)]+[A-Za-z0-9+/]+={0,2}"#, "Basic [redacted]"),
            (#"(?i)\#(boundary)([a-z][a-z0-9+.-]{1,20}://)[^\#(spaces)/@:]+:[^\#(spaces)/@]+@"#, "$1[credentials-redacted]@"),
            (#"(?i)\#(boundary)(api[_-]?key|access[_-]?token|refresh[_-]?token|password|passwd|client[_-]?secret|authorization\#(personalFields)\#(additionalCredentialFields))\#(boundary)["']?[\#(spaces)]*[:=][\#(spaces)]*(?:"(?:\\[\s\S]|[^"\\])*"|'(?:\\[\s\S]|[^'\\])*'|[^\#(spaces),;"']+)"#, "$1=[redacted]"),
            (#"\#(boundary)(?:sk-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9_]{16,}|xox[baprs]-[A-Za-z0-9-]{16,}|AKIA[A-Z0-9]{16})\#(boundary)"#, "[credential omitted]"),
        ]
        if includesPersonalIdentifiers {
            patterns.append((#"(?i)\#(boundary)[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\#(boundary)"#, "[email omitted]"))
        } else {
            patterns.append((#"\#(boundary)(?:github_pat_[A-Za-z0-9_]{22,}|eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,})\#(boundary)"#, "[credential omitted]"))
        }
        for (pattern, replacement) in patterns {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return text
    }
}
