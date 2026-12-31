import Foundation
import FusionCore

struct NativeChatSyncSummary: Codable, Equatable, Sendable {
    let text: String
    let throughMessageId: UUID
    let createdAt: Int64
}

struct NativeChatSyncCitation: Codable, Equatable, Sendable {
    let label: String
    let url: String?

    // Hosted citation URLs are inert metadata here. The server validates their URL syntax.
    var fitsWireLimits: Bool { label.utf8.count <= 1_024 && (url?.utf16.count ?? 0) <= 2_048 }
}

struct NativeChatSyncAttachment: Codable, Equatable, Sendable {
    let fileName: String
    let size: Int64
}

enum NativeChatSyncMessageStatus: String, Codable, Equatable, Sendable {
    case completed, failed, partial
}

struct NativeChatSyncChat: Codable, Equatable, Sendable {
    let kind: String
    let chatId: UUID
    let revision: UInt64
    let title: String
    let createdAt: Int64
    let updatedAt: Int64
    let pinned: Bool
    let archived: Bool
    let summary: NativeChatSyncSummary?

    init(chatId: UUID, revision: UInt64, title: String, createdAt: Int64, updatedAt: Int64,
         pinned: Bool, archived: Bool, summary: NativeChatSyncSummary? = nil) {
        kind = "chat"; self.chatId = chatId; self.revision = revision; self.title = title
        self.createdAt = createdAt; self.updatedAt = updatedAt
        self.pinned = pinned; self.archived = archived; self.summary = summary
    }
}

struct NativeChatSyncMessage: Codable, Equatable, Sendable {
    let kind: String
    let chatId: UUID
    let messageId: UUID
    let createdAt: Int64
    let role: NativeChatMessageRole
    let text: String
    let reasoningSummary: String?
    let citations: [NativeChatSyncCitation]?
    let toolSummaries: [String]?
    let attachments: [NativeChatSyncAttachment]?
    let status: NativeChatSyncMessageStatus?
    let attachmentDetailsUnavailable: Bool?

    init(chatId: UUID, messageId: UUID, createdAt: Int64, role: NativeChatMessageRole,
         text: String, reasoningSummary: String? = nil,
         citations: [NativeChatSyncCitation]? = nil, toolSummaries: [String]? = nil,
         attachments: [NativeChatSyncAttachment]? = nil,
         status: NativeChatSyncMessageStatus? = nil,
         attachmentDetailsUnavailable: Bool? = nil) {
        kind = "message"; self.chatId = chatId; self.messageId = messageId
        self.createdAt = createdAt; self.role = role; self.text = text
        self.reasoningSummary = reasoningSummary; self.citations = citations
        self.toolSummaries = toolSummaries; self.attachments = attachments; self.status = status
        self.attachmentDetailsUnavailable = attachmentDetailsUnavailable
    }

    func nativeRecord() throws -> NativeChatMessageRecord {
        let content = nativeContent
        let reasoning = role == .assistant ? reasoningSummary : nil
        let hasAttachments = role == .user && (attachments?.isEmpty == false || attachmentDetailsUnavailable == true)
        let presentationStatus: NativeChatHostedPresentation.Status? = switch status {
        case .failed: .failed
        case .partial: .partial
        case .completed, nil: nil
        }
        let presentedAttachments = try attachments?.map {
            try NativeChatHostedAttachment(fileName: $0.fileName, size: $0.size)
        }
        let presentation = presentationStatus != nil || presentedAttachments != nil || attachmentDetailsUnavailable != nil
            ? try NativeChatHostedPresentation(status: presentationStatus, attachments: presentedAttachments,
                attachmentDetailsUnavailable: attachmentDetailsUnavailable) : nil
        do {
            return try NativeChatMessageRecord(id: messageId, role: role, content: content,
                createdAtMilliseconds: createdAt, reasoning: reasoning,
                composerAttachmentsIncluded: hasAttachments, isHostedWide: presentation != nil,
                hostedPresentation: presentation)
        } catch NativeChatLibraryError.invalidMessage {
            return try NativeChatMessageRecord(id: messageId, role: role, content: content,
                createdAtMilliseconds: createdAt, reasoning: reasoning,
                composerAttachmentsIncluded: hasAttachments, isHostedWide: true,
                hostedPresentation: presentation)
        }
    }

    var nativeContent: String {
        if role == .user, text.isEmpty, attachmentDetailsUnavailable == true {
            return "Attachment (details unavailable)"
        }
        guard role == .user, text.isEmpty, let attachments, !attachments.isEmpty else { return text }
        return attachments.map { "Attachment: \($0.fileName) (\($0.size) bytes)" }.joined(separator: "\n")
    }

    /// rc.21 checks assistant text against ECMAScript trimEnd. Keep the original
    /// native bytes in the local transcript, including on an echoed upload.
    var hostedText: String {
        guard role == .assistant else { return text }
        let scalars = text.unicodeScalars
        let last = scalars.lastIndex { scalar in
            switch scalar.value {
            case 0x0009...0x000D, 0x0020, 0x00A0, 0x1680, 0x2000...0x200A,
                 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF: false
            default: true
            }
        }
        return String(scalars[..<(last.map { scalars.index(after: $0) } ?? scalars.startIndex)])
    }

    func rebound(to chatID: UUID) -> Self {
        .init(chatId: chatID, messageId: messageId, createdAt: createdAt, role: role,
              text: text, reasoningSummary: reasoningSummary, citations: citations,
              toolSummaries: toolSummaries, attachments: attachments, status: status,
              attachmentDetailsUnavailable: attachmentDetailsUnavailable)
    }

    func validate() throws {
        guard kind == "message", createdAt >= 0,
              (citations?.count ?? 0) <= 64, (toolSummaries?.count ?? 0) <= 64,
              (attachments?.count ?? 0) <= 32,
              citations?.allSatisfy(\.fitsWireLimits) ?? true,
              toolSummaries?.allSatisfy({ $0.utf8.count <= 1_024 }) ?? true,
              attachments?.allSatisfy({ !$0.fileName.isEmpty && $0.fileName.utf8.count <= 255 &&
                  !$0.fileName.contains("/") && !$0.fileName.contains("\\") &&
                  $0.fileName.utf8.allSatisfy { $0 >= 32 && $0 != 127 } &&
                  $0.size >= 0 }) ?? true,
              attachmentDetailsUnavailable != false else {
            throw NativeChatLibraryError.invalidMessage
        }
        _ = try nativeRecord()
    }
}

struct NativeChatSyncTombstone: Codable, Equatable, Sendable {
    let kind: String
    let chatId: UUID
    let revision: UInt64
    let deletedAt: Int64

    let localOnly: Bool?
    let requestedByPerson: Bool?

    init(chatId: UUID, revision: UInt64, deletedAt: Int64, localOnly: Bool? = nil,
         requestedByPerson: Bool? = nil) {
        kind = "tombstone"; self.chatId = chatId; self.revision = revision; self.deletedAt = deletedAt
        self.localOnly = localOnly
        self.requestedByPerson = requestedByPerson
    }
}

struct NativeLocalChatTrashEntry: Equatable, Identifiable, Sendable {
    let tombstone: NativeChatSyncTombstone
    let title: String

    var id: UUID { tombstone.chatId }

    func canRestore(at now: Date) -> Bool {
        now.timeIntervalSince1970 < Double(tombstone.deletedAt) / 1_000 + 30 * 24 * 60 * 60
    }
}

struct NativeChatSyncSnapshot: Codable, Equatable, Sendable {
    let chat: NativeChatSyncChat
    let messages: [NativeChatSyncMessage]
    var localSummarySuppressedThrough: Int64?

    func validate() throws {
        guard chat.kind == "chat", chat.revision > 0, chat.createdAt >= 0,
              chat.updatedAt >= chat.createdAt,
              chat.title.utf8.count <= NativeChatSyncLimits.maxTitleBytes,
              localSummarySuppressedThrough.map({ $0 >= 0 }) ?? true,
              messages.count <= NativeChatFolderStore.maximumSyncSnapshotMessages,
              Set(messages.map(\.messageId)).count == messages.count,
              chat.summary.map({ summary in summary.text.utf8.count <= 64 * 1_024 &&
                  summary.createdAt >= 0 }) ?? true else {
            throw NativeChatLibraryError.invalidMessage
        }
        var byteEstimate = chat.title.utf8.count + (chat.summary?.text.utf8.count ?? 0)
        for message in messages {
            guard message.chatId == chat.chatId, message.createdAt <= chat.updatedAt else {
                throw NativeChatLibraryError.invalidMessage
            }
            try message.validate()
            let bytes = message.text.utf8.count + (message.reasoningSummary?.utf8.count ?? 0)
                + (message.citations ?? []).reduce(0) { $0 + $1.label.utf8.count + ($1.url?.utf8.count ?? 0) }
                + (message.toolSummaries ?? []).reduce(0) { $0 + $1.utf8.count }
                + (message.attachments ?? []).reduce(0) { $0 + $1.fileName.utf8.count }
            guard bytes <= 32 * 1_024 * 1_024 - byteEstimate else {
                throw NativeChatLibraryError.documentTooLarge
            }
            byteEstimate += bytes
        }
    }
}

enum NativeChatSyncMergeResult: Equatable, Sendable {
    case applied(UUID)
    case unchanged
    case conflictedCopy(UUID)
    case unreadableConflictCopy(UUID, String)
}
