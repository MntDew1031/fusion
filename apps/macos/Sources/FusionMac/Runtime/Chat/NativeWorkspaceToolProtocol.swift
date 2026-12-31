import Foundation

enum NativeWorkspaceToolLimits {
    static let approvalToolNames = ["createFile", "replaceFile", "editFile", "createDirectory", "movePath", "trashPath", "runCommand"]
    static let maximumTextBytes = 262_144
    static let maximumFragmentBytes = 16_384
    static let maximumResultBytes = 2_097_152
    static let maximumReadContextBytes = 1_048_576
    static let maximumResultBytesPerTurn = 8_388_608
    static let maximumFailureResultBytes = 4096
    // Must equal NATIVE_WORKSPACE_MAX_CALLS in
    // src/mastra/tools/native-workspace-tool-schema.ts: the capability
    // handshake compares the two for exact equality and refuses the runtime
    // if they disagree.
    static let maximumCalls = 96
    static let toolNames = ["listDirectory", "readFile", "readFileRange", "searchFiles", "createFile", "replaceFile", "editFile", "createDirectory", "movePath", "trashPath", "runCommand"]
    static func validID(_ value: String) -> Bool { UUID(uuidString: value)?.uuidString.lowercased() == value }
    static func validPath(_ value: String, allowRoot: Bool = false, allowAbsolute: Bool = false) -> Bool {
        if value == "." { return allowRoot }
        guard !value.isEmpty && value.utf8.count <= 1024 && !value.contains("\\") &&
              !value.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || $0.properties.generalCategory == .format }) else {
            return false
        }
        if value.hasPrefix("/") {
            guard allowAbsolute else { return false }
            if value == "/" { return allowRoot }
            return value.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
        }
        return value.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}

struct NativeWorkspaceConfiguration: Codable, Equatable, Sendable {
    let version: Int
    let grantId: String
    let tools: [String]
    let projectName: String?
    /// Present only for an isolated Local Worker task. These opaque IDs select
    /// immutable task declarations; they never disclose raw command text to a
    /// model or turn ordinary chat's reviewed `runCommand` into a broader grant.
    let declaredCommandIDs: [String]?
    let allowsOutsidePaths: Bool?
    /// A caller can propose an exact absolute edit for native authorization.
    let allowsOutsideEdits: Bool?
    let dockerApprovalMode: NativeAgentApprovalMode?

    init(grantID: String, tools: [String], projectName: String? = nil,
         declaredCommandIDs: [String]? = nil, allowsOutsidePaths: Bool? = nil,
         allowsOutsideEdits: Bool? = nil, dockerApprovalMode: NativeAgentApprovalMode? = nil) throws {
        guard NativeWorkspaceToolLimits.validID(grantID), !tools.isEmpty,
              Set(tools).count == tools.count, tools.allSatisfy(NativeWorkspaceToolLimits.toolNames.contains) else {
            throw NativeRuntimeError.invalidRequest("Agent access is unavailable.")
        }
        if allowsOutsideEdits == true {
            guard allowsOutsidePaths != true, declaredCommandIDs == nil,
                  NativeAgentMutationOperation.toolNames.contains(where: tools.contains) else {
                throw NativeRuntimeError.unsafeCapabilities
            }
        }
        if dockerApprovalMode != nil {
            guard declaredCommandIDs == nil, tools.contains("runCommand") else {
                throw NativeRuntimeError.unsafeCapabilities
            }
        }
        if let declaredCommandIDs {
            guard allowsOutsidePaths != true,
                  tools.contains("runCommand"), !declaredCommandIDs.isEmpty,
                  declaredCommandIDs.count <= 16, Set(declaredCommandIDs).count == declaredCommandIDs.count,
                  declaredCommandIDs.allSatisfy(NativeWorkspaceToolLimits.validID) else {
                throw NativeRuntimeError.invalidRequest("Local Worker command access is unavailable.")
            }
        }
        if let projectName {
            guard !projectName.isEmpty, projectName.utf8.count <= 256,
                  !projectName.unicodeScalars.contains(where: { $0.value < 32 || (127...159).contains($0.value) }) else {
                throw NativeRuntimeError.invalidRequest("The project label is invalid.")
            }
        }
        // Version 1 is the existing reviewed-chat wire contract. Version 2 is
        // deliberately a separate strict shape: old runtimes must reject a
        // Local Worker command grant rather than accepting a new field and
        // interpreting its command call as ordinary raw shell text.
        self.version = declaredCommandIDs == nil ? 1 : 2
        self.grantId = grantID; self.tools = tools
        self.projectName = projectName
        self.declaredCommandIDs = declaredCommandIDs
        self.allowsOutsidePaths = allowsOutsidePaths == true ? true : nil
        self.allowsOutsideEdits = allowsOutsideEdits == true ? true : nil
        self.dockerApprovalMode = dockerApprovalMode
    }

    private enum CodingKeys: String, CodingKey {
        case version, grantId, tools, projectName, allowsOutsidePaths, allowsOutsideEdits, dockerApprovalMode
        case declaredCommandIDs = "declaredCommandIds"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let version = try values.decode(Int.self, forKey: .version)
        let declaredCommandIDs = try values.decodeIfPresent([String].self, forKey: .declaredCommandIDs)
        let allowsOutsidePaths = values.contains(.allowsOutsidePaths)
            ? try values.decode(Bool.self, forKey: .allowsOutsidePaths)
            : nil
        let allowsOutsideEdits = values.contains(.allowsOutsideEdits)
            ? try values.decode(Bool.self, forKey: .allowsOutsideEdits)
            : nil
        let dockerApprovalMode = values.contains(.dockerApprovalMode)
            ? try values.decode(NativeAgentApprovalMode.self, forKey: .dockerApprovalMode)
            : nil
        var expected: Set<String>
        switch version {
        case 1:
            guard declaredCommandIDs == nil else { throw NativeRuntimeError.malformedResponse }
            expected = Self.projectNamePresent(values) ? ["version", "grantId", "tools", "projectName"] : ["version", "grantId", "tools"]
            if allowsOutsidePaths != nil {
                guard allowsOutsidePaths == true else { throw NativeRuntimeError.malformedResponse }
                expected.insert("allowsOutsidePaths")
            }
            if allowsOutsideEdits != nil {
                guard allowsOutsideEdits == true else { throw NativeRuntimeError.malformedResponse }
                expected.insert("allowsOutsideEdits")
            }
            if dockerApprovalMode != nil { expected.insert("dockerApprovalMode") }
        case 2:
            guard declaredCommandIDs != nil, allowsOutsidePaths == nil, allowsOutsideEdits == nil else { throw NativeRuntimeError.malformedResponse }
            expected = Self.projectNamePresent(values) ? ["version", "grantId", "tools", "projectName", "declaredCommandIds"] : ["version", "grantId", "tools", "declaredCommandIds"]
        default:
            throw NativeRuntimeError.malformedResponse
        }
        let raw = try decoder.container(keyedBy: NativeWorkspaceCodingKey.self)
        guard Set(raw.allKeys.map(\.stringValue)) == expected else {
            throw NativeRuntimeError.malformedResponse
        }
        let projectName = values.contains(.projectName)
            ? try values.decode(String.self, forKey: .projectName)
            : nil
        try self.init(
            grantID: values.decode(String.self, forKey: .grantId),
            tools: values.decode([String].self, forKey: .tools),
            projectName: projectName,
            declaredCommandIDs: declaredCommandIDs,
            allowsOutsidePaths: allowsOutsidePaths, allowsOutsideEdits: allowsOutsideEdits,
            dockerApprovalMode: dockerApprovalMode
        )
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(version, forKey: .version)
        try values.encode(grantId, forKey: .grantId)
        try values.encode(tools, forKey: .tools)
        try values.encodeIfPresent(projectName, forKey: .projectName)
        if version == 1, allowsOutsidePaths == true {
            try values.encode(true, forKey: .allowsOutsidePaths)
        }
        try values.encodeIfPresent(allowsOutsideEdits, forKey: .allowsOutsideEdits)
        try values.encodeIfPresent(dockerApprovalMode, forKey: .dockerApprovalMode)
        if version == 2 {
            try values.encode(declaredCommandIDs, forKey: .declaredCommandIDs)
        }
    }

    private static func projectNamePresent(_ values: KeyedDecodingContainer<CodingKeys>) -> Bool {
        values.contains(.projectName)
    }
}

struct NativeWorkspaceToolArguments: Codable, Equatable, Sendable {
    let path: String
    let text: String?
    let query: String?
    let destination: String?
    let expectedHash: String?
    let startLine: Int?
    let maxLines: Int?
    let oldText: String?
    let newText: String?
    let command: String?
    let timeoutSeconds: Int?
    let commandID: String?
    let requestsNetwork: Bool?

    init(path: String = "", text: String? = nil, query: String? = nil, destination: String? = nil, expectedHash: String? = nil, startLine: Int? = nil, maxLines: Int? = nil, oldText: String? = nil, newText: String? = nil, command: String? = nil, timeoutSeconds: Int? = nil, commandID: String? = nil, requestsNetwork: Bool? = nil) {
        self.path = path; self.text = text; self.query = query; self.destination = destination; self.expectedHash = expectedHash
        self.startLine = startLine; self.maxLines = maxLines; self.oldText = oldText; self.newText = newText; self.command = command; self.timeoutSeconds = timeoutSeconds; self.commandID = commandID
        self.requestsNetwork = requestsNetwork
    }

    private enum CodingKeys: String, CodingKey { case path, text, query, destination, expectedHash, startLine, maxLines, oldText, newText, command, timeoutSeconds, requestsNetwork, commandID = "commandId" }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: NativeWorkspaceCodingKey.self)
        guard Set(raw.allKeys.map(\.stringValue)).isSubset(of: ["path", "text", "query", "destination", "expectedHash", "startLine", "maxLines", "oldText", "newText", "command", "timeoutSeconds", "commandId", "requestsNetwork"]),
              try raw.allKeys.allSatisfy({ try !raw.decodeNil(forKey: $0) }) else { throw NativeRuntimeError.malformedResponse }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(path: try values.decodeIfPresent(String.self, forKey: .path) ?? "", text: try values.decodeIfPresent(String.self, forKey: .text),
            query: try values.decodeIfPresent(String.self, forKey: .query), destination: try values.decodeIfPresent(String.self, forKey: .destination),
            expectedHash: try values.decodeIfPresent(String.self, forKey: .expectedHash),
            startLine: try values.decodeIfPresent(Int.self, forKey: .startLine), maxLines: try values.decodeIfPresent(Int.self, forKey: .maxLines),
            oldText: try values.decodeIfPresent(String.self, forKey: .oldText), newText: try values.decodeIfPresent(String.self, forKey: .newText),
            command: try values.decodeIfPresent(String.self, forKey: .command), timeoutSeconds: try values.decodeIfPresent(Int.self, forKey: .timeoutSeconds),
            commandID: try values.decodeIfPresent(String.self, forKey: .commandID),
            requestsNetwork: try values.decodeIfPresent(Bool.self, forKey: .requestsNetwork))
    }

    func validate(tool: String, allowAbsolutePaths: Bool = false) throws {
        let allowAbsolute = allowAbsolutePaths && tool != "runCommand" && tool != "trashPath"
        guard NativeWorkspaceToolLimits.validPath(path, allowRoot: tool == "listDirectory" || tool == "searchFiles" || tool == "runCommand", allowAbsolute: allowAbsolute) else { throw NativeRuntimeError.malformedResponse }
        if let requestsNetwork, !requestsNetwork || tool != "runCommand" { throw NativeRuntimeError.malformedResponse }
        let fields = Set([(text == nil ? nil : "text"), (query == nil ? nil : "query"),
            (destination == nil ? nil : "destination"), (expectedHash == nil ? nil : "expectedHash"), (startLine == nil ? nil : "startLine"), (maxLines == nil ? nil : "maxLines"), (oldText == nil ? nil : "oldText"), (newText == nil ? nil : "newText"), (command == nil ? nil : "command"), (timeoutSeconds == nil ? nil : "timeoutSeconds"), (commandID == nil ? nil : "commandId")].compactMap { $0 })
        let expected: Set<String>
        switch tool {
        case "listDirectory", "readFile", "createDirectory", "trashPath": expected = []
        case "readFileRange": expected = ["startLine", "maxLines"]
        case "editFile": expected = ["expectedHash", "oldText", "newText"]
        case "searchFiles": expected = ["query"]
        case "createFile": expected = ["text"]
        case "replaceFile": expected = ["text", "expectedHash"]
        case "movePath": expected = ["destination"]
        case "runCommand": expected = timeoutSeconds == nil ? ["command"] : ["command", "timeoutSeconds"]
        default: throw NativeRuntimeError.malformedResponse
        }
        guard fields == expected else { throw NativeRuntimeError.malformedResponse }
        if let command { guard !command.isEmpty, command.utf8.count <= 8192, !command.contains("\0") else { throw NativeRuntimeError.malformedResponse } }
        if let timeoutSeconds { guard (1...120).contains(timeoutSeconds) else { throw NativeRuntimeError.malformedResponse } }
        if let startLine { guard (1...262145).contains(startLine) else { throw NativeRuntimeError.malformedResponse } }
        if let maxLines { guard (1...200).contains(maxLines) else { throw NativeRuntimeError.malformedResponse } }
        for fragment in [oldText, newText].compactMap({ $0 }) {
            guard fragment.utf8.count <= NativeWorkspaceToolLimits.maximumFragmentBytes, !fragment.contains("\0") else { throw NativeRuntimeError.malformedResponse }
        }
        if let oldText { guard !oldText.isEmpty else { throw NativeRuntimeError.malformedResponse } }
        if let text { guard text.utf8.count <= NativeWorkspaceToolLimits.maximumTextBytes, !text.contains("\0") else { throw NativeRuntimeError.malformedResponse } }
        if let query { guard !query.isEmpty, query.utf8.count <= 256, !query.unicodeScalars.contains(where: {
            $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
        }) else { throw NativeRuntimeError.malformedResponse } }
        if let destination { guard NativeWorkspaceToolLimits.validPath(destination, allowAbsolute: allowAbsolute) else { throw NativeRuntimeError.malformedResponse } }
        if let expectedHash { guard expectedHash.count == 64, expectedHash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw NativeRuntimeError.malformedResponse } }
    }

    /// Task-declared command mode is opt-in at the configuration layer. It is
    /// intentionally not accepted by the generic `validate(tool:)` entrypoint,
    /// which continues to require raw shell text for normal reviewed chat.
    func validate(configuration: NativeWorkspaceConfiguration, tool: String) throws {
        if tool == "runCommand", let identifiers = configuration.declaredCommandIDs {
            guard let commandID, identifiers.contains(commandID) else {
                throw NativeRuntimeError.malformedResponse
            }
            return try validateDeclaredCommand(id: commandID)
        }
        let permitsAbsolutePath = configuration.allowsOutsidePaths == true ||
            (configuration.allowsOutsideEdits == true && NativeAgentMutationOperation.toolNames.contains(tool))
        return try validate(tool: tool, allowAbsolutePaths: permitsAbsolutePath)
    }

    func validateDeclaredCommand(id: String) throws {
        guard path == ".", text == nil, query == nil, destination == nil,
              expectedHash == nil, startLine == nil, maxLines == nil,
              oldText == nil, newText == nil, command == nil,
              timeoutSeconds == nil, commandID == id, requestsNetwork == nil,
              NativeWorkspaceToolLimits.validID(id) else {
            throw NativeRuntimeError.malformedResponse
        }
    }
}

struct NativeWorkspaceToolCall: Equatable, Sendable {
    let callID: String
    let grantID: String
    let toolName: String
    let arguments: NativeWorkspaceToolArguments

    func validate(configuration: NativeWorkspaceConfiguration) throws {
        guard NativeWorkspaceToolLimits.validID(callID), grantID == configuration.grantId,
              configuration.tools.contains(toolName) else { throw NativeRuntimeError.unsafeCapabilities }
        try arguments.validate(configuration: configuration, tool: toolName)
    }
}

/// Display provenance only. It never authorizes tool use or result publication.
struct NativeChatCommandOutputOwner: Equatable, Sendable {
    let paneID: UUID
    let threadID: UUID?
    let selectionGeneration: UInt64
    let requestID: String
}

/// Native-only publication authority for one workspace run. Revocation and
/// authorization are synchronous so the supervisor can linearize the final
/// result handoff without awaiting the main actor or holding a lock while the
/// child pipe may apply backpressure.
final class NativeWorkspacePublicationFence: @unchecked Sendable {
    let grantID: String
    private let lock = NSLock()
    private var isActive = true
    private var outputOwner: NativeChatCommandOutputOwner?
    private var outputOwnerWasBound = false

    var chatOutputOwner: NativeChatCommandOutputOwner? { lock.withLock { outputOwner } }

    /// A reused fence must never relabel an earlier command as a later reply.
    func bindChatOutputOwner(_ owner: NativeChatCommandOutputOwner) {
        lock.withLock {
            if outputOwnerWasBound {
                if outputOwner != owner { outputOwner = nil }
                return
            }
            guard isActive else { return }
            outputOwnerWasBound = true
            outputOwner = owner
        }
    }
    private let projectLiveness: ProjectFileWriteLivenessLeaf?

    private init(validatedGrantID: String, projectLiveness: ProjectFileWriteLivenessLeaf? = nil) {
        grantID = validatedGrantID
        self.projectLiveness = projectLiveness
    }

    convenience init(grantID: String, projectLiveness: ProjectFileWriteLivenessLeaf? = nil) throws {
        guard NativeWorkspaceToolLimits.validID(grantID) else {
            throw NativeRuntimeError.invalidRequest("Agent access is unavailable.")
        }
        self.init(validatedGrantID: grantID, projectLiveness: projectLiveness)
    }

    convenience init(configuration: NativeWorkspaceConfiguration) {
        self.init(validatedGrantID: configuration.grantId)
    }

    func revoke() {
        lock.withLock { isActive = false }
    }

    /// Linearizes one native mutation syscall with revocation. The caller must
    /// keep reads, writes, fsync and IPC outside this short critical section.
    func performAuthorized<T>(grantID: String, operation: () throws -> T) throws -> T {
        if let projectLiveness {
            return try projectLiveness.withAdmission { try performActive(grantID: grantID, operation: operation) }
        }
        return try performActive(grantID: grantID, operation: operation)
    }

    private func performActive<T>(grantID: String, operation: () throws -> T) throws -> T {
        try lock.withLock {
            guard isActive, self.grantID == grantID else { throw NativeRuntimeError.cancelled }
            return try operation()
        }
    }

    func authorize(grantID: String) -> Bool {
        if let projectLiveness, (try? projectLiveness.validate()) == nil { return false }
        return lock.withLock { isActive && self.grantID == grantID }
    }
}

struct NativeWorkspaceToolResult: Equatable, Sendable {
    let success: Bool
    let output: String
    /// Never serialized. The native owner attaches this only after its final
    /// grant/run check, and may revoke it synchronously until publication.
    let publicationFence: NativeWorkspacePublicationFence?
    let selectedMutation: NativeAgentSelectedMutationReceipt?
    let nativeRemovalPath: String?

    init(
        success: Bool,
        output: String,
        publicationFence: NativeWorkspacePublicationFence? = nil,
        selectedMutation: NativeAgentSelectedMutationReceipt? = nil,
        nativeRemovalPath: String? = nil
    ) {
        self.success = success
        self.output = output
        self.publicationFence = publicationFence
        self.selectedMutation = selectedMutation
        self.nativeRemovalPath = nativeRemovalPath
    }

    func validateNativeRemoval(for call: NativeWorkspaceToolCall, commandExecuted: Bool) throws {
        guard let nativeRemovalPath, success, !commandExecuted,
              let removal = NativeAgentSimpleRemove.parse(call), removal.call.arguments.path == nativeRemovalPath else {
            throw NativeRuntimeError.unsafeCapabilities
        }
        try NativeSubscriptionMutationReceipt.validate(Data(output.utf8), call: removal.call)
    }

    func validateResult(for call: NativeWorkspaceToolCall, commandExecuted: Bool = false) throws {
        if nativeRemovalPath != nil {
            try validateNativeRemoval(for: call, commandExecuted: commandExecuted)
            return
        }
        let bytes = output.utf8.count
        if call.toolName == "runCommand", success || commandExecuted || bytes > NativeWorkspaceToolLimits.maximumFailureResultBytes || output.hasPrefix("{") {
            guard bytes <= 524288 else { throw NativeRuntimeError.outputTooLarge }
            let data = Data(output.utf8)
            let allowed: Set<String> = ["status", "output", "exitCode", "terminationSignal", "truncated", "timedOut", "cancelled", "launched", "cleanupIncomplete", "workspaceChanged", "message", "capabilityLimits", "executionKind", "externalEffect", "resourceName"]
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  Set(object.keys).isSubset(of: allowed), !object.values.contains(where: { $0 is NSNull }) else { throw NativeRuntimeError.malformedResponse }
            let receipt = try JSONDecoder().decode(NativeWorkspaceCommandReceipt.self, from: data)
            let isExternalDocker = receipt.executionKind == "externalDocker"
            let hasValidExecutionMetadata: Bool
            if isExternalDocker {
                hasValidExecutionMetadata = receipt.capabilityLimits == nil
                    && ["absent", "present", "unknown"].contains(receipt.externalEffect)
                    && ((receipt.externalEffect == "present") == (receipt.resourceName != nil))
                    && (receipt.resourceName?.utf8.count ?? 0) <= 128
            } else {
                hasValidExecutionMetadata = receipt.executionKind == nil
                    && receipt.externalEffect == nil && receipt.resourceName == nil
            }
            guard ["completed", "notLaunched", "cancelled", "timedOut", "outputLimit", "workspaceChanged", "supervisionFailed", "cleanupIncomplete"].contains(receipt.status),
                  receipt.output.utf8.count <= 196608, receipt.message.utf8.count <= 4096,
                  receipt.capabilityLimits == nil || receipt.capabilityLimits == NativeAgentCommandReceipt.strictSandboxLimits,
                  hasValidExecutionMetadata,
                  receipt.exitCode == nil || (0...255).contains(receipt.exitCode!),
                  receipt.terminationSignal == nil || (1...128).contains(receipt.terminationSignal!),
                  success == (receipt.status == "completed" && receipt.exitCode == 0 && !receipt.truncated && !receipt.timedOut && !receipt.cancelled && !receipt.cleanupIncomplete && !receipt.workspaceChanged)
            else { throw NativeRuntimeError.malformedResponse }
        } else if !success, bytes > NativeWorkspaceToolLimits.maximumFailureResultBytes {
            throw NativeRuntimeError.outputTooLarge
        }
    }

    /// Validate the content-bearing read contract before budgeting or publication.
    func readContextBytes(for call: NativeWorkspaceToolCall) throws -> Int {
        guard success, ["readFile", "readFileRange"].contains(call.toolName) else { return 0 }
        let data = Data(output.utf8)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw NativeRuntimeError.malformedResponse }
        let common: Set<String> = ["path", "text", "byteCount", "sha256"]
        let allowed = call.toolName == "readFile" ? common : common.union(["fullFileByteCount", "totalLines", "startLine", "endLine", "nextStartLine", "truncated"])
        guard Set(object.keys).isSubset(of: allowed), !object.values.contains(where: { $0 is NSNull }) else { throw NativeRuntimeError.malformedResponse }
        let decoded = try JSONDecoder().decode(NativeWorkspaceReadResult.self, from: data)
        let bytes = decoded.text.utf8.count
        guard decoded.path == call.arguments.path, bytes == decoded.byteCount,
              bytes <= NativeWorkspaceToolLimits.maximumTextBytes, !decoded.text.contains("\0"),
              decoded.sha256.utf8.count == 64,
              decoded.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw NativeRuntimeError.malformedResponse }
        if call.toolName == "readFileRange" {
            guard bytes <= NativeWorkspaceToolLimits.maximumFragmentBytes,
                  decoded.startLine == call.arguments.startLine,
                  let fullSize = decoded.fullFileByteCount, (bytes...NativeWorkspaceToolLimits.maximumTextBytes).contains(fullSize),
                  let lines = decoded.totalLines, (0...262145).contains(lines),
                  let end = decoded.endLine, (0...262145).contains(end), decoded.truncated != nil,
                  decoded.nextStartLine == nil || (1...262145).contains(decoded.nextStartLine!) else { throw NativeRuntimeError.malformedResponse }
            let truncated = end < lines
            guard decoded.truncated == truncated, decoded.nextStartLine == (truncated ? end + 1 : nil),
                  let start = decoded.startLine, let requested = call.arguments.maxLines else { throw NativeRuntimeError.malformedResponse }
            if lines == 0 {
                guard bytes == 0, fullSize == 0, start == 1, end == 0 else { throw NativeRuntimeError.malformedResponse }
            } else if start > lines {
                // A range request may arrive after the final window. It is a
                // valid empty EOF marker, never extra file content.
                guard bytes == 0, end == lines, decoded.truncated == false,
                      decoded.nextStartLine == nil else { throw NativeRuntimeError.malformedResponse }
            } else {
                guard end >= start, end <= lines, end - start + 1 <= requested else { throw NativeRuntimeError.malformedResponse }
            }
        }
        return bytes
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.success == rhs.success, lhs.output == rhs.output,
              lhs.selectedMutation == rhs.selectedMutation,
              lhs.nativeRemovalPath == rhs.nativeRemovalPath else { return false }
        switch (lhs.publicationFence, rhs.publicationFence) {
        case (nil, nil): return true
        case let (left?, right?): return left === right
        default: return false
        }
    }
}

private struct NativeWorkspaceCommandReceipt: Decodable {
    let status: String
    let output: String
    let exitCode: Int?
    let terminationSignal: Int?
    let truncated: Bool
    let timedOut: Bool
    let cancelled: Bool
    let launched: Bool
    let cleanupIncomplete: Bool
    let workspaceChanged: Bool
    let message: String
    let capabilityLimits: [String]?
    let executionKind: String?
    let externalEffect: String?
    let resourceName: String?
}

private struct NativeWorkspaceReadResult: Decodable {
    let path: String
    let text: String
    let byteCount: Int
    let sha256: String
    let fullFileByteCount: Int?
    let totalLines: Int?
    let startLine: Int?
    let endLine: Int?
    let nextStartLine: Int?
    let truncated: Bool?
}

/// Trusted native-only execution controls. Never constructed from child frames.
struct NativeWorkspaceToolExecutionContext: Sendable {
    let beginApproval: @Sendable () async throws -> Void
    let endApproval: @Sendable () async throws -> Void
    let beginExecution: @Sendable () async throws -> Void
    let endExecution: @Sendable () async throws -> Void
    let publicationFence: NativeWorkspacePublicationFence?
    let registerCommandSettlement: @Sendable (NativeAgentCommandAccessSettlement) -> Void
    let registerCommandProbeSettlement: @Sendable (NativeAgentCommandAccessSettlement) -> Void
    let reviewBridge: NativeChatToolReviewBridge?

    init(beginApproval: @escaping @Sendable () async throws -> Void,
         endApproval: @escaping @Sendable () async throws -> Void,
         beginExecution: @escaping @Sendable () async throws -> Void = {},
         endExecution: @escaping @Sendable () async throws -> Void = {},
         publicationFence: NativeWorkspacePublicationFence? = nil,
         registerCommandSettlement: @escaping @Sendable (NativeAgentCommandAccessSettlement) -> Void = { _ in },
         registerCommandProbeSettlement: @escaping @Sendable (NativeAgentCommandAccessSettlement) -> Void = { _ in },
         reviewBridge: NativeChatToolReviewBridge? = nil) {
        self.beginApproval = beginApproval
        self.endApproval = endApproval
        self.beginExecution = beginExecution
        self.endExecution = endExecution
        self.publicationFence = publicationFence
        self.registerCommandSettlement = registerCommandSettlement
        self.registerCommandProbeSettlement = registerCommandProbeSettlement
        self.reviewBridge = reviewBridge
    }

    static let unmanaged = Self(beginApproval: {}, endApproval: {})

    func withPublicationFence(_ fence: NativeWorkspacePublicationFence) -> Self {
        Self(beginApproval: beginApproval, endApproval: endApproval, beginExecution: beginExecution, endExecution: endExecution,
             publicationFence: fence, registerCommandSettlement: registerCommandSettlement,
             registerCommandProbeSettlement: registerCommandProbeSettlement, reviewBridge: reviewBridge)
    }
}

typealias NativeWorkspaceToolHandler = @Sendable (NativeWorkspaceToolCall, NativeWorkspaceToolExecutionContext) async -> NativeWorkspaceToolResult

private struct NativeWorkspaceCodingKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}
