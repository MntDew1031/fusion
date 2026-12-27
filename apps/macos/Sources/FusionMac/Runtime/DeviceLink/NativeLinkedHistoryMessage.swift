import Foundation
import FusionCore

/// Only a confirmed peer which explicitly probes for this protocol receives these messages.
enum NativeLinkedHistoryMessage: Equatable, Sendable {
    static let feature = "history-v1"
    static let discoveryPrefix = "history-v1_"
    static let originFeature = "history-origin-v1"
    static let originDiscoveryPrefix = "history-origin-v1_"
    static let maximumBodyBytes = 16_384
    static let maximumEntries = 20
    private static let maximumPartBytes = 2_048

    struct Query: Equatable, Sendable {
        let requestID: String
        let projectID: String?
        let threadID: String
    }

    enum Refusal: String, Sendable {
        case chatUnavailable = "chat_unavailable"
        case refreshRequired = "refresh_required"
        case notReady = "not_ready"
    }

    struct Entry: Equatable, Sendable {
        let id: UUID
        let role: NativeChatMessageRole
        let time: Int64
        let text: String?
        let moreBefore: Bool
        var hasAttachment = false
        var runID: String?
    }

    case read(Query, before: String?)
    case page(Query, entries: [Entry], next: String?)
    case refused(Query, Refusal)

    var originatesFromDevice: Bool {
        if case .read = self { return true }
        return false
    }

    func json() throws -> String {
        typealias Wire = NativeDeviceLinkWire
        let fields: (String, Query, [String])
        switch self {
        case .read(let query, let before):
            if let before { try Wire.requireUUID(before) }
            fields = ("readHistory", query, before.map { ["\"before\":" + Wire.quoted($0)] } ?? [])
        case .page(let query, let entries, let next):
            if let next { try Wire.requireUUID(next) }
            guard entries.count <= Self.maximumEntries, Set(entries.map(\.id)).count == entries.count else {
                throw NativeDeviceLinkWireError.invalidEnvelope
            }
            let rows = try entries.map { entry -> String in
                try Wire.requireTimestamp(entry.time)
                if let text = entry.text { try Wire.requireText(text, limit: Self.maximumPartBytes) }
                guard !entry.moreBefore || (entry.text != nil && next != nil) else {
                    throw NativeDeviceLinkWireError.invalidEnvelope
                }
                if let runID = entry.runID, !Wire.isUUIDv4(runID) {
                    throw NativeDeviceLinkWireError.invalidEnvelope
                }
                return "{\"id\":" + Wire.quoted(entry.id.uuidString.lowercased())
                    + ",\"role\":" + Wire.quoted(entry.role.rawValue)
                    + ",\"time\":\(entry.time),\"text\":" + (entry.text.map(Wire.quoted) ?? "null")
                    + ",\"moreBefore\":\(entry.moreBefore)"
                    + (entry.hasAttachment ? ",\"hasAttachment\":true" : "")
                    + (entry.runID.map { ",\"runId\":" + Wire.quoted($0) } ?? "") + "}"
            }
            fields = ("historyPage", query, ["\"entries\":[" + rows.joined(separator: ",") + "]",
                                           "\"next\":" + (next.map(Wire.quoted) ?? "null")])
        case .refused(let query, let code):
            fields = ("historyRefused", query, ["\"code\":" + Wire.quoted(code.rawValue)])
        }
        let (type, query, extra) = fields
        try Wire.requireID(query.requestID)
        try Wire.requireUUID(query.threadID)
        var members = ["\"type\":" + Wire.quoted(type), "\"requestId\":" + Wire.quoted(query.requestID)]
        if let projectID = query.projectID {
            try Wire.requireLibraryID(projectID)
            members.append("\"projectId\":" + Wire.quoted(projectID))
        }
        members.append("\"threadId\":" + Wire.quoted(query.threadID))
        let json = "{" + (members + extra).joined(separator: ",") + "}"
        guard json.utf8.count <= Self.maximumBodyBytes else { throw NativeDeviceLinkWireError.invalidEnvelope }
        return json
    }

    static func parse(type: String, fields: [String: Any]) throws -> Self? {
        typealias Wire = NativeDeviceLinkWire
        var common: Set<String> = ["type", "requestId", "threadId"]
        if fields["projectId"] != nil { common.insert("projectId") }
        let keys: Set<String>
        switch type {
        case "readHistory": keys = fields["before"] == nil ? common : common.union(["before"])
        case "historyPage": keys = common.union(["entries", "next"])
        case "historyRefused": keys = common.union(["code"])
        default: return nil
        }
        try Wire.requireKeys(fields, keys)
        let query = try Query(requestID: Wire.id(fields["requestId"]),
                              projectID: fields["projectId"].map { try Wire.id($0) },
                              threadID: Wire.id(fields["threadId"]))
        let message: Self
        switch type {
        case "readHistory":
            message = try .read(query, before: fields["before"].map { try Wire.id($0) })
        case "historyPage":
            guard let list = fields["entries"] as? [[String: Any]], list.count <= maximumEntries else {
                throw NativeDeviceLinkWireError.invalidEnvelope
            }
            let entries = try list.map { row -> Entry in
                var keys: Set<String> = ["id", "role", "time", "text", "moreBefore"]
                let hasAttachment = row["hasAttachment"] != nil
                if hasAttachment {
                    keys.insert("hasAttachment")
                    guard try Wire.boolean(row["hasAttachment"]) else {
                        throw NativeDeviceLinkWireError.invalidEnvelope
                    }
                }
                let runID = try row["runId"].map {
                    let id = try Wire.id($0)
                    guard Wire.isUUIDv4(id) else { throw NativeDeviceLinkWireError.invalidEnvelope }
                    return id
                }
                if runID != nil { keys.insert("runId") }
                try Wire.requireKeys(row, keys)
                let id = try Wire.id(row["id"])
                try Wire.requireUUID(id)
                guard let uuid = UUID(uuidString: id), let role = row["role"] as? String,
                      let role = NativeChatMessageRole(rawValue: role) else {
                    throw NativeDeviceLinkWireError.invalidEnvelope
                }
                return try .init(id: uuid, role: role, time: Wire.timestamp(row["time"]),
                                 text: row["text"] is NSNull ? nil : Wire.text(row["text"], limit: maximumPartBytes),
                                 moreBefore: Wire.boolean(row["moreBefore"]), hasAttachment: hasAttachment, runID: runID)
            }
            message = try .page(query, entries: entries, next: fields["next"] is NSNull ? nil : Wire.id(fields["next"]))
        default:
            guard let raw = fields["code"] as? String, let code = Refusal(rawValue: raw) else {
                throw NativeDeviceLinkWireError.invalidEnvelope
            }
            message = .refused(query, code)
        }
        _ = try message.json()
        return message
    }

    /// Kept in memory by the host. The peer receives only a random lookup token.
    struct Position: Equatable, Sendable {
        let storage: NativeChatLogicalHistoryPageCursor?
        var messageIndex: Int?
        var remainingBytes: Int?
    }

    struct Version: Equatable, Sendable {
        let lifecycle: UUID
        let revision: UInt64
    }

    static func makePage(_ query: Query, chunk: NativeChatLogicalHistoryPage, from position: Position,
                         token: String, viewer: NativeLinkedPhoneOrigin.Scope? = nil) throws -> (message: Self, next: Position?) {
        let rows = chunk.chunk.messages
        var index = position.messageIndex ?? rows.count - 1
        var remaining = position.remainingBytes
        var entries: [Entry] = []
        while index >= 0, entries.count < maximumEntries {
            guard rows.indices.contains(index) else { throw NativeDeviceLinkWireError.invalidEnvelope }
            let row = rows[index]
            let text = visibleText(row)
            let hasAttachment = row.composerAttachmentsIncluded || row.localAttachments != nil
                || row.hostedPresentation?.attachments?.isEmpty == false
                || row.hostedPresentation?.attachmentDetailsUnavailable == true
            let part = try text.map { try partBefore($0, end: remaining) }
            if remaining != nil, part == nil { throw NativeDeviceLinkWireError.invalidEnvelope }
            // A reasoning-only row has no visible message to replicate.
            if part == nil, !hasAttachment {
                index -= 1
                continue
            }
            let nextRemaining = part.flatMap { $0.start > 0 ? $0.start : nil }
            let origin = chunk.phoneOrigins[row.id]
            let runID = viewer.flatMap { scope in
                origin.flatMap { $0.scope == scope && $0.threadID == chunk.chunk.id ? $0.runID : nil }
            }
            let entry = Entry(id: row.id, role: row.role, time: row.createdAtMilliseconds,
                              text: part?.text, moreBefore: nextRemaining != nil, hasAttachment: hasAttachment,
                              runID: runID)
            let proposed = [entry] + entries
            guard (try? Self.page(query, entries: proposed, next: token).json()) != nil else {
                guard !entries.isEmpty else { throw NativeDeviceLinkWireError.invalidEnvelope }
                break
            }
            entries = proposed
            remaining = nextRemaining
            if remaining != nil { break }
            index -= 1
        }
        let next: Position?
        if index >= 0 {
            next = .init(storage: position.storage, messageIndex: index, remainingBytes: remaining)
        } else {
            next = chunk.earlier.map { .init(storage: $0) }
        }
        return (.page(query, entries: entries, next: next == nil ? nil : token), next)
    }

    private static func visibleText(_ row: NativeChatMessageRecord) -> String? {
        // This is the rendered message body. Reasoning, tool records, file
        // proposals, and attachment metadata live outside it.
        let visible = String(String.UnicodeScalarView(
            row.content.unicodeScalars.filter { $0.value >= 32 || [9, 10, 13].contains($0.value) }))
        let text = NativeChatPortableConversation.sanitizeLinkedHistoryText(visible)
        return text.isEmpty ? nil : text
    }

    private static func partBefore(_ text: String, end: Int?) throws -> (text: String, start: Int) {
        let bytes = text.utf8
        let offset = end ?? bytes.count
        guard offset > 0, offset <= bytes.count else { throw NativeDeviceLinkWireError.invalidEnvelope }
        let endIndex = bytes.index(bytes.startIndex, offsetBy: offset)
        var start = max(0, offset - maximumPartBytes)
        var startIndex = bytes.index(bytes.startIndex, offsetBy: start)
        while bytes[startIndex] & 0xC0 == 0x80 {
            start += 1
            bytes.formIndex(after: &startIndex)
        }
        guard let part = String(bytes: bytes[startIndex..<endIndex], encoding: .utf8) else {
            throw NativeDeviceLinkWireError.invalidEnvelope
        }
        return (part, start)
    }
}
