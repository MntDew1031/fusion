import Foundation
import FusionCore

enum NativeChatSyncLimits {
    static let maxTitleBytes = NativeChatLibraryLimits.maximumHostedTitleBytes
    static let maxMessageBytes = NativeChatLibraryLimits.maximumHostedMessageBytes
    static let maxChats = 5_000
    static let maxMessages = 250_000
    static let maxOwnerBytes = 512 * 1_024 * 1_024

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return encoder
    }
}

struct NativeHostedChatSyncSummary: Codable, Equatable, Sendable {
    let text: String
    let throughMessageId: String
    let createdAt: Int64
}

struct NativeHostedChatSyncChat: Codable, Equatable, Sendable {
    var kind = "chat"
    let chatId: String
    let revision: String
    let title: String
    let createdAt: Int64
    let updatedAt: Int64
    let pinned: Bool
    let archived: Bool
    let summary: NativeHostedChatSyncSummary?

    func detailsMatch(_ other: Self) -> Bool {
        chatId == other.chatId && title == other.title && createdAt == other.createdAt &&
            pinned == other.pinned && archived == other.archived && summary == other.summary
    }
}

struct NativeHostedChatSyncMessage: Codable, Equatable, Sendable {
    var kind = "message"
    let chatId: String
    let messageId: String
    let createdAt: Int64
    let role: NativeChatMessageRole
    let text: String
    let reasoningSummary: String?
    let citations: [NativeChatSyncCitation]?
    let toolSummaries: [String]?
    let attachments: [NativeChatSyncAttachment]?
    var status: NativeChatSyncMessageStatus? = nil
    var attachmentDetailsUnavailable: Bool? = nil
}

struct NativeHostedChatSyncTombstone: Codable, Equatable, Sendable {
    var kind = "tombstone"
    let chatId: String
    let revision: String
    let deletedAt: Int64
}

enum NativeChatSyncEntry: Codable, Equatable, Sendable {
    case chat(NativeHostedChatSyncChat)
    case message(NativeHostedChatSyncMessage)
    case tombstone(NativeHostedChatSyncTombstone)

    var chatID: String {
        switch self {
        case .chat(let chat): chat.chatId
        case .message(let message): message.chatId
        case .tombstone(let tombstone): tombstone.chatId
        }
    }

    private enum Key: String, CodingKey { case kind }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Key.self)
        switch try fields.decode(String.self, forKey: .kind) {
        case "chat": self = .chat(try NativeHostedChatSyncChat(from: decoder))
        case "message": self = .message(try NativeHostedChatSyncMessage(from: decoder))
        case "tombstone": self = .tombstone(try NativeHostedChatSyncTombstone(from: decoder))
        default: throw NativeChatSyncError.invalidResponse
        }
        try validate()
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .chat(let chat): try chat.encode(to: encoder)
        case .message(let message): try message.encode(to: encoder)
        case .tombstone(let tombstone): try tombstone.encode(to: encoder)
        }
    }

    func validate() throws {
        guard Self.identifier(chatID) else { throw NativeChatSyncError.invalidResponse }
        switch self {
        case .chat(let chat):
            guard Self.revision(chat.revision), chat.createdAt >= 0, chat.updatedAt >= 0,
                  chat.title.utf8.count <= NativeChatSyncLimits.maxTitleBytes,
                  chat.summary.map({ Self.identifier($0.throughMessageId) && $0.createdAt >= 0 &&
                      $0.text.utf8.count <= 64 * 1024 }) ?? true else { throw NativeChatSyncError.invalidResponse }

        case .message(let message):
            guard Self.identifier(message.messageId), message.createdAt >= 0,
                  message.text.utf8.count <= NativeChatSyncLimits.maxMessageBytes, (message.reasoningSummary?.utf8.count ?? 0) <= 64 * 1024,
                  (message.attachments?.count ?? 0) <= 32, (message.citations?.count ?? 0) <= 64,
                  (message.toolSummaries?.count ?? 0) <= 64,
                  message.attachments?.allSatisfy({ value in
                      value.size >= 0 && value.size <= 9_007_199_254_740_991 && value.fileName != "." && value.fileName != ".." &&
                          !value.fileName.isEmpty && value.fileName.utf8.count <= 255 &&
                          value.fileName.utf8.allSatisfy { $0 >= 32 && $0 != 127 && $0 != 47 && $0 != 92 }
                  }) ?? true,
                  message.citations?.allSatisfy(\.fitsWireLimits) ?? true,
                  message.toolSummaries?.allSatisfy({ $0.utf8.count <= 1_024 }) ?? true,
                  message.attachmentDetailsUnavailable != false,
                  try NativeChatSyncLimits.encoder().encode(message).count <= NativeChatSyncLimits.maxMessageBytes else {
                throw NativeChatSyncError.invalidResponse
            }

        case .tombstone(let row):
            guard Self.revision(row.revision), row.deletedAt >= 0 else { throw NativeChatSyncError.invalidResponse }
        }
    }

    static func identifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf16.count <= 240 && value.utf8.allSatisfy { $0 >= 32 && $0 != 127 }
    }

    static func revision(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
