import Foundation

/// Copyable parser evidence. Field names and locations come from fixed schemas.
/// Only short ASCII values from fixed protocol label slots may be copied;
/// arbitrary keys, text, paths, identifiers and raw frames are dropped.
enum NativeClaudeWorkspaceRejectionDiagnostic {
    enum Check: String, Sendable {
        case unspecified
        case streamEnvelope = "stream-envelope"
        case streamInput = "stream-input"
        case streamMessage = "stream-message"
        case streamEventID = "stream-event-id"
        case streamActiveBlock = "stream-active-block"
        case streamPayload = "stream-payload"
        case streamBudget = "stream-budget"
    }

    struct FieldSet: Equatable, Sendable {
        let location: String
        let knownKeys: [String]
        let unknownCount: Int
        let typeLabel: String?
        let subtypeLabel: String?
    }

    struct Record: Equatable, Sendable {
        let sequence: Int
        let rawByteLength: Int
        let parse: String
        let reason: String
        let stage: String
        let check: String
        let type: String
        let subtype: String
        let deltaIndex: Int?
        let activeBlock: String
        let deltaType: String
        let thinkingDisplay: String
        let fields: [FieldSet]
        let contentBlockTypes: [String]

        var copyText: String {
            var lines = ["Claude workspace rejected frame #\(sequence)",
                         "bytes=\(rawByteLength) parse=\(parse) reason=\(reason) stage=\(stage) check=\(check) type=\(type) subtype=\(subtype)",
                         "index=\(deltaIndex.map { String($0) } ?? "unavailable") active-block=\(activeBlock) delta-type=\(deltaType) thinking-display=\(thinkingDisplay)"]
            for field in fields {
                var line = "\(field.location) keys=\(field.knownKeys.joined(separator: ",")) unknown=\(field.unknownCount)"
                if let type = field.typeLabel { line += " type=\(type)" }
                if let subtype = field.subtypeLabel { line += " subtype=\(subtype)" }
                lines.append(line)
            }
            lines.append("content-block-types=\(contentBlockTypes.joined(separator: ","))")
            return lines.joined(separator: "\n")
        }
    }

    private static let topKeys: Set<String> = [
        "type", "subtype", "event", "message", "session_id", "parent_tool_use_id", "uuid", "ttft_ms",
        "request_id", "response", "result", "error", "is_error", "duration_ms", "duration_api_ms",
        "total_cost_usd", "usage", "model", "content", "stop_reason", "stop_sequence", "isSynthetic",
        "tool_use_id", "tool_use_result", "permission_denials", "structured_output", "num_turns", "timestamp",
        "tool_use_meta", "thinking_duration_ms", "thinking_display", "input_transformations", "api_message_id",
        "request", "cwd", "tools", "mcp_servers", "permissionMode", "slash_commands", "apiKeySource",
        "claude_code_version", "output_style", "agents", "skills", "plugins", "analytics_disabled",
        "fast_mode_state", "status", "estimated_tokens", "estimated_tokens_delta",
        "original_cwd", "additional_directories", "capabilities", "per_turn_effort_active",
        "product_feedback_disabled", "view_mode", "fast_mode_disabled_reason", "ultrathink_available",
        "ultrathink_typed_raises", "user_message_uuids", "rate_limit_info", "api_error_status",
        "tool_name", "elapsed_time_seconds", "heartbeat", "modelUsage", "terminal_reason",
        "tool_result_meta", "api_error_origin", "is_api_error_message", "subagent_stats", "safety_stops",
        "queued_turn_count", "result_index", "first_content_frame_ms", "time_to_request_ms",
        "ttft_stream_ms"
    ]
    private static let eventKeys: Set<String> = [
        "type", "index", "message", "content_block", "delta", "usage", "context_management"
    ]
    private static let messageKeys: Set<String> = [
        "id", "type", "role", "content", "model", "stop_reason", "stop_sequence", "usage",
        "context_management", "container", "diagnostics", "stop_details", "input_transformations"
    ]
    private static let blockKeys: Set<String> = [
        "type", "text", "thinking", "signature", "data", "id", "name", "input", "caller", "tool_use_meta"
    ]
    private static let deltaKeys: Set<String> = [
        "type", "text", "thinking", "signature", "partial_json", "stop_reason", "stop_sequence",
        "container", "diagnostics", "stop_details", "estimated_tokens"
    ]
    private static let responseKeys: Set<String> = ["subtype", "request_id", "response", "error"]
    private static let requestKeys: Set<String> = ["subtype", "server_name", "message"]
    private static let requestMessageKeys: Set<String> = ["jsonrpc", "method", "params", "id"]
    private static let requestParameterKeys: Set<String> = ["protocolVersion", "capabilities", "clientInfo", "name", "arguments", "_meta"]
    private static let mcpServerKeys: Set<String> = ["name", "status", "source"]
    private static let maximumFields = 8
    private static let maximumContentBlocks = 8
    private static let maximumCount = 256

    static func capture(frame: Data, sequence: Int) -> Record {
        capture(frame: frame, sequence: sequence, error: nil, stage: .unknown,
                activeBlock: .none, activeBlockIndex: nil, check: .unspecified)
    }

    static func capture(frame: Data, sequence: Int, error: Error?,
                        stage: NativeClaudeWorkspaceDiagnostic.Stage,
                        activeBlock: NativeClaudeWorkspaceDiagnostic.ActiveBlockKind,
                        activeBlockIndex: Int?, check: Check = .unspecified) -> Record {
        let bytes = frame.count
        let number = min(max(1, sequence), Int.max)
        let reason = error.map(NativeClaudeWorkspaceDiagnostic.code(for:)) ?? "unavailable"
        guard let rawTop = try? NativeSubscriptionStrictJSON.objectFields(frame),
              let top = (try? JSONSerialization.jsonObject(with: frame)) as? [String: Any] else {
            return Record(sequence: number, rawByteLength: bytes, parse: "invalid-json", reason: reason,
                          stage: stage.rawValue, check: check.rawValue, type: "unknown", subtype: "unknown",
                          deltaIndex: nil, activeBlock: "none", deltaType: "unavailable",
                          thinkingDisplay: "unavailable", fields: [], contentBlockTypes: [])
        }

        // Values are copied only from the fixed structural protocol slots used
        // below. Short ASCII alone is never authority to traverse a child value.
        func label(_ value: Any?) -> String {
            guard let value else { return "unavailable" }
            guard let value = value as? String else { return "redacted" }
            let bytes = Array(value.utf8)
            guard (1...24).contains(bytes.count), bytes.allSatisfy({ (97...122).contains($0) || $0 == 95 }) else {
                return "redacted"
            }
            return value
        }
        var fields: [FieldSet] = []
        func add(_ object: [String: Any]?, at location: String, allowed: Set<String>) {
            guard let object, fields.count < maximumFields else { return }
            let names = Set(object.keys)
            fields.append(FieldSet(location: location, knownKeys: names.intersection(allowed).sorted(),
                                   unknownCount: min(maximumCount, names.subtracting(allowed).count),
                                   typeLabel: allowed.contains("type") ? label(object["type"]) : nil,
                                   subtypeLabel: allowed.contains("subtype") ? label(object["subtype"]) : nil))
        }
        var blockTypes: [String] = []
        func addBlock(_ object: [String: Any]?, at location: String) {
            guard let object else { return }
            add(object, at: location, allowed: blockKeys)
            if blockTypes.count < maximumContentBlocks {
                blockTypes.append(label(object["type"]))
            }
        }
        add(top, at: "top", allowed: topKeys)
        if let response = top["response"] as? [String: Any] {
            add(response, at: "response", allowed: responseKeys)
        }
        if let request = top["request"] as? [String: Any] {
            add(request, at: "request", allowed: requestKeys)
            if let message = request["message"] as? [String: Any] {
                add(message, at: "request.message", allowed: requestMessageKeys)
                add(message["params"] as? [String: Any], at: "request.message.params",
                    allowed: requestParameterKeys)
            }
        }
        if let servers = top["mcp_servers"] as? [[String: Any]], let first = servers.first {
            add(first, at: "mcp-servers[0]", allowed: mcpServerKeys)
        }
        if let message = top["message"] as? [String: Any] {
            add(message, at: "message", allowed: messageKeys)
            if let content = message["content"] as? [[String: Any]] {
                for (index, block) in content.prefix(maximumContentBlocks).enumerated() {
                    addBlock(block, at: "message.content[\(index)]")
                }
            }
        }
        if let event = top["event"] as? [String: Any] {
            add(event, at: "event", allowed: eventKeys)
            if let message = event["message"] as? [String: Any] {
                add(message, at: "event.message", allowed: messageKeys)
                if let content = message["content"] as? [[String: Any]] {
                    for (index, block) in content.prefix(maximumContentBlocks).enumerated() {
                        addBlock(block, at: "event.message.content[\(index)]")
                    }
                }
            }
            addBlock(event["content_block"] as? [String: Any], at: "event.content-block")
            add(event["delta"] as? [String: Any], at: "event.delta", allowed: deltaKeys)
        }
        let event = top["event"] as? [String: Any]
        let rawEvent = rawTop[Data("event".utf8)].flatMap { try? NativeSubscriptionStrictJSON.objectFields($0) }
        let index: Int? = rawEvent?[Data("index".utf8)].flatMap { raw in
            guard let text = String(data: raw, encoding: .utf8), let value = Int(text),
                  (0...1024).contains(value), Data(String(value).utf8) == raw else { return nil }
            return value
        }
        let blockEvent = ["content_block_delta", "content_block_stop"].contains(event?["type"] as? String ?? "")
        let matchingBlock = blockEvent && index != nil && index == activeBlockIndex ? activeBlock.rawValue : "none"
        return Record(sequence: number, rawByteLength: bytes, parse: "valid-json",
                      reason: reason, stage: stage.rawValue, check: check.rawValue,
                      type: label(top["type"]),
                      subtype: label(top["subtype"]
                                     ?? (top["response"] as? [String: Any])?["subtype"]
                                     ?? (top["request"] as? [String: Any])?["subtype"]
                                     ?? event?["type"]),
                      deltaIndex: index, activeBlock: matchingBlock,
                      deltaType: label((event?["delta"] as? [String: Any])?["type"]),
                      thinkingDisplay: label(top["thinking_display"]),
                      fields: fields, contentBlockTypes: blockTypes)
    }
}

/// Process-local bounded snapshot. The parser writes synchronously; Settings
/// receives only a notification that a safe snapshot is ready to read.
final class NativeClaudeWorkspaceRejectionStore: @unchecked Sendable {
    static let shared = NativeClaudeWorkspaceRejectionStore()
    static let didChange = Notification.Name("NativeClaudeWorkspaceRejectionStore.didChange")
    private let lock = NSLock()
    private var storage: [NativeClaudeWorkspaceRejectionDiagnostic.Record] = []

    var records: [NativeClaudeWorkspaceRejectionDiagnostic.Record] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }

    var copyText: String { records.map(\.copyText).joined(separator: "\n\n") }

    func append(_ record: NativeClaudeWorkspaceRejectionDiagnostic.Record) {
        lock.lock()
        storage.append(record)
        if storage.count > 8 { storage.removeFirst(storage.count - 8) }
        lock.unlock()
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }
}
