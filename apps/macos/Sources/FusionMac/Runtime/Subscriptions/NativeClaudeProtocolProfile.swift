import Foundation

/// Selected by the executable owner after signature and version verification, never by vendor output.
/// The legacy profile remains available for explicit compatibility fixtures.
enum NativeClaudeProtocolProfile: RawRepresentable, Equatable, Sendable, CaseIterable {
    case pinned2_1_133
    case current(String)

    // Fixture spellings use the same family parser as the verified launcher.
    static let candidate2_1_301 = Self.current("2.1.301")
    static let candidate2_1_318 = Self.current("2.1.318")
    static let allCases: [Self] = [.pinned2_1_133, .candidate2_1_301, .candidate2_1_318]
    var rawValue: String {
        switch self {
        case .pinned2_1_133: "2.1.133"
        case .current(let version): version
        }
    }
    init?(rawValue: String) {
        switch rawValue {
        case "2.1.133": self = .pinned2_1_133
        default:
            guard let profile = try? Self.verified(version: rawValue) else { return nil }
            self = profile
        }
    }
    static func verified(version: String) throws -> Self {
        guard let parts = NativeVendorPrograms.versionParts(version),
              let minimum = NativeVendorPrograms.versionParts(NativeVendorCompatibility.claude.minimum),
              !parts.lexicographicallyPrecedes(minimum) else {
            throw NativeClaudeAccountError.unsupportedVersion
        }
        return .current(version)
    }

    /// The stream-json parser for all verified versions above the minimum.
    var isCandidate: Bool { self != .pinned2_1_133 }
    var admitsAdditiveMetadata: Bool { isCandidate }
    var isAtLeast318: Bool {
        return switch self {
        case .current(let version):
            NativeVendorPrograms.versionParts(version).map { !$0.lexicographicallyPrecedes([2, 1, 318]) } ?? false
        default: false
        }
    }
    var supportsSideChat: Bool { isAtLeast318 }
    var allowsRunUIInvalidation: Bool { isCandidate }

    var systemInitKeys: [String] {
        ["type", "subtype", "cwd", "session_id", "tools", "mcp_servers", "model", "permissionMode",
         "slash_commands", "claude_code_version", "agents", "skills", "plugins", "uuid", "fast_mode_state"] +
            (isCandidate ? Self.candidateSystemMetadataKeys : ["apiKeySource", "output_style", "analytics_disabled"])
    }
    static let systemInitDisplayKeys = ["apiKeySource", "output_style", "analytics_disabled",
        "per_turn_effort_active", "product_feedback_disabled", "view_mode", "fast_mode_disabled_reason"]
    static let candidateSystemMetadataKeys = ["additional_directories", "original_cwd", "capabilities"]
    static let candidateResultMetadataKeys = ["subagent_stats", "safety_stops", "queued_turn_count", "result_index"]
    static let candidateCapabilities = ["interrupt_receipt_v1", "interrupt_cancel_queued_v1", "interrupt_send_now_v1",
        "msg_lifecycle_v1", "request_marker_lists_v1", "sdk_mcp_tools_list_changed", "sdk_mcp_manifests",
        "mcp_read_resource_v1", "mcp_tool_ui_meta_v1", "ui_surface_v1", "mcp_call_result_not_for_model_v1"]

    var initializeResponseKeys: [String] {
        ["subtype", "request_id", "response"] +
            (isCandidate ? ["pending_permission_requests", "pending_user_dialog_requests"] : [])
    }

    /// The observed candidate acknowledgement has no pending interaction. Never
    /// silently discard permission, dialog or elicitation requests, or infer authority from them.
    func acceptsInitializeResponseShape(_ response: [String: Any]) -> Bool {
        guard isCandidate else { return true }
        guard Set(["subtype", "request_id", "response"]).isSubset(of: Set(response.keys)) else { return false }
        let known = ["pending_permission_requests", "pending_user_dialog_requests", "pending_elicitation_requests"]
        return known.allSatisfy { name in
            response[name] == nil || (response[name] as? [Any])?.isEmpty == true
        }
    }

    /// Only explicit presentation namespaces may carry future event kinds.
    /// The enclosing channel never interprets these as streamed blocks or callbacks.
    static func isDisplayEvent(_ name: String) -> Bool {
        (1...48).contains(name.utf8.count) &&
            name.utf8.allSatisfy { (97...122).contains($0) || $0 == 95 } &&
            (name.hasPrefix("display_") || name.hasPrefix("telemetry_"))
    }

    func acceptsReportedVersion(_ value: Any?, required: Bool = false) -> Bool {
        guard let value else { return !required && self == .pinned2_1_133 }
        return (value as? String)?.utf8.elementsEqual(rawValue.utf8) == true
    }
}
