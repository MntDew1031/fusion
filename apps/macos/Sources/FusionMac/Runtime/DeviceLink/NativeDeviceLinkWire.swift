import CoreFoundation
import Foundation
import FusionCore

enum NativeDeviceLinkMode: String, Codable, CaseIterable, Sendable {
    case askForApproval
    case approveForMe
    case fullAccessV2

    var rank: Int {
        switch self {
        case .askForApproval: 0
        case .approveForMe: 1
        case .fullAccessV2: 2
        }
    }
}

enum NativeDeviceLinkWireError: Error {
    case invalidPairing
    case invalidIdentity
    case invalidEnvelope
}

enum NativeDeviceLinkBody: Equatable, Sendable {
    struct Project: Equatable, Sendable {
        let id: String
        let name: String
    }

    struct Model: Equatable, Sendable {
        let id: String
        let name: String
        let provider: String

        func json() throws -> String {
            typealias Wire = NativeDeviceLinkWire
            try Wire.requireID(id)
            try Wire.requireText(name, limit: 200)
            try Wire.requireProvider(provider)
            return "{\"id\":\(Wire.quoted(id)),\"name\":\(Wire.quoted(name)),\"provider\":\(Wire.quoted(provider))}"
        }
    }

    enum FinishReason: String, Codable, Sendable {
        case complete, stopped, failed
    }

    enum ErrorCode: String, Codable, Sendable {
        case deviceOff = "device_off"
        case projectUnavailable = "project_unavailable"
        case approvalModeForbidden = "approval_mode_forbidden"
        case runBusy = "run_busy"
        case modelUnavailable = "model_unavailable"
        case startExpired = "start_expired"
        case deliveryUnconfirmed = "delivery_unconfirmed"
        /// Only for a start that names a chat. Older devices do not know it.
        case chatUnavailable = "chat_unavailable"
    }

    case listProjects(requestId: String)
    case projects(requestId: String, projects: [Project], supportsModels: Bool = false)
    /// The answer to a request that asks for the library list. Its features say what this computer offers.
    case catalogOffer(requestId: String, projects: [Project], features: [String])
    case catalog(NativeLinkedCatalogMessage)
    case history(NativeLinkedHistoryMessage)
    case computerName(name: String)
    case listModels(requestId: String)
    case models(requestId: String, models: [Model], defaultModelId: String?)
    case start(runId: String, chatId: String, projectId: String, mode: NativeDeviceLinkMode, prompt: String, modelId: String? = nil)
    /// A start that continues a chat of this computer from the library list.
    case startInChat(runId: String, chatId: String, projectId: String, threadId: String, mode: NativeDeviceLinkMode,
                     prompt: String, modelId: String? = nil)
    case startProjectless(runId: String, chatId: String, threadId: String?, mode: NativeDeviceLinkMode,
                          prompt: String, modelId: String? = nil)
    case started(runId: String)
    case reply(runId: String, text: String)
    case stop(runId: String)
    case finished(runId: String, reason: FinishReason)
    case approval(runId: String, approvalId: String, summary: String, deadline: Int64)
    case decision(runId: String, approvalId: String, allow: Bool)
    case approvalResult(runId: String, approvalId: String, allow: Bool)
    case error(runId: String, code: ErrorCode)

    var computerNameDigest: Data? {
        if case .computerName(let name) = self { return NativeDeviceLinkNames.digest(name) }
        return nil
    }

    var originatesFromPhone: Bool {
        switch self {
        case .listProjects, .listModels, .start, .startInChat, .startProjectless, .stop, .decision: true
        case .catalog(let message): message.originatesFromDevice
        case .history(let message): message.originatesFromDevice
        default: false
        }
    }

    /// Keep the field order of the reference peer's strict message schemas.
    /// The order is immaterial on receive, but using it reproduces reference ciphertext.
    func json() throws -> String {
        typealias Wire = NativeDeviceLinkWire
        func string(_ key: String, _ value: String) -> String {
            "\"\(key)\":" + Wire.quoted(value)
        }
        func id(_ key: String, _ value: String) throws -> String {
            try Wire.requireID(value)
            return string(key, value)
        }
        func text(_ key: String, _ value: String, _ byteLimit: Int) throws -> String {
            try Wire.requireText(value, limit: byteLimit)
            return string(key, value)
        }
        func flag(_ allow: Bool) -> String { "\"allow\":\(allow ? "true" : "false")" }
        var fields: [String]
        switch self {
        case .listProjects(let requestId):
            fields = [string("type", "listProjects"), try id("requestId", requestId)]
        case .projects(let requestId, let projects, let supportsModels):
            guard projects.count <= 48, !supportsModels || Wire.isModelDiscoveryRequest(requestId) else {
                throw NativeDeviceLinkWireError.invalidEnvelope
            }
            let entries = try projects.map { project in
                try "{" + id("id", project.id) + "," + text("name", project.name, 96) + "}"
            }
            fields = [string("type", "projects"), try id("requestId", requestId),
                      "\"projects\":[" + entries.joined(separator: ",") + "]"]
            if supportsModels { fields.append("\"features\":[\"models\"]") }
        case .catalogOffer(let requestId, let projects, let features):
            try Wire.requireCatalogOffer(requestId, features: features)
            guard projects.count <= 48 else { throw NativeDeviceLinkWireError.invalidEnvelope }
            let entries = try projects.map { project in
                try "{" + id("id", project.id) + "," + text("name", project.name, 96) + "}"
            }
            fields = [string("type", "projects"), try id("requestId", requestId),
                      "\"projects\":[" + entries.joined(separator: ",") + "]",
                      "\"features\":[" + features.map(Wire.quoted).joined(separator: ",") + "]"]
        case .catalog(let message):
            return try message.json()
        case .history(let message):
            return try message.json()
        case .computerName(let name):
            guard NativeDeviceLinkNames.normalizedComputerName(name) == name else {
                throw NativeDeviceLinkWireError.invalidEnvelope
            }
            fields = [string("type", "computerName"), try text("name", name, 80)]
        case .listModels(let requestId):
            fields = [string("type", "listModels"), try id("requestId", requestId)]
        case .models(let requestId, let models, let defaultModelId):
            let ids = Set(models.map(\.id))
            guard models.count <= Wire.maximumModels, ids.count == models.count,
                  defaultModelId.map(ids.contains) ?? true else {
                throw NativeDeviceLinkWireError.invalidEnvelope
            }
            let entries = try models.map { try $0.json() }
            let selected = try defaultModelId.map { try id("defaultModelId", $0) } ?? "\"defaultModelId\":null"
            fields = [string("type", "models"), try id("requestId", requestId),
                      "\"models\":[" + entries.joined(separator: ",") + "]", selected]
            let json = "{" + fields.joined(separator: ",") + "}"
            guard json.utf8.count <= Wire.maximumModelsBodyBytes else { throw NativeDeviceLinkWireError.invalidEnvelope }
            return json
        case .start(let runId, let chatId, let projectId, let mode, let prompt, let modelId):
            fields = [string("type", "start"), try id("runId", runId), try id("chatId", chatId),
                      try id("projectId", projectId), string("mode", mode.rawValue), try text("prompt", prompt, 16_384)]
            if let modelId { fields.append(try id("modelId", modelId)) }
        case .startInChat(let runId, let chatId, let projectId, let threadId, let mode, let prompt, let modelId):
            try Wire.requireUUID(threadId)
            fields = [string("type", "start"), try id("runId", runId), try id("chatId", chatId),
                      try id("projectId", projectId), string("threadId", threadId), string("mode", mode.rawValue),
                      try text("prompt", prompt, 16_384)]
            if let modelId { fields.append(try id("modelId", modelId)) }
        case .startProjectless(let runId, let chatId, let threadId, let mode, let prompt, let modelId):
            #if (!DEBUG || FUSION_RELEASE_BUILD) && !FUSION_LINKED_MACS_BETA
            guard threadId != nil else { throw NativeDeviceLinkWireError.invalidEnvelope }
            #endif
            fields = [string("type", "start"), try id("runId", runId), try id("chatId", chatId)]
            if let threadId {
                try Wire.requireUUID(threadId)
                fields.append(try id("threadId", threadId))
            }
            fields += [string("mode", mode.rawValue), try text("prompt", prompt, 16_384)]
            if let modelId { fields.append(try id("modelId", modelId)) }
        case .started(let runId):
            fields = [string("type", "started"), try id("runId", runId)]
        case .reply(let runId, let value):
            fields = [string("type", "reply"), try id("runId", runId), try text("text", value, 4096)]
        case .stop(let runId):
            fields = [string("type", "stop"), try id("runId", runId)]
        case .finished(let runId, let reason):
            fields = [string("type", "finished"), try id("runId", runId), string("reason", reason.rawValue)]
        case .approval(let runId, let approvalId, let summary, let deadline):
            try Wire.requireTimestamp(deadline)
            fields = [string("type", "approval"), try id("runId", runId), try id("approvalId", approvalId),
                      try text("summary", summary, 4096), "\"deadline\":\(deadline)"]
        case .decision(let runId, let approvalId, let allow):
            fields = [string("type", "decision"), try id("runId", runId), try id("approvalId", approvalId), flag(allow)]
        case .approvalResult(let runId, let approvalId, let allow):
            fields = [string("type", "approvalResult"), try id("runId", runId), try id("approvalId", approvalId), flag(allow)]
        case .error(let runId, let code):
            fields = [string("type", "error"), try id("runId", runId), string("code", code.rawValue)]
        }
        return "{" + fields.joined(separator: ",") + "}"
    }

    static func parse(_ object: Any?) throws -> Self {
        typealias Wire = NativeDeviceLinkWire
        guard let fields = object as? [String: Any], let type = fields["type"] as? String else {
            throw NativeDeviceLinkWireError.invalidEnvelope
        }
        func keys(_ keys: Set<String>) throws {
            try Wire.requireKeys(fields, keys.union(["type"]))
        }
        func id(_ key: String) throws -> String { try Wire.id(fields[key]) }
        func text(_ key: String, _ limit: Int) throws -> String { try Wire.text(fields[key], limit: limit) }
        switch type {
        case "listProjects":
            try keys(["requestId"])
            return try .listProjects(requestId: id("requestId"))
        case "projects":
            let requestId = try id("requestId")
            let supportsModels = fields["features"] != nil
            try keys(supportsModels ? ["requestId", "projects", "features"] : ["requestId", "projects"])
            let offer = supportsModels && Wire.isExtendedProjectProbe(requestId) ? fields["features"] as? [String] : nil
            if let offer {
                try Wire.requireCatalogOffer(requestId, features: offer)
            } else if supportsModels {
                guard Wire.isModelDiscoveryRequest(requestId), fields["features"] as? [String] == ["models"] else {
                    throw NativeDeviceLinkWireError.invalidEnvelope
                }
            }
            guard let rows = fields["projects"] as? [[String: Any]], rows.count <= 48 else {
                throw NativeDeviceLinkWireError.invalidEnvelope
            }
            let projects = try rows.map { row in
                try Wire.requireKeys(row, ["id", "name"])
                return try Project(id: Wire.id(row["id"]), name: Wire.text(row["name"], limit: 96))
            }
            if let offer { return .catalogOffer(requestId: requestId, projects: projects, features: offer) }
            return .projects(requestId: requestId, projects: projects, supportsModels: supportsModels)
        case "computerName":
            try keys(["name"])
            let name = try text("name", 80)
            guard NativeDeviceLinkNames.normalizedComputerName(name) == name else {
                throw NativeDeviceLinkWireError.invalidEnvelope
            }
            return .computerName(name: name)
        case "listModels":
            try keys(["requestId"])
            return try .listModels(requestId: id("requestId"))
        case "models":
            try keys(["requestId", "models", "defaultModelId"])
            guard let rows = fields["models"] as? [[String: Any]], rows.count <= Wire.maximumModels else {
                throw NativeDeviceLinkWireError.invalidEnvelope
            }
            let models = try rows.map { row in
                try Wire.requireKeys(row, ["id", "name", "provider"])
                return try Model(id: Wire.id(row["id"]), name: Wire.text(row["name"], limit: 200), provider: Wire.id(row["provider"]))
            }
            let defaultID = fields["defaultModelId"] is NSNull ? nil : try id("defaultModelId")
            let body = try Self.models(requestId: id("requestId"), models: models, defaultModelId: defaultID)
            _ = try body.json()
            return body
        case "start":
            let hasModel = fields["modelId"] != nil
            let hasThread = fields["threadId"] != nil
            let hasProject = fields["projectId"] != nil
            let base: Set<String> = ["runId", "chatId", "mode", "prompt"]
            #if (!DEBUG || FUSION_RELEASE_BUILD) && !FUSION_LINKED_MACS_BETA
            guard hasProject || hasThread else { throw NativeDeviceLinkWireError.invalidEnvelope }
            #endif
            try keys(base.union(hasModel ? ["modelId"] : []).union(hasThread ? ["threadId"] : [])
                .union(hasProject ? ["projectId"] : []))
            guard let raw = fields["mode"] as? String, let mode = NativeDeviceLinkMode(rawValue: raw) else {
                throw NativeDeviceLinkWireError.invalidEnvelope
            }
            if hasThread {
                let threadID = try id("threadId")
                try Wire.requireUUID(threadID)
                if !hasProject {
                    return try .startProjectless(runId: id("runId"), chatId: id("chatId"), threadId: threadID, mode: mode,
                                                 prompt: text("prompt", 16_384), modelId: hasModel ? id("modelId") : nil)
                }
                return try .startInChat(runId: id("runId"), chatId: id("chatId"), projectId: id("projectId"), threadId: threadID,
                                        mode: mode, prompt: text("prompt", 16_384), modelId: hasModel ? id("modelId") : nil)
            }
            #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
            if !hasProject {
                guard mode == .askForApproval else { throw NativeDeviceLinkWireError.invalidEnvelope }
                return try .startProjectless(runId: id("runId"), chatId: id("chatId"), threadId: nil, mode: mode,
                    prompt: text("prompt", 16_384), modelId: hasModel ? id("modelId") : nil)
            }
            #endif
            return try .start(runId: id("runId"), chatId: id("chatId"), projectId: id("projectId"),
                              mode: mode, prompt: text("prompt", 16_384), modelId: hasModel ? id("modelId") : nil)
        case "started":
            try keys(["runId"])
            return try .started(runId: id("runId"))
        case "reply":
            try keys(["runId", "text"])
            return try .reply(runId: id("runId"), text: text("text", 4096))
        case "stop":
            try keys(["runId"])
            return try .stop(runId: id("runId"))
        case "finished":
            try keys(["runId", "reason"])
            guard let raw = fields["reason"] as? String, let reason = FinishReason(rawValue: raw) else {
                throw NativeDeviceLinkWireError.invalidEnvelope
            }
            return try .finished(runId: id("runId"), reason: reason)
        case "approval":
            try keys(["runId", "approvalId", "summary", "deadline"])
            return try .approval(runId: id("runId"), approvalId: id("approvalId"),
                                 summary: text("summary", 4096), deadline: Wire.timestamp(fields["deadline"]))
        case "decision", "approvalResult":
            try keys(["runId", "approvalId", "allow"])
            let runId = try id("runId"), approvalId = try id("approvalId"), allow = try Wire.boolean(fields["allow"])
            return type == "decision"
                ? .decision(runId: runId, approvalId: approvalId, allow: allow)
                : .approvalResult(runId: runId, approvalId: approvalId, allow: allow)
        case "error":
            try keys(["runId", "code"])
            guard let raw = fields["code"] as? String, let code = ErrorCode(rawValue: raw) else {
                throw NativeDeviceLinkWireError.invalidEnvelope
            }
            return try .error(runId: id("runId"), code: code)
        default:
            if let message = try NativeLinkedHistoryMessage.parse(type: type, fields: fields) { return .history(message) }
            guard let message = try NativeLinkedCatalogMessage.parse(type: type, fields: fields) else {
                throw NativeDeviceLinkWireError.invalidEnvelope
            }
            return .catalog(message)
        }
    }
}

enum NativeDeviceLinkWire {
    static let maximumSafeTimestamp: Int64 = 9_007_199_254_740_991
    static let maximumModels = 200
    static let maximumModelsBodyBytes = 64_000

    static func isModelDiscoveryRequest(_ id: String) -> Bool { isRequest(id, prefix: "models-v1_") }

    static let projectlessProbe = "projectless-v1_"
    static let projectlessFeature = "projectless-reply-v1"
    #if (DEBUG && !FUSION_RELEASE_BUILD) || FUSION_LINKED_MACS_BETA
    static let newProjectlessChatFeature = "projectless-new-chat-v1"
    #endif

    static func isHistoryRequest(_ id: String) -> Bool {
        isRequest(id, prefix: NativeLinkedHistoryMessage.discoveryPrefix) || isHistoryOriginRequest(id)
    }

    static func isHistoryOriginRequest(_ id: String) -> Bool {
        isRequest(id, prefix: NativeLinkedHistoryMessage.originDiscoveryPrefix)
    }

    static func isExtendedProjectProbe(_ id: String) -> Bool {
        isCatalogRequest(id) || isRequest(id, prefix: projectlessProbe) || isHistoryRequest(id)
    }

    /// A device ignores features that it does not know, so later steps can add some.
    static func requireCatalogOffer(_ requestID: String, features: [String]) throws {
        guard isExtendedProjectProbe(requestID),
              (1...16).contains(features.count), features.contains("models"),
              Set(features).count == features.count else { throw NativeDeviceLinkWireError.invalidEnvelope }
        try features.forEach(requireID)
    }

    static func isRequest(_ id: String, prefix: String) -> Bool {
        id.hasPrefix(prefix) && isUUIDv4(String(id.dropFirst(prefix.count)))
    }

    static func isUUIDv4(_ value: String) -> Bool {
        guard let uuid = UUID(uuidString: value), uuid.uuidString.lowercased() == value else { return false }
        let components = value.split(separator: "-")
        return components[2].first == "4" && components[3].first.map { "89ab".contains($0) } == true
    }

    static func requireProvider(_ provider: String) throws {
        try requireID(provider)
        guard provider.utf8.allSatisfy({ !(65...90).contains($0) }) else {
            throw NativeDeviceLinkWireError.invalidEnvelope
        }
    }

    static func parseObject(_ bytes: Data) throws -> [String: Any] {
        guard String(data: bytes, encoding: .utf8) != nil else { throw NativeDeviceLinkWireError.invalidEnvelope }
        try StrictLocalJSONDocument.validate(bytes)
        guard let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw NativeDeviceLinkWireError.invalidEnvelope
        }
        return object
    }

    static func requireKeys(_ fields: [String: Any], _ keys: Set<String>) throws {
        guard Set(fields.keys) == keys else { throw NativeDeviceLinkWireError.invalidEnvelope }
    }

    static func requireID(_ id: String) throws {
        guard (1...64).contains(id.utf8.count), id.utf8.allSatisfy(isURLByte) else {
            throw NativeDeviceLinkWireError.invalidEnvelope
        }
    }

    static func requireText(_ text: String, limit: Int) throws {
        guard !text.isEmpty, text.utf8.count <= limit,
              text.utf8.allSatisfy({ $0 >= 32 || $0 == 9 || $0 == 10 || $0 == 13 }) else {
            throw NativeDeviceLinkWireError.invalidEnvelope
        }
    }

    static func id(_ value: Any?) throws -> String {
        guard let value = value as? String else { throw NativeDeviceLinkWireError.invalidEnvelope }
        try requireID(value)
        return value
    }

    static func text(_ value: Any?, limit: Int) throws -> String {
        guard let value = value as? String else { throw NativeDeviceLinkWireError.invalidEnvelope }
        try requireText(value, limit: limit)
        return value
    }

    static func timestamp(_ value: Any?) throws -> Int64 {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else {
            throw NativeDeviceLinkWireError.invalidEnvelope
        }
        let number = value.int64Value
        try requireTimestamp(number)
        guard value.doubleValue == Double(number) else { throw NativeDeviceLinkWireError.invalidEnvelope }
        return number
    }

    static func requireTimestamp(_ value: Int64) throws {
        guard (0...maximumSafeTimestamp).contains(value) else { throw NativeDeviceLinkWireError.invalidEnvelope }
    }

    static func boolean(_ value: Any?) throws -> Bool {
        guard let value = value as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else {
            throw NativeDeviceLinkWireError.invalidEnvelope
        }
        return value.boolValue
    }

    static func isURLByte(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 95
    }

    /// Use the same escapes as JSON.stringify for supported scalar strings.
    static func quoted(_ value: String) -> String {
        var bytes: [UInt8] = [34]
        for byte in value.utf8 {
            switch byte {
            case 34, 92: bytes.append(contentsOf: [92, byte])
            case 9: bytes.append(contentsOf: [92, 116])
            case 10: bytes.append(contentsOf: [92, 110])
            case 13: bytes.append(contentsOf: [92, 114])
            default: bytes.append(byte)
            }
        }
        bytes.append(34)
        return String(decoding: bytes, as: UTF8.self)
    }
}
