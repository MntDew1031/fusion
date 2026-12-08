import CoreFoundation
import Foundation

/// Choices reported by the current vendor session, not proof of account entitlement.
struct NativeClaudeModel: Equatable, Identifiable, Sendable {
    let id: String
    let displayName: String
    let resolvedModel: String?
    let reasoningEfforts: [NativeModelReasoningEffort]?
    // The pinned initialize schema does not report a model default.
    var defaultReasoningEffort: String? { nil }
    init(id: String, displayName: String, resolvedModel: String? = nil, reasoningEfforts: [NativeModelReasoningEffort]? = nil) {
        self.id = id; self.displayName = displayName; self.resolvedModel = resolvedModel; self.reasoningEfforts = reasoningEfforts
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id.utf8.elementsEqual(rhs.id.utf8) && lhs.displayName == rhs.displayName &&
            lhs.resolvedModel.map { Data($0.utf8) } == rhs.resolvedModel.map { Data($0.utf8) } &&
            lhs.reasoningEfforts == rhs.reasoningEfforts
    }
    /// These are the pinned CLI's wire tokens, not every model's capabilities.
    static func isValidReasoningEffort(_ value: String) -> Bool {
        ["low", "medium", "high", "xhigh", "max"].contains { $0.utf8.elementsEqual(value.utf8) }
    }
    func supports(reasoningEffort: String) -> Bool {
        Self.isValidReasoningEffort(reasoningEffort) &&
            reasoningEfforts?.contains { $0.effort.utf8.elementsEqual(reasoningEffort.utf8) } == true
    }
    func validate(reasoningEffort: String?) throws {
        guard let reasoningEffort else { return }
        guard supports(reasoningEffort: reasoningEffort) else {
            throw NativeRuntimeError.invalidRequest("Claude no longer reports the selected reasoning level for this model. Choose Model default or a currently reported level and send again.")
        }
    }
    var isSupported: Bool { Self.supports(id) && !(resolvedModel.map(Self.isFableFamily) ?? false) }

    var supportsImageInput: Bool {
        guard isSupported else { return false }
        let selected = resolvedModel ?? id
        let concrete = selected.hasSuffix("[1m]") ? String(selected.dropLast(4)) : selected
        let families = ["haiku", "sonnet", "opus"]
        if concrete == "default" || families.contains(concrete) { return true }
        let parts = concrete.split(separator: "-")
        guard parts.count >= 3, parts[0] == "claude" else { return false }
        if families.contains(String(parts[1])), let major = Int(parts[2]) { return major >= 3 }
        return parts[1] == "3" && parts.dropFirst(2).contains { families.contains(String($0)) }
    }

    static func supports(_ id: String) -> Bool {
        guard !isFableFamily(id) else { return false }
        if ["default", "sonnet", "sonnet[1m]", "opus", "opus[1m]", "haiku"].contains(id) { return true }
        let concrete = id.hasSuffix("[1m]") ? String(id.dropLast(4)) : id
        return id.utf8.count <= 128 && concrete.hasPrefix("claude-") && concrete.utf8.count > 7 &&
            concrete.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }
    }

    private static func isFableFamily(_ value: String) -> Bool {
        // shortcut: block documented Fable credit risk until account-scoped billing metadata can authorize it.
        let model = value.hasSuffix("[1m]") ? String(value.dropLast(4)) : value
        return model == "fable" || model.hasPrefix("claude-fable-")
    }

    static func sessionModel(_ actual: String, matchesSelection selected: String) -> Bool {
        guard !actual.isEmpty, actual.utf8.count <= 256,
              actual == actual.trimmingCharacters(in: .whitespacesAndNewlines),
              !actual.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
              }) else { return false }
        switch selected {
        case "default": return true
        case "sonnet", "sonnet[1m]": return actual.hasPrefix("claude-sonnet-")
        case "opus", "opus[1m]": return actual.hasPrefix("claude-opus-")
        case "haiku": return actual.hasPrefix("claude-haiku-")
        default: return actual.utf8.elementsEqual(selected.utf8)
        }
    }

    static func responseModel(_ actual: String, matchesSelection selected: String) -> Bool {
        guard actual.utf8.count <= 256 else { return false }
        // Pinned 2.1.133 strips the supported context modifier from API model IDs.
        let actual = actual.hasSuffix("[1m]") ? String(actual.dropLast(4)) : actual
        let selected = selected.hasSuffix("[1m]") ? String(selected.dropLast(4)) : selected
        return sessionModel(actual, matchesSelection: selected)
    }

    static func parse(_ raw: Any?) throws -> [Self] {
        guard let entries = raw as? [[String: Any]], entries.count <= 100 else {
            throw NativeClaudeAccountError.malformedFrame
        }
        var seen = Set<Data>()
        return try entries.map { entry in
            guard let id = entry["value"] as? String,
                  entry["displayName"] == nil || entry["displayName"] is String,
                  entry["resolvedModel"] == nil || entry["resolvedModel"] is String else {
                throw NativeClaudeAccountError.malformedFrame
            }
            let label = entry["displayName"] as? String ?? id
            let resolvedModel = entry["resolvedModel"] as? String
            guard ([id, label] + (resolvedModel.map { [$0] } ?? [])).allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 &&
                $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) &&
                !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format })
            }), seen.insert(Data(id.utf8)).inserted else { throw NativeClaudeAccountError.malformedFrame }
            return Self(id: id, displayName: versionedLabel(label, model: resolvedModel ?? id),
                        resolvedModel: resolvedModel, reasoningEfforts: try parseReasoningEfforts(entry))
        }
    }

    private static func versionedLabel(_ label: String, model: String) -> String {
        let concrete = model.hasSuffix("[1m]") ? String(model.dropLast(4)) : model
        let parts = concrete.split(separator: "-")
        guard parts.count >= 4, parts[0] == "claude",
              ["opus", "sonnet", "haiku"].contains(parts[1]),
              let major = Int(parts[2]), let minor = Int(parts[3]),
              (1...99).contains(major), (0...99).contains(minor) else { return label }
        let family = parts[1].capitalized, version = "\(major).\(minor)"
        guard !label.contains(version), let range = label.range(of: family) else { return label }
        var display = label
        display.replaceSubrange(range, with: family + " " + version)
        return display
    }

    private static func parseReasoningEfforts(_ entry: [String: Any]) throws -> [NativeModelReasoningEffort]? {
        var supported: Bool?
        if let raw = entry["supportsEffort"] {
            guard let value = raw as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else {
                throw NativeClaudeAccountError.malformedFrame
            }
            supported = value.boolValue
        }
        var levels: [String]?
        if let raw = entry["supportedEffortLevels"] {
            guard let values = raw as? [String], values.count <= 5,
                  values.allSatisfy(Self.isValidReasoningEffort), Set(values).count == values.count else {
                throw NativeClaudeAccountError.malformedFrame
            }
            levels = values
        }
        if supported == false {
            guard levels?.isEmpty != false else { throw NativeClaudeAccountError.malformedFrame }
            return []
        }
        // A list without the affirmative support flag is still unknown.
        guard supported == true, let levels else { return nil }
        return levels.map { .init(effort: $0, description: "") }
    }

}

extension NativeClaudeAccountClient {
    func models() async throws -> [NativeClaudeModel] {
        let id = UUID().uuidString
        let result = try await runAccountOperation(role: .control, requestID: id) { operation in
            try self.checkAccountOperation(operation)
            let settings = self.launch.directory.appendingPathComponent("fusion-text-" + UUID().uuidString + ".json")
            let owner = NativeClaudeWorkspaceSettingsOwner(url: settings, lifetime: self.launch.lease,
                                                           protocolProfile: self.launch.protocolProfile)
            operation.settings = owner
            try owner.createAndWrite()
            var environment = self.launch.environment
            environment["CLAUDE_CODE_TMPDIR"] = self.launch.environment["TMPDIR"]
            environment["CLAUDE_CODE_ENTRYPOINT"] = "sdk-ts"
            environment["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
            let child = try self.makeAccountProcess(Self.textArguments(settings: settings, model: "default"), environment)
            operation.process = child; operation.cancellation.install(child)
            try child.write(NativeClaudeTextProtocol.frame(["type": "control_request", "request_id": id,
                "request": ["subtype": "initialize", "hooks": [:], "sdkMcpServers": [], "agents": [:]]]))
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            var pending = Data()
            var received = 0
            var sawUIInvalidation = false
            while true {
                try self.checkAccountOperation(operation)
                guard !child.isStopping else { throw NativeClaudeAccountError.cancelled }
                guard ContinuousClock.now < deadline else { throw NativeClaudeAccountError.timedOut }
                _ = child.exitCode
                if let bytes = try child.readAvailable() {
                    guard bytes.count <= 256 * 1024 - received else { throw NativeClaudeAccountError.outputLimit }
                    received += bytes.count
                    pending.append(bytes)
                    while let newline = pending.firstIndex(of: 10) {
                        let frame = try NativeClaudeTextProtocol.object(Data(pending.prefix(upTo: newline)))
                        pending.removeSubrange(...newline)
                        if !sawUIInvalidation, NativeClaudeTextProtocol.isUIInvalidation(frame) {
                            sawUIInvalidation = true
                            continue
                        }
                        guard pending.allSatisfy({ [9, 10, 13, 32].contains($0) }),
                              frame["type"] as? String == "control_response",
                              let response = frame["response"] as? [String: Any],
                              self.launch.protocolProfile.acceptsInitializeResponseShape(response),
                              response["request_id"] as? String == id, response["subtype"] as? String == "success",
                              let payload = response["response"] as? [String: Any],
                              let commands = payload["commands"] as? [Any], commands.isEmpty,
                              self.launch.protocolProfile.acceptsReportedVersion(payload["claude_code_version"]) else {
                            throw NativeClaudeAccountError.malformedFrame
                        }
                        let models = try NativeClaudeModel.parse(payload["models"])
                        // Discovery never sends user input; retain the exact child through its drain.
                        try child.closeInput()
                        child.stop()
                        operation.lower = (UUID(), Task { await child.drainState() })
                        return .models(models)
                    }
                } else if child.exitCode != nil { throw NativeClaudeAccountError.childExited }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        guard case .models(let models) = result else { throw NativeClaudeAccountError.invalidRequest }
        return models
    }
}
