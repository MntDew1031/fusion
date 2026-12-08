import Foundation
import CoreFoundation

enum NativeCodexModelCatalogError: Error { case incomplete }

struct NativeCodexModel: Equatable, Sendable, Identifiable {
    let id: String
    let displayName: String
    /// Vendor model slug used by thread/start; selection identity remains model.id.
    let model: String
    let reasoningEfforts: [NativeModelReasoningEffort]?
    let defaultReasoningEffort: String?
    let isHidden: Bool
    let isDefault: Bool
    let supportsImageInput: Bool
    init(id: String, displayName: String, model: String? = nil,
         reasoningEfforts: [NativeModelReasoningEffort]? = nil,
         defaultReasoningEffort: String? = nil, isHidden: Bool = false, isDefault: Bool = false,
         supportsImageInput: Bool = true) {
        self.id = id; self.displayName = Self.consistentName(displayName); self.model = model ?? id
        self.reasoningEfforts = reasoningEfforts; self.defaultReasoningEffort = defaultReasoningEffort
        self.isHidden = isHidden; self.isDefault = isDefault
        self.supportsImageInput = supportsImageInput
    }
    /// The ChatGPT catalog writes "GPT-6.1 Terra" and Codex writes "GPT-6.1-Sol". Keep the
    /// provider's words and its "GPT-" prefix, with one space before each tier word.
    static func consistentName(_ name: String) -> String {
        guard name.hasPrefix("GPT-") else { return name }
        let parts = name.dropFirst(4).split(whereSeparator: { $0 == "-" || $0 == " " }).map(String.init)
        guard let version = parts.first, version.first?.isNumber == true,
              version.allSatisfy({ $0.isNumber || $0 == "." }), parts.count > 1,
              parts.dropFirst().allSatisfy({ $0.first?.isLetter == true }) else { return name }
        return "GPT-" + parts.joined(separator: " ")
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id.utf8.elementsEqual(rhs.id.utf8) && lhs.displayName == rhs.displayName &&
            lhs.model.utf8.elementsEqual(rhs.model.utf8) && lhs.reasoningEfforts == rhs.reasoningEfforts &&
            lhs.defaultReasoningEffort.map { Data($0.utf8) } == rhs.defaultReasoningEffort.map { Data($0.utf8) } &&
            lhs.isHidden == rhs.isHidden && lhs.isDefault == rhs.isDefault &&
            lhs.supportsImageInput == rhs.supportsImageInput
    }
    func supports(reasoningEffort: String) -> Bool {
        NativeModelReasoningEffort.isValid(reasoningEffort) &&
            reasoningEfforts?.contains { $0.effort.utf8.elementsEqual(reasoningEffort.utf8) } == true
    }
    static func parse(_ data: Data) throws -> [Self] {
        let page = try parsePage(data)
        guard page.nextCursor == nil else { throw NativeCodexModelCatalogError.incomplete }
        return page.models
    }
    struct Page: Sendable {
        let models: [NativeCodexModel]
        let identifiers: Set<String>
        let nextCursor: String?
    }
    static func validCursor(_ cursor: String) -> Bool {
        !cursor.isEmpty && cursor.utf8.count <= 1024 && !cursor.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
        }
    }
    static func parsePage(_ data: Data) throws -> Page {
        guard data.count <= 256 * 1024 else { throw NativeCodexTransportError.malformedFrame }
        try NativeCodexJSONStructure.validate(data)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = object["data"] as? [[String: Any]], entries.count <= 100 else {
            throw NativeCodexTransportError.malformedFrame
        }
        var nextCursor: String?
        if let raw = object["nextCursor"], !(raw is NSNull) {
            guard let cursor = raw as? String, validCursor(cursor) else { throw NativeCodexTransportError.malformedFrame }
            nextCursor = cursor
        }
        // Match the selection store: canonically equivalent model IDs are ambiguous choices.
        var identifiers = Set<String>()
        let models: [Self] = try entries.compactMap { entry in
            guard let id = entry["id"] as? String, let label = entry["displayName"] as? String,
                  let model = entry["model"] as? String,
                  [id, label, model].allSatisfy(NativeModelReasoningEffort.isValid),
                  identifiers.insert(id).inserted else { throw NativeCodexTransportError.malformedFrame }
            var efforts: [NativeModelReasoningEffort]?
            if let raw = entry["supportedReasoningEfforts"] {
                guard let options = raw as? [[String: Any]], options.count <= 32 else { throw NativeCodexTransportError.malformedFrame }
                var seen = Set<Data>()
                efforts = try options.map { option in
                    guard let effort = option["reasoningEffort"] as? String, NativeModelReasoningEffort.isValid(effort),
                          seen.insert(Data(effort.utf8)).inserted,
                          let description = option["description"] as? String, description.utf8.count <= 1024,
                          !description.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format })
                    else { throw NativeCodexTransportError.malformedFrame }
                    return NativeModelReasoningEffort(effort: effort, description: description)
                }
            }
            var defaultEffort: String?
            if let raw = entry["defaultReasoningEffort"] {
                guard let effort = raw as? String, NativeModelReasoningEffort.isValid(effort) else { throw NativeCodexTransportError.malformedFrame }
                if let efforts, !efforts.isEmpty, !efforts.contains(where: { $0.effort.utf8.elementsEqual(effort.utf8) }) {
                    throw NativeCodexTransportError.malformedFrame
                }
                defaultEffort = effort
            }
            var hidden = false
            if let raw = entry["hidden"] {
                guard let value = raw as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { throw NativeCodexTransportError.malformedFrame }
                hidden = value.boolValue
            }
            var isDefault = false
            if let raw = entry["isDefault"] {
                guard let value = raw as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { throw NativeCodexTransportError.malformedFrame }
                isDefault = value.boolValue
            }
            let modalities = try inputModalities(entry["inputModalities"])
            guard modalities.contains("text") else { return nil }
            return Self(id: id, displayName: label, model: model, reasoningEfforts: efforts,
                        defaultReasoningEffort: defaultEffort, isHidden: hidden, isDefault: isDefault,
                        supportsImageInput: modalities.contains("image"))
        }
        return Page(models: models, identifiers: identifiers, nextCursor: nextCursor)
    }

    /// The pinned CLI's legacy ModelInfo defaults to both text and image.
    static func inputModalities(_ raw: Any?) throws -> [String] {
        guard let raw else { return ["text", "image"] }
        guard let values = raw as? [String], values.count <= 8 else {
            throw NativeCodexTransportError.malformedFrame
        }
        return values
    }

    /// No caller receives a partial catalog, including when a later page fails.
    static func loadCatalog(fetchPage: @Sendable (String?) async throws -> Data) async throws -> [Self] {
        var models: [Self] = [], identifiers = Set<String>(), cursors = Set<Data>()
        var cursor: String?
        for _ in 0..<10 {
            try Task.checkCancellation()
            let page = try parsePage(await fetchPage(cursor))
            try Task.checkCancellation()
            guard identifiers.isDisjoint(with: page.identifiers) else { throw NativeCodexTransportError.malformedFrame }
            identifiers.formUnion(page.identifiers)
            guard identifiers.count <= 1000 else { throw NativeCodexModelCatalogError.incomplete }
            models.append(contentsOf: page.models)
            guard let next = page.nextCursor else { return models }
            guard cursors.insert(Data(next.utf8)).inserted else { throw NativeCodexTransportError.malformedFrame }
            cursor = next
        }
        throw NativeCodexModelCatalogError.incomplete
    }
}

enum NativeCodexTextEvent: Equatable, Sendable { case accepted, delta(String), completed(String) }

/// Per-Fusion-run validation. No vendor thread or item is reused across chats.
struct NativeCodexTextSession {
    static let maximumTextBytes = 16 * 1024
    let id: UUID
    let model: String
    var threadID: String?
    var turnID: String?
    var started = false
    var completed = false
    private var itemID: String?
    private var itemCompleted = false
    private var messages: [String] = []
    private(set) var text = ""
    private(set) var lastContextUsage: NativeCodexContextUsage?
    private var notificationCount = 0
    private var warningCount = 0
    private(set) var displayCounts = NativeCodexDisplayCounts()
    private var pendingWarningThreadID: String?

    private(set) var settings: NativeCodexThreadSettings
    private var settingsObserved = false

    init(id: UUID, model: String, reasoningEffort: String? = nil, cwd: String? = nil, modelProvider: String? = nil,
         acceptsAdditiveFields: Bool = false, expectsDangerFullAccess: Bool = false) {
        self.id = id; self.model = model
        settings = .init(model: model, reasoningEffort: reasoningEffort, cwd: cwd, modelProvider: modelProvider,
                         acceptsAdditiveFields: acceptsAdditiveFields, expectsDangerFullAccess: expectsDangerFullAccess)
    }

    mutating func startedThread(_ data: Data) throws {
        let object = try Self.object(data)
        guard threadID == nil, let thread = object["thread"] as? [String: Any] else {
            throw NativeCodexTransportError.textProtocolRejected(.threadShape)
        }
        guard Self.boolean(thread["ephemeral"]) == true else { throw NativeCodexTransportError.textProtocolRejected(.threadEphemeral) }
        guard Self.exactText(object["model"], model) else { throw NativeCodexTransportError.textProtocolRejected(.threadModel) }
        guard object["approvalPolicy"] as? String == "never" else { throw NativeCodexTransportError.textProtocolRejected(.threadApproval) }
        guard let roots = object["runtimeWorkspaceRoots"] as? [Any], roots.isEmpty else { throw NativeCodexTransportError.textProtocolRejected(.threadRoots) }
        guard let sandbox = object["sandbox"] as? [String: Any] else {
            throw NativeCodexTransportError.textProtocolRejected(.threadSandbox)
        }
        if settings.expectsDangerFullAccess {
            guard sandbox["writableRoots"] == nil, sandbox["type"] as? String == "dangerFullAccess",
                  sandbox["networkAccess"] == nil else {
                throw NativeCodexTransportError.textProtocolRejected(.threadSandbox)
            }
        } else {
            guard sandbox["writableRoots"] == nil, sandbox["type"] as? String == "readOnly",
                  Self.boolean(sandbox["networkAccess"]) == false else {
                throw NativeCodexTransportError.textProtocolRejected(.threadSandbox)
            }
        }
        guard let id = Self.identifier(thread["id"]) else { throw NativeCodexTransportError.textProtocolRejected(.threadIdentity) }
        guard pendingWarningThreadID == nil || pendingWarningThreadID == id else {
            throw NativeCodexTransportError.textProtocolRejected(.warning)
        }
        settings = try settings.bindingThreadResponse(object)
        pendingWarningThreadID = nil
        threadID = id
    }
    @discardableResult
    mutating func startedTurn(_ data: Data) throws -> NativeCodexTextEvent? {
        let object = try Self.object(data)
        guard threadID != nil, turnID == nil, let turn = object["turn"] as? [String: Any],
              turn["status"] as? String == "inProgress", let id = Self.identifier(turn["id"]),
              earlyStartedTurnID == nil || earlyStartedTurnID == id else {
            throw NativeCodexTransportError.malformedFrame
        }
        turnID = id
        guard earlyStartedTurnID != nil else { return nil }
        earlyStartedTurnID = nil
        started = true
        return .accepted
    }
    private var earlyStartedTurnID: String?

    mutating func receive(method: String, frame: Data, awaitingTurnReply: Bool = false) throws -> NativeCodexTextEvent? {
        notificationCount += 1
        let object = try Self.object(frame)
        guard notificationCount <= 4096,
              object["id"] == nil,
              object["method"] == nil || object["method"] as? String == method else { throw NativeCodexTransportError.unexpectedResponse }
        let p = object["params"] as? [String: Any] ?? [:]
        displayCounts.observe(method: method, object: object, params: p)
        if !NativeCodexProtocol.consumesNotification(method) { return nil }
        guard object["params"] == nil || object["params"] is [String: Any] else {throw NativeCodexTransportError.malformedFrame}
        if method != "turn/started", method != "error", let rawTurn = p["turnId"], !(rawTurn is NSNull) {
            guard let turnID, Self.exactText(rawTurn, turnID) else { throw NativeCodexTransportError.unexpectedResponse }
        }
        guard !completed else { throw NativeCodexTransportError.unexpectedResponse }
        if method == "warning" {
            // Installed 0.169.0 WarningNotification: required message, optional
            // threadId. The message is bounded then discarded, never model input
            // or an instruction to alter model/tool/sandbox admission.
            guard warningCount < 16 else {
                throw NativeCodexTransportError.malformedFrame
            }
            if let raw = p["threadId"], !(raw is NSNull) {
                guard let target = Self.identifier(raw) else { throw NativeCodexTransportError.malformedFrame }
                if let threadID {
                    guard target == threadID else { throw NativeCodexTransportError.unexpectedResponse }
                } else {
                    // A documented targeted warning can precede thread/start's
                    // response. It cannot establish ownership; the response must
                    // subsequently validate the same target before turn admission.
                    guard pendingWarningThreadID == nil || pendingWarningThreadID == target else {
                        throw NativeCodexTransportError.unexpectedResponse
                    }
                    pendingWarningThreadID = target
                }
            }
            warningCount += 1
            return nil
        }
        if method == "account/rateLimits/updated" {
            if let rawThread = p["threadId"], !(rawThread is NSNull) {
                guard let threadID, Self.exactText(rawThread, threadID) else { throw NativeCodexTransportError.unexpectedResponse }
            }
            return nil
        }
        if method == "thread/started" {
            guard let thread = p["thread"] as? [String: Any], thread["id"] as? String == threadID else { throw NativeCodexTransportError.unexpectedResponse }
            return nil
        }
        guard let threadID, p["threadId"] as? String == threadID else { throw NativeCodexTransportError.unexpectedResponse }
        if method == "thread/settings/updated" {
            guard !started, !settingsObserved else { throw NativeCodexTransportError.unexpectedResponse }
            _ = try NativeCodexProtocol.decode(frame)
            try settings.validate(p, threadID: threadID)
            settingsObserved = true
            return nil
        }
        if method == "thread/status/changed" { return nil }
        if method == "thread/name/updated" { return nil }
        if method == "error" {
            // ErrorNotification in the pinned 0.169.0 app-server: error (TurnError),
            // willRetry, threadId and turnId. Only the closed codexErrorInfo label is
            // read. The message and details are bounded, then discarded: they are
            // never shown, logged, saved or matched.
            guard let failure = p["error"] as? [String: Any], let retrying = Self.boolean(p["willRetry"]),
                  let reason = Self.reportedFailure(failure, settings: settings) else { throw NativeCodexTransportError.malformedFrame }
            if let raw = p["turnId"], !(raw is NSNull) {
                guard let target = Self.identifier(raw), turnID == nil || target == turnID else {
                    throw NativeCodexTransportError.unexpectedResponse
                }
            }
            if retrying { return nil }
            throw reason
        }
        if method == "turn/started" {
            guard !started, let turn = p["turn"] as? [String: Any], let notifiedID = Self.identifier(turn["id"]),
                  turn["status"] as? String == "inProgress",
                  p["turnId"] == nil || p["turnId"] as? String == notifiedID else {
                throw NativeCodexTransportError.unexpectedResponse
            }
            if turnID == nil, awaitingTurnReply, earlyStartedTurnID == nil {
                // An early notification supplies no authority until the correlated reply agrees.
                earlyStartedTurnID = notifiedID
                return nil
            }
            guard turnID == notifiedID else { throw NativeCodexTransportError.unexpectedResponse }
            started = true
            return .accepted
        }
        if method == "turn/completed" {
            guard let turn = p["turn"] as? [String: Any], let turnID, turn["id"] as? String == turnID else { throw NativeCodexTransportError.unexpectedResponse }
            guard started else { throw NativeCodexTransportError.unexpectedResponse }
            guard turn["status"] as? String == "completed" else {
                throw (turn["error"] as? [String: Any]).flatMap { Self.reportedFailure($0, settings: settings) } ?? .remoteFailure
            }
            guard itemCompleted, !text.isEmpty else { throw NativeCodexTransportError.malformedFrame }
            // Terminal summaries are display metadata; only the live item ledger supplies completion proof.
            displayCounts.observeTerminalMetadata(turn)
            completed = true; displayCounts.record(); return .completed(text)
        }
        guard let turnID, p["turnId"] as? String == turnID, started else { throw NativeCodexTransportError.unexpectedResponse }
        if let valid = NativeCodexProtocol.advisoryPayloadValid(method, params: p) {
            guard valid else { throw NativeCodexTransportError.malformedFrame }
            return nil
        }
        if method == "turn/moderationMetadata" {
            try NativeCodexProtocol.validateTurnModerationMetadata(frame, threadID: threadID, turnID: turnID)
            return nil
        }
        if method == "thread/tokenUsage/updated" {
            lastContextUsage = NativeCodexContextUsage.decode(params: p, threadID: threadID, turnID: turnID)
            return nil
        }
        if method == "item/agentMessage/delta" {
            guard !itemCompleted, p["itemId"] as? String == itemID,
                  let delta = p["delta"] as? String, !delta.isEmpty,
                  text.utf8.count + delta.utf8.count <= Self.maximumTextBytes else { throw NativeCodexTransportError.outputLimit }
            text += delta; return .delta(delta)
        }
        if method == "item/started" || method == "item/completed" {
            guard let item = p["item"] as? [String: Any], let type = item["type"] as? String else { throw NativeCodexTransportError.malformedFrame }
            if type == "userMessage" || type == "reasoning" { return nil }
            if type != "agentMessage" {
                guard !NativeCodexProtocol.isExecutionItem(type) else { throw NativeCodexTransportError.capabilityNotAdmitted }
                return nil
            }
            guard let id = Self.identifier(item["id"]) else { throw NativeCodexTransportError.unexpectedResponse }
            if method == "item/started" {
                guard itemID == nil || itemCompleted, messages.count < 16,
                      !messages.contains(id), item["text"] as? String == "" else { throw NativeCodexTransportError.unexpectedResponse }
                let separator = messages.isEmpty ? "" : "\n\n"
                guard text.utf8.count + separator.utf8.count <= Self.maximumTextBytes else { throw NativeCodexTransportError.outputLimit }
                itemID = id; itemCompleted = false; text += separator
                return separator.isEmpty ? nil : .delta(separator)
            }
            guard id == itemID, !itemCompleted else { throw NativeCodexTransportError.malformedFrame }
            messages.append(id); itemCompleted = true; return nil
        }
        if ["item/reasoning/summaryTextDelta", "item/reasoning/textDelta", "item/reasoning/summaryPartAdded"].contains(method) { return nil }
        throw NativeCodexTransportError.unexpectedResponse
    }
    /// Classifies a pinned TurnError by its closed `codexErrorInfo` label alone.
    /// Free text is never inspected, and an unknown label is a general failure.
    static func reportedFailure(_ failure: [String: Any], settings: NativeCodexThreadSettings? = nil) -> NativeCodexTransportError? {
        // Codex 0.174 may offer a steer with its error. Treat that hint as
        // display metadata and leave the original terminal classification intact.
        guard let message = failure["message"] as? String, message.utf8.count <= 65_536 else { return nil }
        if let details = failure["additionalDetails"], !(details is NSNull) {
            guard let details = details as? String, details.utf8.count <= 65_536 else { return nil }
        }
        switch failure["codexErrorInfo"] {
        case let label as String:
            switch label {
            case "unauthorized": return .signedOut
            case "modelNotFound": return .modelUnavailable
            case "usageLimitExceeded": return .usageLimit
            default: return .remoteFailure
            }
        case let object as [String: Any]:
            guard object.count == 1, let name = object.keys.first else { return nil }
            return ["httpConnectionFailed", "responseStreamConnectionFailed", "responseStreamDisconnected"].contains(name)
                ? .connectionDropped : .remoteFailure
        default:
            return .remoteFailure
        }
    }
    private static func object(_ data: Data) throws -> [String: Any] {
        guard data.count <= NativeCodexProtocol.maximumFrameBytes,
              let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw NativeCodexTransportError.malformedFrame }
        return value
    }
    private static func exactText(_ value: Any?, _ expected: String) -> Bool {
        guard let value = value as? String else { return false }
        return value.utf8.elementsEqual(expected.utf8)
    }
    private static func boolean(_ value: Any?) -> Bool? {
        guard let value = value as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }
    private static func identifier(_ value: Any?) -> String? {
        guard let value = value as? String, !value.isEmpty, value.utf8.count <= 256,
              value.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        return value
    }
}
