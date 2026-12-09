import CryptoKit
import Foundation
import OSLog

/// Created only at the vendor parser boundary. Native handler, persistence,
/// transport and cleanup failures retain their own identity and precedence.
struct NativeClaudeWorkspaceProtocolFailure: Error, Equatable, LocalizedError, Sendable {
    var errorDescription: String? {
        "Fusion could not read Claude's workspace response. The agent run stopped. [claude-workspace-protocol]"
    }
}

struct NativeClaudeWorkspaceCapabilityUnavailable: Error, Equatable, Sendable {
    let version: String
    var message: String { "Agent mode isn't available with Claude Code \(version) yet. This chat will continue in chat mode." }
}

/// Compatibility diagnostics expose counts and closed rejection codes.
enum NativeClaudeWorkspaceDiagnostic {
    struct IgnoredMetadata: Sendable {
        static let maximumKeysPerRun = NativeCLIDisplayDiagnostics.maxCount
        private(set) var total = 0
        private(set) var frameCount = 0

        mutating func beginFrame() { frameCount = 0 }
        mutating func observe(_ fields: [Data: Data]) {
            let added = min(fields.count, Self.maximumKeysPerRun - total)
            frameCount += added
            total += added
        }
    }

    struct UnknownKey: Equatable, Sendable {
        let keySHA256: String
        let kind: String
    }

    struct KnownFieldKind: Equatable, Sendable {
        let name: String
        let kind: String
    }

    struct SchemaShape: Equatable, Sendable {
        let location: String
        let profile: String
        let requiredPresent: Int
        let requiredMissing: Int
        let extraCount: Int
        let inputTransformationsKind: String
        let recognizedMetadataInvalid: Int
        let unknownKeys: [UnknownKey]
        let overflowCount: Int
        let systemSubtype: String?
        let knownFieldKinds: [KnownFieldKind]
        let collectionShape: String?
    }

    struct StreamShape: Equatable {
        let kind: String
        let timing: String
        let eventRequiredPresent: Int
        let eventRequiredMissing: Int
        let eventOptionalPresent: Int
        let eventExtra: Int
        let envelopeExtra: Int
        let messageRequiredPresent: Int
        let messageRequiredMissing: Int
        let messageOptionalPresent: Int
        let messageExtra: Int
        let deltaRequiredPresent: Int
        let deltaRequiredMissing: Int
        let deltaOptionalPresent: Int
        let deltaExtra: Int
        let stopReason: String
        let stopReasonType: String
        let stopSequenceType: String
        let containerType: String
        let usageType: String
        let contextType: String
    }

    enum Stage: String {
        case preflight, launch, run, delivery
        case frame, initialize, control, system, stream, assistant, echo, result, unknown
        case rateLimit, toolProgress, toolSummary, authStatus, promptSuggestion, keepAlive
    }

    static func stage(for type: String) -> Stage {
        switch type {
        case "control_response": .initialize
        case "control_request": .control
        case "system": .system
        case "stream_event": .stream
        case "assistant": .assistant
        case "user": .echo
        case "result": .result
        case "rate_limit_event": .rateLimit
        case "tool_progress": .toolProgress
        case "tool_use_summary": .toolSummary
        case "auth_status": .authStatus
        case "prompt_suggestion": .promptSuggestion
        case "keep_alive": .keepAlive
        default: .unknown
        }
    }

    static func code(for error: Error) -> String {
        if error is NativeClaudeWorkspacePluginUnsupported { return "plugin-unsupported" }
        if error is NativeClaudeWorkspaceProtocolFailure { return "workspace-protocol" }
        let runtime = (error as? NativeClaudeReportedAPIError)?.failure ?? (error as? NativeRuntimeError)
        if case .runtimeFailure(let code, _, _)? = runtime {
            switch code {
            case "claude-workspace-account-rejected": return "workspace-account-rejected"
            case "claude-workspace-rate-limited": return "workspace-rate-limited"
            case "claude-workspace-provider-error": return "workspace-provider-error"
            default: return "other"
            }
        }
        if let error = error as? NativeSubscriptionToolError {
            switch error {
            case .invalidIdentity: return "tool-identity"
            case .invalidJSON: return "tool-json"
            case .unsupported: return "tool-unsupported"
            case .stale: return "tool-stale"
            case .busy: return "tool-busy"
            case .replay: return "tool-replay"
            case .limit: return "tool-limit"
            case .invalidResult: return "tool-result"
            case .invalidPhase: return "tool-phase"
            case .terminal: return "tool-terminal"
            case .transfer: return "tool-transfer"
            }
        }
        if let error = error as? NativeClaudeAccountError {
            switch error {
            case .childExited: return "child-exited"
            case .cleanupIncomplete: return "cleanup-incomplete"
            case .cancelled: return "cancelled"
            case .timedOut: return "timeout"
            default: return "account"
            }
        }
        return error is CancellationError ? "cancelled" : "other"
    }

    static func record(_ error: Error, at stage: Stage) {
        let code = code(for: error)
        Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "ClaudeWorkspace")
            .error("Claude workspace failure stage=\(stage.rawValue, privacy: .public) code=\(code, privacy: .public)")
    }

    /// Diagnostic-only schemas mirror the parser; they never authorize a field.
    /// Strict extraction preserves decoded UTF-8 key identity and rejects
    /// duplicate keys before hashing. Unknown field names and all values stay private.
    static func schemaShapes(_ frame: Data, profile: NativeClaudeProtocolProfile) -> [SchemaShape] {
        guard let top = try? NativeSubscriptionStrictJSON.objectFields(frame) else { return [] }
        func object(_ fields: [Data: Data], _ key: String) -> [Data: Data]? {
            guard let raw = fields[Data(key.utf8)] else { return nil }
            return try? NativeSubscriptionStrictJSON.objectFields(raw)
        }
        func string(_ fields: [Data: Data], _ key: String) -> String? {
            guard let raw = fields[Data(key.utf8)] else { return nil }
            return try? JSONDecoder().decode(String.self, from: raw)
        }
        if string(top, "type") == "system" {
            return systemSchemaShapes(top, profile: profile)
        }
        let messageKeys = ["id", "type", "role", "content", "model", "stop_reason", "stop_sequence", "usage"]
        let metadata = ["context_management", "container", "diagnostics", "stop_details"]
        if string(top, "type") == "assistant" {
            return assistantSchemaShapes(top, profile: profile)
        }
        guard string(top, "type") == "stream_event", let event = object(top, "event") else { return [] }
        if string(event, "type") == "message_start", let message = object(event, "message") {
            return [schemaShape(message, location: "message-start-message", profile: profile,
                                required: messageKeys, optional: metadata, metadata: metadata)]
        }
        if string(event, "type") == "message_delta" {
            var shapes = [schemaShape(event, location: "message-delta-event", profile: profile,
                                      required: ["type", "delta", "usage"], optional: ["context_management"],
                                      metadata: ["context_management"])]
            if let delta = object(event, "delta") {
                let deltaMetadata = ["container", "diagnostics", "stop_details"]
                shapes.append(schemaShape(delta, location: "message-delta-delta", profile: profile,
                                          required: ["stop_reason", "stop_sequence"], optional: deltaMetadata,
                                          metadata: deltaMetadata))
            }
            return shapes
        }
        return []
    }

    /// Mirror only the existing assistant parser's structural checks. These
    /// shapes explain a rejection; they never accept or retain vendor content.
    private static func assistantSchemaShapes(_ top: [Data: Data],
        profile: NativeClaudeProtocolProfile) -> [SchemaShape] {
        let message = top[Data("message".utf8)].flatMap { try? NativeSubscriptionStrictJSON.objectFields($0) }
        let (collection, content) = singletonShape(message?[Data("content".utf8)])
        let rawKind = content?[Data("type".utf8)].flatMap { try? JSONDecoder().decode(String.self, from: $0) }
        let kind = rawKind.flatMap { ["text", "thinking", "redacted_thinking", "tool_use"].contains($0) ? $0 : nil } ?? "other"
        var envelope = ["type", "session_id", "parent_tool_use_id", "uuid", "message"]
        if profile.isCandidate {
            envelope += ["timestamp"] + (kind == "tool_use" ? ["tool_use_meta"] : [])
                + (kind == "thinking" ? ["thinking_duration_ms", "thinking_display"] : [])
        }
        var shapes = [schemaShape(top, location: "assistant-envelope", profile: profile,
            required: envelope, optional: profile.isCandidate ? ["request_id"] : [],
            metadata: [], includeKnownKinds: true)]
        if let message {
            shapes.append(schemaShape(message, location: "assistant-message", profile: profile,
                required: ["id", "type", "role", "content", "model", "stop_reason", "stop_sequence", "usage", "context_management"],
                optional: ["container", "diagnostics", "stop_details"],
                metadata: ["context_management", "container", "diagnostics", "stop_details"],
                includeKnownKinds: true, collectionShape: collection))
        }
        guard let content else { return shapes }
        let required: [String]
        switch kind {
        case "text": required = ["type", "text"]
        case "thinking": required = ["type", "thinking", "signature"]
        case "redacted_thinking": required = ["type", "data"]
        case "tool_use": required = ["type", "id", "name", "input"]
        default: required = ["type"]
        }
        shapes.append(schemaShape(content, location: "assistant-content-\(kind)", profile: profile,
            required: required, optional: kind == "tool_use" ? ["caller"] : [], metadata: [], includeKnownKinds: true))
        if kind == "tool_use" {
            if let raw = content[Data("caller".utf8)], let caller = try? NativeSubscriptionStrictJSON.objectFields(raw) {
                shapes.append(schemaShape(caller, location: "assistant-tool-caller", profile: profile,
                    required: ["type"], optional: [], metadata: [], includeKnownKinds: true))
            }
            if profile.isCandidate {
                let (metaCollection, toolMeta) = singletonShape(top[Data("tool_use_meta".utf8)])
                shapes.append(schemaShape(toolMeta ?? [:], location: "assistant-tool-metadata", profile: profile,
                    required: ["display_name", "id", "server_display_name", "tool_name"], optional: [],
                    metadata: [], includeKnownKinds: true, collectionShape: metaCollection))
            }
        }
        return shapes
    }

    /// The whole frame has already passed strict duplicate/depth/size checks.
    /// Match the parser's singleton extraction without rendering any values.
    private static func singletonShape(_ raw: Data?) -> (String, [Data: Data]?) {
        guard let raw, raw.first == 91 else { return (jsonKind(raw), nil) }
        guard let array = (try? JSONSerialization.jsonObject(with: raw)) as? [Any] else { return ("array", nil) }
        if array.isEmpty { return ("empty-array", nil) }
        guard array.count == 1 else { return ("multiple-elements", nil) }
        let fields = try? NativeSubscriptionStrictJSON.objectFields(Data(raw.dropFirst().dropLast()))
        return (fields == nil ? "single-non-object" : "single-object", fields)
    }

    /// Only parser-known names are rendered. Unknown names remain hashed, and
    /// subtype values outside this closed vocabulary never leave the frame.
    private static func systemSchemaShapes(_ top: [Data: Data],
        profile: NativeClaudeProtocolProfile) -> [SchemaShape] {
        let subtypeRaw = top[Data("subtype".utf8)]
        let subtypeValue = subtypeRaw.flatMap { try? JSONDecoder().decode(String.self, from: $0) }
        let subtype: String
        if let subtypeValue {
            subtype = ["init", "status", "thinking_tokens"].contains(subtypeValue) ? subtypeValue : "other"
        } else { subtype = subtypeRaw == nil ? "missing" : "non-string" }

        let required: [String]
        var optional: [String] = []
        if subtype == "init" {
            required = profile.systemInitKeys
            if profile.isCandidate { optional = NativeClaudeProtocolProfile.systemInitDisplayKeys }
        } else if profile.isCandidate {
            required = ["type", "subtype", "uuid", "session_id"]
            optional = ["status", "estimated_tokens", "estimated_tokens_delta", "user_message_uuid"]
        } else {
            required = ["type", "subtype", "status", "uuid", "session_id"]
        }

        var collection: String?
        var serverFields: [Data: Data]?
        if subtype == "init" {
            let raw = top[Data("mcp_servers".utf8)]
            collection = jsonKind(raw)
            if let raw, let array = (try? JSONSerialization.jsonObject(with: raw)) as? [Any] {
                if array.isEmpty { collection = "empty-array" }
                else if array.count != 1 { collection = "multiple-elements" }
                else {
                    // Strict top-level slices exclude outer whitespace. Remove
                    // only the array brackets, preserving original key bytes.
                    serverFields = try? NativeSubscriptionStrictJSON.objectFields(Data(raw.dropFirst().dropLast()))
                    collection = serverFields == nil ? "single-non-object" : "single-object"
                }
            }
        }
        var shapes = [schemaShape(top, location: "system-envelope", profile: profile,
            required: required, optional: optional, metadata: [], systemSubtype: subtype,
            includeKnownKinds: true, collectionShape: collection)]
        // The candidate parser requires this exact nested schema. The legacy
        // parser checks values but does not impose an exact nested key set.
        if profile.isCandidate, let serverFields {
            shapes.append(schemaShape(serverFields, location: "system-init-mcp-server", profile: profile,
                required: ["name", "status", "source"], optional: [], metadata: [],
                systemSubtype: subtype, includeKnownKinds: true))
        }
        return shapes
    }

    private static func schemaShape(_ fields: [Data: Data], location: String,
        profile: NativeClaudeProtocolProfile, required: [String], optional: [String], metadata: [String],
        systemSubtype: String? = nil, includeKnownKinds: Bool = false,
        collectionShape: String? = nil) -> SchemaShape {
        let requiredKeys = Set(required.map { Data($0.utf8) })
        let allowedKeys = requiredKeys.union(optional.map { Data($0.utf8) })
        let keys = Set(fields.keys)
        let extras = keys.subtracting(allowedKeys)
        let recognized = Data("input_transformations".utf8)
        let unknown = extras.subtracting([recognized])
        let domain = Data("fusion.claude-workspace.schema-key.v1\u{0}".utf8)
        var summaries: [UnknownKey] = []
        for key in unknown {
            let digest = SHA256.hash(data: domain + key).map { String(format: "%02x", $0) }.joined()
            summaries.append(.init(keySHA256: digest, kind: jsonKind(fields[key])))
            summaries.sort { $0.keySHA256 < $1.keySHA256 }
            if summaries.count > 4 { summaries.removeLast() }
        }
        let invalid = metadata.reduce(0) { count, name in
            let kind = jsonKind(fields[Data(name.utf8)])
            return count + (["missing", "null", "object"].contains(kind) ? 0 : 1)
        }
        return SchemaShape(location: location, profile: profile.rawValue,
            requiredPresent: requiredKeys.intersection(keys).count,
            requiredMissing: requiredKeys.subtracting(keys).count, extraCount: extras.count,
            inputTransformationsKind: jsonKind(fields[recognized]), recognizedMetadataInvalid: invalid,
            unknownKeys: summaries, overflowCount: max(0, unknown.count - summaries.count),
            systemSubtype: systemSubtype,
            knownFieldKinds: includeKnownKinds ? (required + optional).sorted().map {
                KnownFieldKind(name: $0, kind: jsonKind(fields[Data($0.utf8)]))
            } : [], collectionShape: collectionShape)
    }

    /// Values have already passed strict JSON validation; inspect their kind only.
    private static func jsonKind(_ raw: Data?) -> String {
        guard let first = raw?.first else { return "missing" }
        switch first {
        case 110: return "null"
        case 123: return "object"
        case 91: return "array"
        case 34: return "string"
        case 116, 102: return "boolean"
        default: return "number"
        }
    }

    static func recordSchemaShapes(_ frame: Data, profile: NativeClaudeProtocolProfile) {
        for shape in schemaShapes(frame, profile: profile) {
            let summary = schemaSummary(shape)
            Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "ClaudeWorkspace")
                .error("Claude rejected schema \(summary, privacy: .public)")
        }
    }

    /// The exact payload-free logger text is also available to non-leak tests.
    static func schemaSummary(_ shape: SchemaShape) -> String {
        let unknown = shape.unknownKeys.map { "\($0.keySHA256):\($0.kind)" }.joined(separator: ",")
        var summary = "location=\(shape.location) profile=\(shape.profile) required=\(shape.requiredPresent) missing=\(shape.requiredMissing) extra=\(shape.extraCount) input-transformations=\(shape.inputTransformationsKind) invalid-metadata=\(shape.recognizedMetadataInvalid) unknown=\(unknown) overflow=\(shape.overflowCount)"
        if let subtype = shape.systemSubtype {
            summary += " system-subtype=\(subtype)"
        }
        if !shape.knownFieldKinds.isEmpty || shape.collectionShape != nil {
            let kinds = shape.knownFieldKinds.map { "\($0.name):\($0.kind)" }.joined(separator: ",")
            summary += " known-kinds=\(kinds) collection=\(shape.collectionShape ?? "not-applicable")"
        }
        return summary
    }

    /// Inspect only known structural facts after a stream rejection. Unknown
    /// names and all values remain private, including future backend metadata.
    static func streamShape(_ frame: Data) -> StreamShape? {
        guard let top = (try? JSONSerialization.jsonObject(with: frame)) as? [String: Any],
              let event = top["event"] as? [String: Any] else { return nil }
        let knownKinds = ["message_start", "content_block_start", "content_block_delta", "content_block_stop", "message_delta", "message_stop"]
        let kind = (event["type"] as? String).flatMap { knownKinds.contains($0) ? $0 : nil } ?? "unknown"

        let eventSchema: (required: Set<String>, optional: Set<String>)
        switch kind {
        case "message_start": eventSchema = (["type", "message"], [])
        case "content_block_start": eventSchema = (["type", "index", "content_block"], [])
        case "content_block_delta": eventSchema = (["type", "index", "delta"], [])
        case "content_block_stop": eventSchema = (["type", "index"], [])
        case "message_delta": eventSchema = (["type", "delta", "usage"], ["context_management"])
        case "message_stop": eventSchema = (["type"], [])
        default: eventSchema = ([], [])
        }

        let message = event["message"] as? [String: Any] ?? [:]
        let requiredMessage: Set<String> = ["id", "type", "role", "content", "model", "stop_reason", "stop_sequence", "usage"]
        let optionalMessage: Set<String> = ["context_management", "container", "diagnostics", "stop_details"]
        let delta = event["delta"] as? [String: Any] ?? [:]
        let requiredDelta: Set<String> = kind == "message_delta" ? ["stop_reason", "stop_sequence"] : []
        let optionalDelta: Set<String> = kind == "message_delta" ? ["container", "diagnostics", "stop_details"] : []
        let expectedEnvelope: Set<String> = ["type", "event", "session_id", "parent_tool_use_id", "uuid", "ttft_ms"]
        let timing: String
        if top["ttft_ms"] == nil { timing = "missing" }
        else if let number = top["ttft_ms"] as? NSNumber {
            timing = CFGetTypeID(number) == CFBooleanGetTypeID() ? "boolean" :
                (number.doubleValue.rounded() == number.doubleValue ? "integral" : "fractional")
        } else { timing = "other" }

        let eventKeys = Set(event.keys)
        let messageKeys = Set(message.keys)
        let deltaKeys = Set(delta.keys)
        let reason = delta["stop_reason"] as? String
        return StreamShape(
            kind: kind,
            timing: timing,
            eventRequiredPresent: eventSchema.required.intersection(eventKeys).count,
            eventRequiredMissing: eventSchema.required.subtracting(eventKeys).count,
            eventOptionalPresent: eventSchema.optional.intersection(eventKeys).count,
            eventExtra: eventKeys.subtracting(eventSchema.required.union(eventSchema.optional)).count,
            envelopeExtra: Set(top.keys).subtracting(expectedEnvelope).count,
            messageRequiredPresent: requiredMessage.intersection(messageKeys).count,
            messageRequiredMissing: kind == "message_start" ? requiredMessage.subtracting(messageKeys).count : 0,
            messageOptionalPresent: optionalMessage.intersection(messageKeys).count,
            messageExtra: kind == "message_start" ? messageKeys.subtracting(requiredMessage.union(optionalMessage)).count : 0,
            deltaRequiredPresent: requiredDelta.intersection(deltaKeys).count,
            deltaRequiredMissing: requiredDelta.subtracting(deltaKeys).count,
            deltaOptionalPresent: optionalDelta.intersection(deltaKeys).count,
            deltaExtra: deltaKeys.subtracting(requiredDelta.union(optionalDelta)).count,
            stopReason: ["end_turn", "tool_use", "max_tokens", "refusal", "stop_sequence"].contains(reason ?? "") ? reason! : "other",
            stopReasonType: valueType(delta["stop_reason"]),
            stopSequenceType: valueType(delta["stop_sequence"]),
            containerType: valueType(delta["container"]),
            usageType: valueType(event["usage"]),
            contextType: valueType(event["context_management"])
        )
    }

    enum ActiveBlockKind: String {
        case none, tool, text, thinking, redactedThinking
    }

    static func rejectedContentDeltaSummary(_ frame: Data, activeBlock: ActiveBlockKind) -> String? {
        guard let top = (try? JSONSerialization.jsonObject(with: frame)) as? [String: Any],
              let event = top["event"] as? [String: Any],
              event["type"] as? String == "content_block_delta" else { return nil }
        let delta = event["delta"] as? [String: Any] ?? [:]
        let knownTypes = ["input_json_delta", "text_delta", "thinking_delta", "signature_delta"]
        let type = (delta["type"] as? String).flatMap { knownTypes.contains($0) ? $0 : nil } ?? "other"
        let keys = delta.keys.sorted().map { key in
            let bytes = key.utf8
            let safe = (1...40).contains(bytes.count)
                && bytes.first.map { (97...122).contains($0) } == true
                && bytes.dropFirst().allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }
            return "\(safe ? key : "unsafe-name"):\(valueType(delta[key]))"
        }
        return "deltaType=\(type) activeBlock=\(activeBlock.rawValue) keys=\(keys.joined(separator: ","))"
    }

    enum TransferGuard: String {
        case outboundFrameLength, outboundFrameFraming, stdinByteLimit, controlFrameLimit
        case controlByteLimit, nonToolInputByteLimit, duplicateInput, unterminatedStdoutFrame
        case stdoutByteLimit, inboundFrameByteLimit, emptyStdoutFrame, mailboxFrameLimit, mailboxByteLimit
    }

    static func transferFailure(_ guardName: TransferGuard) -> NativeSubscriptionToolError {
        Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "ClaudeWorkspace")
            .error("Claude workspace tool-transfer guard=\(guardName.rawValue, privacy: .public)")
        return .transfer
    }

    static func recordStreamShape(_ frame: Data, activeBlock: ActiveBlockKind) {
        if let summary = rejectedContentDeltaSummary(frame, activeBlock: activeBlock) {
            Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "ClaudeWorkspace")
                .error("Claude rejected content block delta \(summary, privacy: .public)")
        }
        guard let shape = streamShape(frame) else { return }
        Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "ClaudeWorkspace")
            .error("Claude rejected stream kind=\(shape.kind, privacy: .public) timing=\(shape.timing, privacy: .public) eventRequired=\(shape.eventRequiredPresent) eventMissing=\(shape.eventRequiredMissing) eventOptional=\(shape.eventOptionalPresent) eventExtra=\(shape.eventExtra) envelopeExtra=\(shape.envelopeExtra) messageRequired=\(shape.messageRequiredPresent) messageMissing=\(shape.messageRequiredMissing) messageOptional=\(shape.messageOptionalPresent) messageExtra=\(shape.messageExtra) deltaRequired=\(shape.deltaRequiredPresent) deltaMissing=\(shape.deltaRequiredMissing) deltaOptional=\(shape.deltaOptionalPresent) deltaExtra=\(shape.deltaExtra) stopReason=\(shape.stopReason, privacy: .public) stopReasonType=\(shape.stopReasonType, privacy: .public) stopSequenceType=\(shape.stopSequenceType, privacy: .public) containerType=\(shape.containerType, privacy: .public) usageType=\(shape.usageType, privacy: .public) contextType=\(shape.contextType, privacy: .public)")
    }

    private static func valueType(_ value: Any?) -> String {
        guard let value else { return "missing" }
        if value is NSNull { return "null" }
        if value is String { return "string" }
        if let number = value as? NSNumber {
            return CFGetTypeID(number) == CFBooleanGetTypeID() ? "boolean" : "number"
        }
        if value is [String: Any] { return "object" }
        if value is [Any] { return "array" }
        return "other"
    }
}

struct NativeClaudeWorkspacePluginUnsupported: Error {}
