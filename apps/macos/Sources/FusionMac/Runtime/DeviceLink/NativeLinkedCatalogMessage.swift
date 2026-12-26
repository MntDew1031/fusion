import Foundation

/// The messages of the linked library list. Only a device that asked with `catalog-v1_` gets one,
/// because an older device cannot read them.
enum NativeLinkedCatalogMessage: Equatable, Sendable {
    typealias Wire = NativeDeviceLinkWire
    static let maximumBodyBytes = 64_000
    static let maximumPage = 15
    static let maximumChatsPerRequest = 50

    struct Version: Equatable, Sendable {
        let epoch: String
        let revision: UInt64
    }

    struct Project: Equatable, Sendable {
        let projectID: String
        let legacyProjectID: String
        let name: String

        func json() throws -> String {
            try Wire.requireLibraryID(projectID)
            try Wire.requireUUID(legacyProjectID)
            try Wire.requireText(name, limit: 96)
            return "{\"projectId\":\(Wire.quoted(projectID)),\"legacyProjectId\":\(Wire.quoted(legacyProjectID))," +
                "\"name\":\(Wire.quoted(name))}"
        }
    }

    struct Chat: Equatable, Sendable {
        let threadID: String
        /// Nil for a chat without a project.
        let projectID: String?
        let title: String
        let updatedAt: Int64
        let activity: NativeLinkedLibraryCatalog.Activity
        /// The chat ID that the asking device already uses for this chat.
        let linkedChatID: String?

        func json() throws -> String {
            try Wire.requireUUID(threadID)
            if let projectID { try Wire.requireLibraryID(projectID) }
            try Wire.requireText(title, limit: 200)
            try Wire.requireTimestamp(updatedAt)
            if let linkedChatID { try Wire.requireID(linkedChatID) }
            return "{\"threadId\":\(Wire.quoted(threadID)),\"projectId\":\(projectID.map(Wire.quoted) ?? "null")," +
                "\"title\":\(Wire.quoted(title)),\"updatedAt\":\(updatedAt),\"activity\":\"\(activity.rawValue)\"" +
                (linkedChatID.map { ",\"linkedChatId\":\(Wire.quoted($0))" } ?? "") + "}"
        }
    }

    struct Page: Equatable, Sendable {
        let requestID: String
        let hostID: String
        let version: Version
        let page: Int
        let last: Bool
        let projects: [Project]
        let chats: [Chat]
    }

    struct Change: Equatable, Sendable {
        let epoch: String
        let from: UInt64
        let revision: UInt64
        var projects: [Project] = []
        var chats: [Chat] = []
        var removedProjects: [String] = []
        var removedChats: [String] = []
    }

    enum Refusal: String, Sendable {
        case projectUnavailable = "project_unavailable"
        case notReady = "not_ready"
    }

    case list(requestID: String, known: Version?, page: Int)
    case page(Page)
    case same(requestID: String, version: Version)
    case changed(Change)
    case stop
    case chats(requestID: String, projectID: String?, before: String?)
    case chatsPage(requestID: String, projectID: String?, chats: [Chat], next: String?)
    case refused(requestID: String, Refusal)

    var originatesFromDevice: Bool {
        switch self {
        case .list, .stop, .chats: true
        default: false
        }
    }

    func json() throws -> String {
        func id(_ key: String, _ value: String) throws -> String {
            try Wire.requireID(value)
            return "\"\(key)\":\(Wire.quoted(value))"
        }
        func epoch(_ value: String) throws -> String {
            try Wire.requireUUID(value)
            return "\"epoch\":\(Wire.quoted(value))"
        }
        func revision(_ key: String, _ value: UInt64) throws -> String {
            guard Self.revisions.contains(value) else { throw NativeDeviceLinkWireError.invalidEnvelope }
            return "\"\(key)\":\"\(value)\""
        }
        func number(_ page: Int) throws -> String {
            guard (0...Self.maximumPage).contains(page) else { throw NativeDeviceLinkWireError.invalidEnvelope }
            return "\"page\":\(page)"
        }
        func project(_ value: String?) throws -> String {
            guard let value else { return "\"projectId\":null" }
            try Wire.requireLibraryID(value)
            return "\"projectId\":\(Wire.quoted(value))"
        }
        func rows(_ projects: [Project]) throws -> String {
            guard Set(projects.map(\.projectID)).count == projects.count,
                  Set(projects.map(\.legacyProjectID)).count == projects.count else {
                throw NativeDeviceLinkWireError.invalidEnvelope
            }
            return try "\"projects\":[" + projects.map { try $0.json() }.joined(separator: ",") + "]"
        }
        func rows(_ chats: [Chat]) throws -> String {
            guard Set(chats.map(\.threadID)).count == chats.count else { throw NativeDeviceLinkWireError.invalidEnvelope }
            return try "\"chats\":[" + chats.map { try $0.json() }.joined(separator: ",") + "]"
        }
        func removed(_ key: String, _ ids: [String], _ check: (String) throws -> Void) throws -> String {
            guard Set(ids).count == ids.count else { throw NativeDeviceLinkWireError.invalidEnvelope }
            try ids.forEach(check)
            return "\"\(key)\":[" + ids.map(Wire.quoted).joined(separator: ",") + "]"
        }

        let fields: [String]
        switch self {
        case .list(let requestID, let known, let page):
            fields = try ["\"type\":\"listCatalog\"", id("requestId", requestID)] +
                (known.map { try [epoch($0.epoch), revision("revision", $0.revision)] } ?? []) + [number(page)]
        case .page(let page):
            try Wire.requireLibraryID(page.hostID)
            fields = try ["\"type\":\"catalogPage\"", id("requestId", page.requestID),
                          "\"hostId\":\(Wire.quoted(page.hostID))", epoch(page.version.epoch),
                          revision("revision", page.version.revision), number(page.page),
                          "\"last\":\(page.last ? "true" : "false")", rows(page.projects), rows(page.chats)]
        case .same(let requestID, let version):
            fields = try ["\"type\":\"catalogSame\"", id("requestId", requestID), epoch(version.epoch),
                          revision("revision", version.revision)]
        case .changed(let change):
            guard change.from < change.revision,
                  Set(change.projects.map(\.projectID)).isDisjoint(with: change.removedProjects),
                  Set(change.chats.map(\.threadID)).isDisjoint(with: change.removedChats) else {
                throw NativeDeviceLinkWireError.invalidEnvelope
            }
            fields = try ["\"type\":\"catalogChanged\"", epoch(change.epoch), revision("from", change.from),
                          revision("revision", change.revision), rows(change.projects), rows(change.chats),
                          removed("removedProjects", change.removedProjects, Wire.requireLibraryID),
                          removed("removedChats", change.removedChats, Wire.requireUUID)]
        case .stop:
            fields = ["\"type\":\"catalogStop\""]
        case .chats(let requestID, let projectID, let before):
            fields = try ["\"type\":\"listChats\"", id("requestId", requestID), project(projectID)] +
                (before.map { try [id("before", $0)] } ?? [])
        case .chatsPage(let requestID, let projectID, let chats, let next):
            guard chats.count <= Self.maximumChatsPerRequest, chats.allSatisfy({ $0.projectID == projectID }) else {
                throw NativeDeviceLinkWireError.invalidEnvelope
            }
            fields = try ["\"type\":\"chatsPage\"", id("requestId", requestID), project(projectID), rows(chats),
                          next.map { try id("next", $0) } ?? "\"next\":null"]
        case .refused(let requestID, let code):
            fields = try ["\"type\":\"catalogRefused\"", id("requestId", requestID), "\"code\":\"\(code.rawValue)\""]
        }
        let json = "{" + fields.joined(separator: ",") + "}"
        guard json.utf8.count <= Self.maximumBodyBytes else { throw NativeDeviceLinkWireError.invalidEnvelope }
        return json
    }

    /// Nil when the type is not one of these messages.
    static func parse(type: String, fields: [String: Any]) throws -> Self? {
        func keys(_ keys: Set<String>, optional: Set<String> = []) throws {
            try Wire.requireKeys(fields, keys.union(["type"]).union(optional.intersection(fields.keys)))
        }
        func id(_ key: String) throws -> String { try Wire.id(fields[key]) }
        func uuid(_ value: Any?) throws -> String {
            let value = try Wire.id(value)
            try Wire.requireUUID(value)
            return value
        }
        func library(_ value: Any?) throws -> String {
            let value = try Wire.id(value)
            try Wire.requireLibraryID(value)
            return value
        }
        func optionalLibrary(_ value: Any?) throws -> String? { value is NSNull ? nil : try library(value) }
        func revision(_ key: String) throws -> UInt64 {
            guard let text = fields[key] as? String, let value = UInt64(text), String(value) == text,
                  revisions.contains(value) else { throw NativeDeviceLinkWireError.invalidEnvelope }
            return value
        }
        func page() throws -> Int {
            let value = try Wire.timestamp(fields["page"])
            guard value <= maximumPage else { throw NativeDeviceLinkWireError.invalidEnvelope }
            return Int(value)
        }
        func list(_ key: String) throws -> [Any] {
            guard let list = fields[key] as? [Any] else { throw NativeDeviceLinkWireError.invalidEnvelope }
            return list
        }
        func row(_ value: Any, _ keys: Set<String>, optional: Set<String> = []) throws -> [String: Any] {
            guard let row = value as? [String: Any] else { throw NativeDeviceLinkWireError.invalidEnvelope }
            try Wire.requireKeys(row, keys.union(optional.intersection(row.keys)))
            return row
        }
        func projects() throws -> [Project] {
            try list("projects").map {
                let row = try row($0, ["projectId", "legacyProjectId", "name"])
                return try Project(projectID: library(row["projectId"]), legacyProjectID: uuid(row["legacyProjectId"]),
                                   name: Wire.text(row["name"], limit: 96))
            }
        }
        func chats() throws -> [Chat] {
            try list("chats").map {
                let row = try row($0, ["threadId", "projectId", "title", "updatedAt", "activity"], optional: ["linkedChatId"])
                guard let raw = row["activity"] as? String, let activity = NativeLinkedLibraryCatalog.Activity(rawValue: raw) else {
                    throw NativeDeviceLinkWireError.invalidEnvelope
                }
                return try Chat(threadID: uuid(row["threadId"]), projectID: optionalLibrary(row["projectId"]),
                                title: Wire.text(row["title"], limit: 200), updatedAt: Wire.timestamp(row["updatedAt"]),
                                activity: activity, linkedChatID: row["linkedChatId"].map { try Wire.id($0) })
            }
        }

        let message: Self
        switch type {
        case "listCatalog":
            try keys(["requestId", "page"], optional: ["epoch", "revision"])
            guard (fields["epoch"] == nil) == (fields["revision"] == nil) else {
                throw NativeDeviceLinkWireError.invalidEnvelope
            }
            message = try .list(requestID: id("requestId"),
                known: fields["epoch"].map { try Version(epoch: uuid($0), revision: revision("revision")) }, page: page())
        case "catalogPage":
            try keys(["requestId", "hostId", "epoch", "revision", "page", "last", "projects", "chats"])
            message = try .page(Page(requestID: id("requestId"), hostID: library(fields["hostId"]),
                version: Version(epoch: uuid(fields["epoch"]), revision: revision("revision")), page: page(),
                last: Wire.boolean(fields["last"]), projects: projects(), chats: chats()))
        case "catalogSame":
            try keys(["requestId", "epoch", "revision"])
            message = try .same(requestID: id("requestId"),
                                version: Version(epoch: uuid(fields["epoch"]), revision: revision("revision")))
        case "catalogChanged":
            try keys(["epoch", "from", "revision", "projects", "chats", "removedProjects", "removedChats"])
            message = try .changed(Change(epoch: uuid(fields["epoch"]), from: revision("from"), revision: revision("revision"),
                projects: projects(), chats: chats(), removedProjects: list("removedProjects").map(library),
                removedChats: list("removedChats").map(uuid)))
        case "catalogStop":
            try keys([])
            message = .stop
        case "listChats":
            try keys(["requestId", "projectId"], optional: ["before"])
            message = try .chats(requestID: id("requestId"), projectID: optionalLibrary(fields["projectId"]),
                                 before: fields["before"].map { try Wire.id($0) })
        case "chatsPage":
            try keys(["requestId", "projectId", "chats", "next"])
            message = try .chatsPage(requestID: id("requestId"), projectID: optionalLibrary(fields["projectId"]),
                                     chats: chats(), next: fields["next"] is NSNull ? nil : id("next"))
        case "catalogRefused":
            try keys(["requestId", "code"])
            guard let raw = fields["code"] as? String, let code = Refusal(rawValue: raw) else {
                throw NativeDeviceLinkWireError.invalidEnvelope
            }
            message = try .refused(requestID: id("requestId"), code)
        default:
            return nil
        }
        // Writing it again applies the size limit and the rules on repeated IDs.
        _ = try message.json()
        return message
    }

    /// At most 16 digits.
    private static let revisions: ClosedRange<UInt64> = 1...9_999_999_999_999_999
}

extension NativeDeviceLinkWire {
    static let catalogRequestPrefix = "catalog-v1_"
    static let catalogFeature = "catalog"

    static func isCatalogRequest(_ id: String) -> Bool { isRequest(id, prefix: catalogRequestPrefix) }

    static func requireUUID(_ value: String) throws {
        guard let uuid = UUID(uuidString: value), uuid.uuidString.lowercased() == value else {
            throw NativeDeviceLinkWireError.invalidEnvelope
        }
    }

    /// The fixed IDs of a computer and its projects.
    static func requireLibraryID(_ value: String) throws {
        try requireID(value)
        guard value.utf8.count == 43 else { throw NativeDeviceLinkWireError.invalidEnvelope }
    }
}
