import Foundation

/// Pure, synchronous parser for an executable-bound Claude workspace protocol.
/// It owns protocol facts only. The account client owns every pipe write, native
/// invocation, cancellation, EOF, process and run-binding check.
struct NativeClaudeWorkspaceSession: Sendable {
    struct Limits: Sendable {
        let maximumFrameBytesIncludingLF: Int
        let maximumCalls: Int
        let maximumArgumentBytesPerSource: Int
        let maximumOtherOutputBytes: Int

        static let production = Limits(
            maximumFrameBytesIncludingLF: 4_194_304,
            maximumCalls: 24,
            maximumArgumentBytesPerSource: 8_388_608,
            maximumOtherOutputBytes: 8_388_608
        )
    }

    struct SetupWriteToken: Hashable, Sendable {
        fileprivate let runID: UUID
        fileprivate let id: UUID
    }

    /// Bytes are a complete LF-terminated NDJSON frame. Only the fixed handshake
    /// factories in this type can construct a value.
    struct PreparedControlFrame: Sendable {
        let bytes: Data
        fileprivate init(_ bytes: Data) { self.bytes = bytes }
    }

    struct TerminalCandidate: Sendable, Equatable {
        let text: String
        let model: String
        let sessionID: NativeSubscriptionOpaqueID
    }

    enum Action: Sendable {
        case sendControl(SetupWriteToken, PreparedControlFrame)
        case sendUserInput(SetupWriteToken)
        case accepted
        case nativeCall(NativeClaudeWorkspaceCallLedger.Reservation)
        case textDelta(String)
        case terminalCandidate(TerminalCandidate)
    }

    private enum SetupKind: Hashable, Sendable { case mcpInitialize, mcpInitialized, toolsList, userInput, refusal(NativeSubscriptionOpaqueID) }
    private enum SetupPhase: Sendable, Equatable { case issued, begun, succeeded }
    private struct SetupWrite: Sendable { let kind: SetupKind; var phase: SetupPhase }
    private enum BlockKind: Sendable {
        case tool(id: NativeSubscriptionOpaqueID, name: String, arguments: Data)
        case text(Data)
        case thinking(text: Data, signature: Data)
        case redactedThinking(Data)
    }
    private enum NonToolBlock: Sendable {
        case text(Data)
        case thinking(text: Data, signature: Data)
        case redactedThinking(Data)
    }
    private struct Message: Sendable {
        let id: NativeSubscriptionOpaqueID
        var nextIndex = 0
        var activeIndex: Int?
        var activeBlock: BlockKind?
        var toolCount = 0
        var messageDeltaSeen = false
        var stopReason: String?
        var stopped = false
        var recoveryNoticeSeen = false
        var nonToolBlocks: [Int: NonToolBlock] = [:]
        var mirroredNonToolBlocks = Set<Int>()
        var allNonToolMirrorsSeen: Bool {
            nonToolBlocks.count == mirroredNonToolBlocks.count
        }
    }
    private struct PendingCallback: Sendable {
        let frame: Data
        let name: String
        let toolUse: NativeSubscriptionOpaqueID
        let rpc: NativeSubscriptionRPCID
        let outer: NativeSubscriptionOpaqueID
        let argumentBytes: Int
    }

    private let runID: UUID
    private let initializeID: NativeSubscriptionOpaqueID
    private let protocolProfile: NativeClaudeProtocolProfile
    private var receivedFrame = false
    private var receivedFrameCount = 0
    private let selectedModel: String
    private let reasoningEffort: String?
    private let requiresImageInput: Bool
    private let catalog: NativeSubscriptionToolCatalog
    private let limits: Limits
    private var ledger: NativeClaudeWorkspaceCallLedger

    private var initializeAcknowledged = false
    private var mcpInitializeSeen = false
    private var mcpInitializedSeen = false
    private var toolsListSeen = false
    private var systemInitialized = false
    private var acceptedEmitted = false
    private(set) var handshakeAccepted = false
    private var setupWrites: [SetupWriteToken: SetupWrite] = [:]
    private var setupKinds = Set<SetupKind>()

    private var vendorSessionID: NativeSubscriptionOpaqueID?
    private var verifiedModel: String?
    private var refusalCount = 0
    private var currentMessage: Message?
    private var completedMessages = Set<NativeSubscriptionOpaqueID>()
    private var toolMessages: [NativeSubscriptionOpaqueID: NativeSubscriptionOpaqueID] = [:]
    private var pendingCallbacks: [NativeSubscriptionOpaqueID: PendingCallback] = [:]
    private var rejectedTools: [NativeSubscriptionOpaqueID: (message: NativeSubscriptionOpaqueID, name: String)] = [:]
    private var refusedToolCallbacks = Set<NativeSubscriptionOpaqueID>()
    private var streamedToolNames: [NativeSubscriptionOpaqueID: String] = [:]
    private var validatedToolStreams = Set<NativeSubscriptionOpaqueID>()
    private var validatedToolMirrors = Set<NativeSubscriptionOpaqueID>()
    private var pendingRefusals: [Action] = []
    private var pendingCallbackBytes = 0
    private var usedOuterControls = Set<NativeSubscriptionOpaqueID>()
    private var usedRPCs = Set<NativeSubscriptionRPCID>()
    private var eventUUIDs = Set<NativeSubscriptionOpaqueID>()
    private var heartbeatIDs = Set<NativeSubscriptionOpaqueID>()
    private var recoveryCount = 0
    private var visibleText = Data()
    private var streamedArgumentBytes = 0
    private var mirrorArgumentBytes = 0
    private var callbackArgumentBytes = 0
    private var otherOutputBytes = 0
    private(set) var ignoredMetadata = NativeClaudeWorkspaceDiagnostic.IgnoredMetadata()
    private var ignoredDisplayEvents = 0

    private var activeReservation: NativeClaudeWorkspaceCallLedger.Reservation?
    private var activeReply: NativeSubscriptionPreparedReply?
    private var activeWrite: NativeClaudeWorkspaceCallLedger.WriteToken?
    private var activeWriteSucceeded = false
    private var activeEchoSeen = false
    private var completedCallCount = 0
    private var pendingTextDeltas: [String] = []
    private(set) var terminalCandidate: TerminalCandidate?
    private(set) var failed = false

    init(
        runID: UUID,
        initializeID: NativeSubscriptionOpaqueID,
        selectedModel: String,
        reasoningEffort: String? = nil,
        catalog: NativeSubscriptionToolCatalog,
        limits: Limits = .production,
        protocolProfile: NativeClaudeProtocolProfile = .pinned2_1_133,
        requiresImageInput: Bool = false
    ) throws {
        guard !selectedModel.isEmpty, selectedModel.utf8.count <= 256,
              reasoningEffort.map(NativeClaudeModel.isValidReasoningEffort) ?? true,
              NativeSubscriptionToolCatalog.readNames.allSatisfy(catalog.names.contains),
              limits.maximumFrameBytesIncludingLF == 4_194_304,
              (1...24).contains(limits.maximumCalls),
              (1...8_388_608).contains(limits.maximumArgumentBytesPerSource),
              (1...8_388_608).contains(limits.maximumOtherOutputBytes) else {
            throw NativeSubscriptionToolError.unsupported
        }
        self.protocolProfile = protocolProfile
        self.runID = runID
        self.initializeID = initializeID
        self.selectedModel = selectedModel
        self.reasoningEffort = reasoningEffort
        self.requiresImageInput = requiresImageInput
        self.catalog = catalog
        self.limits = limits
        ledger = try .init(scope: .claude(session: runID), catalog: catalog, maximumCalls: limits.maximumCalls)
    }

    /// Only parser-originated tool protocol errors acquire this presentation.
    /// The run's handler, history, transport and cleanup paths do not use it.
    mutating func receiveForRuntime(_ frame: Data) throws -> [Action] {
        do { return try receive(frame) }
        catch where error is NativeSubscriptionToolError || error is NativeClaudeWorkspacePluginUnsupported {
            throw NativeClaudeWorkspaceProtocolFailure()
        }
    }

    mutating func receive(_ frame: Data) throws -> [Action] {
        guard !failed else { throw NativeSubscriptionToolError.terminal }
        if receivedFrameCount < Int.max { receivedFrameCount += 1 }
        ignoredMetadata.beginFrame()
        defer {
            if terminalCandidate != nil || failed {
                NativeCLIDisplayDiagnostics.shared.record(vendor: .claude, ignoredFields: ignoredMetadata.total,
                                                          ignoredEvents: ignoredDisplayEvents)
            }
        }
        var diagnosticStage = NativeClaudeWorkspaceDiagnostic.Stage.frame
        var rejectionCheck = NativeClaudeWorkspaceRejectionDiagnostic.Check.unspecified
        do {
            guard frame.count + 1 <= limits.maximumFrameBytesIncludingLF else {
                throw NativeSubscriptionToolError.limit
            }
            let top = try NativeSubscriptionStrictJSON.objectFields(frame,
                maximumBytes: limits.maximumFrameBytesIncludingLF - 1)
            let type = try Self.string(top, "type")
            diagnosticStage = NativeClaudeWorkspaceDiagnostic.stage(for: type)
            if protocolProfile.isCandidate,
               !["control_request", "control_response", "system", "rate_limit_event", "tool_progress",
                 "prompt_suggestion", "keep_alive", "stream_event", "assistant", "user", "result"].contains(type) {
                ignoredMetadata.observe(top.filter { $0.key != Self.key("type") })
                ignoredDisplayEvents = min(NativeCLIDisplayDiagnostics.maxCount, ignoredDisplayEvents + 1)
                try chargeOther(frame.count)
                return []
            }
            if terminalCandidate != nil {
                guard protocolProfile.isCandidate,
                      !["control_request", "control_response", "assistant", "user", "result", "stream_event"].contains(type),
                      type != "system" || (try? Self.string(top, "subtype")) != "init" else {
                    throw NativeSubscriptionToolError.terminal
                }
                return try receiveDisplay(top, frame: frame, required: [])
            }
            let isFirstFrame = !receivedFrame
            receivedFrame = true
            let invalidation = ["type", "subtype", "event", "uuid", "session_id"]
            if isFirstFrame, protocolProfile.allowsRunUIInvalidation, type == "system",
               (try? Self.string(top, "subtype")) == "ui_invalidate",
               NativeClaudeTextProtocol.isUIInvalidation(try Self.jsonObject(top.filter {
                   Set(invalidation.map(Self.key)).contains($0.key)
               }), allowsMetadata: protocolProfile.admitsAdditiveMetadata) {
                try requireInertMetadata(top, invalidation)
                try recordEvent(try Self.opaque(top, "uuid"))
                try chargeOther(frame.count)
                return []
            }
            switch type {
            case "control_response": return try receiveInitializeAcknowledgement(top, frame: frame)
            case "control_request": return try receiveControl(top, frame: frame)
            case "system": return try receiveSystem(top, frame: frame)
            case "rate_limit_event": return try receiveRateLimit(top, frame: frame)
            case "tool_progress": return try receiveToolProgress(top, frame: frame)
            case "prompt_suggestion" where protocolProfile.isCandidate, "keep_alive" where protocolProfile.isCandidate:
                return try receiveDisplay(top, frame: frame, required: [], optional: ["suggestion"])
            case "stream_event": return try receiveStream(top, frame: frame, check: &rejectionCheck)
            case "assistant": return try receiveAssistant(top, frame: frame)
            case "user":
                if top[Self.key("isSynthetic")] != nil { return try receiveRecoveryNotice(top, frame: frame) }
                return try receiveEcho(frame, fields: top)
            case "result": return try receiveResult(top, frame: frame)
            default:
                guard protocolProfile.isCandidate else {
                    throw NativeSubscriptionToolError.unsupported
                }
                return try receiveDisplay(top, frame: frame, required: [])
            }
        } catch {
            NativeClaudeWorkspaceDiagnostic.record(error, at: diagnosticStage)
            if (error as? NativeSubscriptionToolError) == .invalidIdentity {
                NativeCLIDisplayDiagnostics.shared.recordRefusal(vendor: .claude, check: .identity,
                    kind: diagnosticStage == .control ? .request : .event, method: nil)
            }
            let activeBlock: NativeClaudeWorkspaceDiagnostic.ActiveBlockKind = switch currentMessage?.activeBlock {
            case .none: .none
            case .some(.tool): .tool
            case .some(.text): .text
            case .some(.thinking): .thinking
            case .some(.redactedThinking): .redactedThinking
            }
            switch error as? NativeRuntimeError {
            case .some(.runtimeFailure(let code, _, _)) where ["claude-workspace-account-rejected",
                "claude-workspace-rate-limited", "claude-workspace-provider-error"].contains(code): break
            default:
                if diagnosticStage == .stream {
                    NativeClaudeWorkspaceDiagnostic.recordStreamShape(frame, activeBlock: activeBlock)
                }
                NativeClaudeWorkspaceDiagnostic.recordSchemaShapes(frame, profile: protocolProfile)
            }
            if error is NativeSubscriptionToolError || error is NativeClaudeWorkspacePluginUnsupported {
                let record = NativeClaudeWorkspaceRejectionDiagnostic.capture(
                    frame: frame, sequence: receivedFrameCount, error: error, stage: diagnosticStage,
                    activeBlock: activeBlock, activeBlockIndex: currentMessage?.activeIndex, check: rejectionCheck)
                NativeClaudeWorkspaceRejectionStore.shared.append(record)
            }
            reject()
            throw error
        }
    }

    mutating func setupWriteBegan(_ token: SetupWriteToken) throws {
        try guarded { session in
            guard token.runID == session.runID, var write = session.setupWrites[token], write.phase == .issued else {
                throw NativeSubscriptionToolError.invalidPhase
            }
            write.phase = .begun; session.setupWrites[token] = write
        }
    }

    mutating func setupWriteSucceeded(_ token: SetupWriteToken) throws -> [Action] {
        try guarded(allowTerminal: true) { session in
            guard token.runID == session.runID, var write = session.setupWrites[token], write.phase == .begun else {
                throw NativeSubscriptionToolError.invalidPhase
            }
            write.phase = .succeeded; session.setupWrites[token] = write
            return try session.advance()
        }
    }

    mutating func nativeStarted(_ reservation: NativeClaudeWorkspaceCallLedger.Reservation) throws {
        try guarded { session in
            guard session.activeReservation?.token == reservation.token,
                  session.activeReservation?.call.identity == reservation.call.identity else {
                throw NativeSubscriptionToolError.invalidIdentity
            }
            try session.ledger.nativeStarted(reservation.token)
        }
    }

    mutating func prepared(
        _ reply: NativeSubscriptionPreparedReply,
        for reservation: NativeClaudeWorkspaceCallLedger.Reservation
    ) throws {
        try guarded { session in
            guard session.activeReservation?.token == reservation.token, session.activeReply == nil else {
                throw NativeSubscriptionToolError.invalidPhase
            }
            try session.ledger.prepared(reply, for: reservation.token)
            session.activeReply = reply
        }
    }

    mutating func publicationBegan(
        _ reservation: NativeClaudeWorkspaceCallLedger.Reservation,
        admission: NativeSubscriptionPublicationAdmission
    ) throws -> NativeClaudeWorkspaceCallLedger.WriteToken {
        try guarded { session in
            guard session.activeReservation?.token == reservation.token, session.activeReply != nil, session.activeWrite == nil else {
                throw NativeSubscriptionToolError.invalidPhase
            }
            let write = try session.ledger.publicationBegan(reservation.token, admission: admission)
            session.activeWrite = write
            return write
        }
    }

    mutating func publicationSucceeded(
        _ write: NativeClaudeWorkspaceCallLedger.WriteToken
    ) throws -> [Action] {
        guard !failed else { throw NativeSubscriptionToolError.terminal }
        do {
            guard activeWrite == write else { throw NativeSubscriptionToolError.invalidIdentity }
            try ledger.publicationSucceeded(write)
            activeWriteSucceeded = true
            if activeEchoSeen { clearCompletedCall() }
            return try advance()
        } catch {
            reject()
            throw error
        }
    }

    var readyToCloseInput: Bool {
        !failed && terminalCandidate != nil && handshakeAccepted &&
        setupWrites.values.allSatisfy { $0.phase == .succeeded } &&
        pendingCallbacks.isEmpty && activeReservation == nil && ledger.isSettled &&
        (currentMessage?.stopped ?? true)
    }

    mutating func reject() {
        guard !failed else { return }
        failed = true
        pendingCallbacks.removeAll(keepingCapacity: false)
        activeReply = nil
        ledger.reject()
    }

    // MARK: - Handshake

    private mutating func receiveInitializeAcknowledgement(
        _ top: [Data: Data], frame: Data
    ) throws -> [Action] {
        try requireInertMetadata(top, ["type", "response"])
        guard !initializeAcknowledged else { throw NativeSubscriptionToolError.replay }
        let response = try Self.object(top, "response")
        let keys = protocolProfile.isCandidate ? ["subtype", "request_id", "response"] : protocolProfile.initializeResponseKeys
        if protocolProfile.isCandidate {
            try requireInertMetadata(response, keys)
            for name in ["pending_permission_requests", "pending_user_dialog_requests", "pending_elicitation_requests"] where response[Self.key(name)] != nil {
                guard try Self.jsonArray(response, name).isEmpty else { throw NativeSubscriptionToolError.unsupported }
            }
        } else { _ = try requireWithMetadata(response, keys, optional: []) }
        guard try Self.string(response, "subtype") == "success",
              try Self.opaque(response, "request_id") == initializeID else {
            throw NativeSubscriptionToolError.invalidIdentity
        }
        let payload = try Self.object(response, "response")
        let decoded = try Self.jsonObject(payload)
        guard protocolProfile.acceptsReportedVersion(decoded["claude_code_version"]),
              let commands = decoded["commands"] as? [Any], commands.isEmpty,
              let selected = try NativeClaudeModel.parse(decoded["models"]).first(where: { $0.id.utf8.elementsEqual(selectedModel.utf8) && $0.isSupported }) else {
            throw NativeSubscriptionToolError.unsupported
        }
        try selected.validate(reasoningEffort: reasoningEffort)
        if requiresImageInput, !selected.supportsImageInput {
            throw NativeSubscriptionAttachmentAdmission.imageModelError(provider: .claude)
        }
        initializeAcknowledged = true
        try chargeOther(frame.count)
        let token = try issueSetup(.userInput)
        var actions: [Action] = [.sendUserInput(token)]
        actions += try advance()
        return actions
    }

    private mutating func receiveControl(_ top: [Data: Data], frame: Data) throws -> [Action] {
        try require(top, ["type", "request_id", "request"])
        let outer = try Self.opaque(top, "request_id")
        guard usedOuterControls.insert(outer).inserted else { throw NativeSubscriptionToolError.replay }
        let request = try Self.object(top, "request")
        let subtype = try Self.string(request, "subtype")
        if protocolProfile.isCandidate, subtype != "mcp_message" {
            try chargeOther(frame.count)
            return try refuseControl(outer: outer, permission: subtype == "can_use_tool", method: subtype)
        }
        try require(request, ["subtype", "server_name", "message"])
        guard subtype == "mcp_message",
              try Self.string(request, "server_name") == "fusion" else {
            throw NativeSubscriptionToolError.unsupported
        }
        let message = try Self.object(request, "message")
        guard try Self.string(message, "jsonrpc") == "2.0" else {
            throw NativeSubscriptionToolError.unsupported
        }
        let method = try Self.string(message, "method")
        switch method {
        case "initialize":
            try require(message, ["method", "params", "jsonrpc", "id"])
            guard !mcpInitializeSeen else { throw NativeSubscriptionToolError.replay }
            let rpc = try Self.rpc(message, "id")
            try claimRPC(rpc)
            let params = try Self.object(message, "params")
            try require(params, ["protocolVersion", "capabilities", "clientInfo"])
            guard try Self.string(params, "protocolVersion") == "2025-11-25",
                  try Self.object(params, "capabilities").isEmpty else {
                throw NativeSubscriptionToolError.unsupported
            }
            let client = try Self.object(params, "clientInfo")
            try require(client, ["name", "title", "version", "description", "websiteUrl"])
            guard try Self.string(client, "name") == "claude-code",
                  try Self.string(client, "title") == "Claude Code",
                  try Self.string(client, "version") == protocolProfile.rawValue else {
                throw NativeSubscriptionToolError.unsupported
            }
            mcpInitializeSeen = true
            let prepared = try prepareControl(outer: outer, body: [
                "jsonrpc": "2.0", "id": Self.wire(rpc),
                "result": [
                    "capabilities": ["tools": [:]],
                    "protocolVersion": "2025-11-25",
                    "serverInfo": ["name": "fusion", "version": "1"]
                ]
            ])
            try chargeOther(frame.count)
            return [.sendControl(try issueSetup(.mcpInitialize), prepared)]
        case "notifications/initialized":
            try require(message, ["method", "jsonrpc"])
            guard mcpInitializeSeen, !mcpInitializedSeen else { throw NativeSubscriptionToolError.invalidPhase }
            mcpInitializedSeen = true
            let prepared = try prepareControl(outer: outer, body: [:])
            try chargeOther(frame.count)
            return [.sendControl(try issueSetup(.mcpInitialized), prepared)]
        case "tools/list":
            try require(message, ["method", "jsonrpc", "id"])
            guard mcpInitializedSeen, !toolsListSeen else { throw NativeSubscriptionToolError.invalidPhase }
            let rpc = try Self.rpc(message, "id")
            try claimRPC(rpc)
            let tools = try NativeClaudeWorkspaceToolSpecifications.wireSpecifications(catalog: catalog)
            let prepared = try prepareControl(outer: outer, body: [
                "jsonrpc": "2.0", "id": Self.wire(rpc), "result": ["tools": tools]
            ])
            toolsListSeen = true
            try chargeOther(frame.count)
            return [.sendControl(try issueSetup(.toolsList), prepared)]
        case "tools/call":
            guard toolsListSeen else { throw NativeSubscriptionToolError.invalidPhase }
            if protocolProfile.isCandidate {
                let params = try Self.object(message, "params")
                let name = try Self.string(params, "name")
                if !catalog.names.contains(name) {
                    let rpc = try Self.rpc(message, "id")
                    let metadata = try Self.object(params, "_meta")
                    let tool = try Self.opaque(metadata, "claudecode/toolUseId")
                    guard try Self.rpc(metadata, "progressToken") == rpc, toolMessages[tool] == nil,
                          rejectedTools[tool].map({ $0.name == name }) ?? true else {
                        throw NativeSubscriptionToolError.invalidIdentity
                    }
                    guard refusedToolCallbacks.insert(tool).inserted else { throw NativeSubscriptionToolError.replay }
                    try claimRPC(rpc)
                    try chargeOther(frame.count)
                    return try refuseTool(outer: outer, rpc: rpc)
                }
            }
            let pending = try parsePendingCallback(frame, message: message, outer: outer)
            guard streamedToolNames[pending.toolUse].map({ $0 == pending.name }) ?? true else {
                throw NativeSubscriptionToolError.invalidIdentity
            }
            guard pendingCallbacks[pending.toolUse] == nil,
                  callbackArgumentBytes + pending.argumentBytes <= limits.maximumArgumentBytesPerSource else {
                throw NativeSubscriptionToolError.limit
            }
            try claimRPC(pending.rpc)
            callbackArgumentBytes += pending.argumentBytes
            if let owner = toolMessages[pending.toolUse],
               validatedToolStreams.contains(pending.toolUse), validatedToolMirrors.contains(pending.toolUse) {
                try recordCallback(pending, message: owner)
            } else if let rejected = rejectedTools[pending.toolUse] {
                try recordCallback(pending, message: rejected.message)
            } else {
                guard pendingCallbacks.count < limits.maximumCalls,
                      pendingCallbackBytes + frame.count <= limits.maximumArgumentBytesPerSource else {
                    throw NativeSubscriptionToolError.limit
                }
                pendingCallbacks[pending.toolUse] = pending
                pendingCallbackBytes += frame.count
            }
            try chargeOther(max(0, frame.count - pending.argumentBytes))
            return try advance()
        default:
            guard protocolProfile.isCandidate else { throw NativeSubscriptionToolError.unsupported }
            try chargeOther(frame.count)
            return try refuseControl(outer: outer, method: method)
        }
    }

    private mutating func receiveSystem(_ top: [Data: Data], frame: Data) throws -> [Action] {
        let subtype = try Self.string(top, "subtype")
        if subtype == "init" {
            let required = protocolProfile.isCandidate
                ? ["type", "subtype", "session_id", "tools", "mcp_servers", "model", "permissionMode",
                   "slash_commands", "claude_code_version", "plugins", "uuid"]
                : protocolProfile.systemInitKeys
            try requireInertMetadata(top, required, optional: NativeClaudeProtocolProfile.systemInitDisplayKeys)
            guard !systemInitialized else { throw NativeSubscriptionToolError.replay }
            let coreKeys = Set(required.map(Self.key))
            let object = try Self.jsonObject(top.filter { coreKeys.contains($0.key) })
            guard (object["plugins"] as? [Any])?.isEmpty == true else { throw NativeClaudeWorkspacePluginUnsupported() }
            let expectedTools = catalog.names.map { "mcp__fusion__\($0)" }
            // The pinned CLI canonicalizes tool order. Require the exact bytewise
            // set and original cardinality so reorder is accepted, but duplicate,
            // missing and extra tools cannot broaden the catalog.
            let expectedPermissionMode = catalog.allowsOutsidePaths ? "bypassPermissions" : "dontAsk"
            guard let tools = object["tools"] as? [String], tools.count == expectedTools.count,
                  Set(tools.map { Data($0.utf8) }) == Set(expectedTools.map { Data($0.utf8) }),
                  let servers = object["mcp_servers"] as? [[String: Any]], servers.count == 1,
                  servers[0]["name"] as? String == "fusion", servers[0]["status"] as? String == "connected",
                  object["permissionMode"] as? String == expectedPermissionMode,
                  (object["slash_commands"] as? [Any])?.isEmpty == true,
                  protocolProfile.acceptsReportedVersion(object["claude_code_version"], required: true),
                  let model = object["model"] as? String, !model.isEmpty,
                  NativeClaudeModel.sessionModel(model, matchesSelection: selectedModel) else {
                throw NativeSubscriptionToolError.unsupported
            }
            let session = try Self.opaque(top, "session_id")
            guard UUID(uuidString: session.string) != nil else { throw NativeSubscriptionToolError.invalidIdentity }
            try recordEvent(try Self.opaque(top, "uuid"))
            verifiedModel = object["model"] as? String
            vendorSessionID = session
            systemInitialized = true
            try chargeOther(frame.count)
            return try advance()
        }
        if protocolProfile.isCandidate {
            return try receiveDisplay(top, frame: frame, required: ["subtype"],
                optional: ["status", "estimated_tokens", "estimated_tokens_delta", "user_message_uuid"])
        }
        try requireInertMetadata(top, ["type", "subtype", "status", "uuid", "session_id"])
        try requireSession(top)
        guard subtype == "status", try Self.string(top, "status") == "requesting" else {
            throw NativeSubscriptionToolError.unsupported
        }
        try recordEvent(try Self.opaque(top, "uuid"))
        try chargeOther(frame.count)
        return []
    }

    private mutating func receiveDisplay(_ top: [Data: Data], frame: Data, required: [String],
                                         optional: [String] = []) throws -> [Action] {
        try requireInertMetadata(top, ["type", "session_id", "uuid"] + required, optional: optional)
        try requireSession(top)
        guard protocolInputReady else { throw NativeSubscriptionToolError.invalidPhase }
        try recordEvent(Self.opaque(top, "uuid"))
        try chargeOther(frame.count)
        ignoredDisplayEvents = min(NativeCLIDisplayDiagnostics.maxCount, ignoredDisplayEvents + 1)
        return []
    }

    // MARK: - Stream and mirrors

    /// Subscription quota telemetry carries no tool authority and cannot settle
    /// a turn. Even a rejected quota window may coexist with another allowance;
    /// only the normal result/transport path determines the turn's outcome.
    private mutating func receiveRateLimit(_ top: [Data: Data], frame: Data) throws -> [Action] {
        if protocolProfile.isCandidate {
            return try receiveDisplay(top, frame: frame, required: [], optional: ["rate_limit_info"])
        }
        try requireInertMetadata(top, ["type", "rate_limit_info", "uuid", "session_id"])
        try requireSession(top)
        guard protocolInputReady else { throw NativeSubscriptionToolError.invalidPhase }
        // The complete frame was already checked for duplicate keys and bounded JSON structure.
        guard let raw = top[Self.key("rate_limit_info")],
              let info = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
              NativeClaudeRateLimitInfoValidator.accepts(info, profile: protocolProfile) else {
            throw NativeSubscriptionToolError.invalidJSON
        }
        try recordEvent(try Self.opaque(top, "uuid"))
        try chargeOther(frame.count)
        return []
    }

    private mutating func receiveStream(_ top: [Data: Data], frame: Data,
                                        check: inout NativeClaudeWorkspaceRejectionDiagnostic.Check) throws -> [Action] {
        check = .streamEnvelope
        let event = try Self.object(top, "event")
        let kind = try Self.string(event, "type")
        if protocolProfile.isCandidate,
           !["message_start", "content_block_start", "content_block_delta", "content_block_stop", "message_delta", "message_stop"].contains(kind) {
            try requireInertMetadata(event, ["type"])
            guard try Self.isNull(top, "parent_tool_use_id") else { throw NativeSubscriptionToolError.invalidIdentity }
            if top[Self.key("api_message_id")] != nil {
                guard try Self.opaque(top, "api_message_id") == currentMessage?.id else {
                    throw NativeSubscriptionToolError.invalidIdentity
                }
            }
            return try receiveDisplay(top, frame: frame, required: ["event", "parent_tool_use_id"],
                                      optional: ["api_message_id", "thinking_display"])
        }
        // Reasoning deltas can arrive without an API message ID or a block.
        // They never enter the text, tool or receipt handlers.
        if protocolProfile.isCandidate, kind == "content_block_delta",
           let delta = try? Self.object(event, "delta"), let type = try? Self.string(delta, "type"),
           type == "thinking_delta" || type == "signature_delta" {
            var extras = ["event"]
            let hasMessageID = top[Self.key("api_message_id")] != nil
            if hasMessageID { extras.append("api_message_id") }
            if top[Self.key("thinking_display")] != nil { extras.append("thinking_display") }
            try requireSessionEnvelope(top, extra: extras)
            check = .streamInput
            guard protocolInputReady else { throw NativeSubscriptionToolError.invalidPhase }
            check = .streamEnvelope
            try requireInertMetadata(event, ["type", "index", "delta"])
            check = .streamMessage
            let messageID = hasMessageID ? try Self.opaque(top, "api_message_id") : nil
            check = .streamEventID
            try recordEvent(Self.opaque(top, "uuid"))
            check = .streamBudget
            try chargeOther(frame.count)
            appendStreamedThinking(delta, type: type, index: try? Self.integer(event, "index"), messageID: messageID)
            return []
        }

        var extras = kind == "message_start" && !protocolProfile.isCandidate ? ["event", "ttft_ms"] : ["event"]
        if protocolProfile.isCandidate {
            extras.append("api_message_id")
        }
        try requireSessionEnvelope(top, extra: extras, optional: ["thinking_display", "ttft_ms"])
        check = .streamInput
        guard protocolInputReady else { throw NativeSubscriptionToolError.invalidPhase }
        check = .streamEnvelope
        if !protocolProfile.isCandidate, kind == "message_start", try Self.integer(top, "ttft_ms") == nil {
            throw NativeSubscriptionToolError.invalidJSON
        }
        check = .streamMessage
        if protocolProfile.isCandidate {
            let expected: NativeSubscriptionOpaqueID
            if kind == "message_start" {
                expected = try Self.opaque(Self.object(event, "message"), "id")
            } else {
                guard let message = currentMessage else { throw NativeSubscriptionToolError.invalidPhase }
                expected = message.id
            }
            guard try Self.opaque(top, "api_message_id") == expected else {
                throw NativeSubscriptionToolError.invalidIdentity
            }
        }
        check = .streamEventID
        let eventID = try Self.opaque(top, "uuid")
        try recordEvent(eventID)
        var actions: [Action] = []
        check = .streamPayload
        switch kind {
        case "message_start":
            try requireInertMetadata(event, ["type", "message"])
            if let old = currentMessage {
                guard old.stopped else { throw NativeSubscriptionToolError.invalidPhase }
                if old.stopReason == "max_tokens" {
                    guard old.toolCount == 0, old.allNonToolMirrorsSeen, recoveryCount < 3,
                          !protocolProfile.isCandidate || old.recoveryNoticeSeen else {
                        throw NativeSubscriptionToolError.invalidPhase
                    }
                    recoveryCount += 1
                } else if !protocolProfile.isCandidate, old.stopReason != "tool_use" { throw NativeSubscriptionToolError.invalidPhase }
            }
            let raw = try Self.object(event, "message")
            let core = try requireWithMetadata(raw, ["id", "type", "role", "content", "model", "stop_reason", "stop_sequence", "usage"],
                                         optional: ["context_management", "container", "diagnostics", "stop_details"])
            let object = try Self.jsonObject(core)
            let id = try Self.opaque(raw, "id")
            guard !completedMessages.contains(id), object["type"] as? String == "message",
                  object["role"] as? String == "assistant", (object["content"] as? [Any])?.isEmpty == true,
                  protocolProfile.isCandidate || (object["stop_reason"] is NSNull && object["stop_sequence"] is NSNull) else {
                throw NativeSubscriptionToolError.invalidJSON
            }
            currentMessage = Message(id: id)
        case "content_block_start":
            try requireInertMetadata(event, ["type", "index", "content_block"])
            check = .streamActiveBlock
            guard var message = currentMessage, !message.stopped, message.activeBlock == nil,
                  let index = try Self.integer(event, "index"), index == message.nextIndex else {
                throw NativeSubscriptionToolError.invalidPhase
            }
            check = .streamPayload
            let block = try Self.object(event, "content_block")
            let blockType = try Self.string(block, "type")
            if blockType == "tool_use" {
                try requireDirectToolBlock(block)
                guard try Self.object(block, "input").isEmpty else {
                    throw NativeSubscriptionToolError.unsupported
                }
                let id = try Self.opaque(block, "id")
                let wireName = try Self.string(block, "name")
                guard wireName.hasPrefix("mcp__fusion__") else { throw NativeSubscriptionToolError.unsupported }
                let name = String(wireName.dropFirst("mcp__fusion__".count))
                guard toolMessages[id] == nil, rejectedTools[id] == nil else { throw NativeSubscriptionToolError.replay }
                guard toolMessages.count + rejectedTools.count < limits.maximumCalls else { throw NativeSubscriptionToolError.limit }
                if protocolProfile.isCandidate, !catalog.names.contains(name) {
                    rejectedTools[id] = (message: message.id, name: name)
                } else {
                    try catalog.validate(name)
                    toolMessages[id] = message.id
                }
                streamedToolNames[id] = name
                message.activeBlock = .tool(id: id, name: name, arguments: Data())
                message.toolCount += 1
            } else if blockType == "text" {
                try requireInertMetadata(block, ["type", "text"])
                let initial = Data(try Self.string(block, "text").utf8)
                guard initial.count <= 16_384 - visibleText.count else { throw NativeSubscriptionToolError.limit }
                visibleText.append(initial)
                message.activeBlock = .text(initial)
                message.nonToolBlocks[index] = .text(initial)
                if !initial.isEmpty { emitText(String(decoding: initial, as: UTF8.self), into: &actions) }
            } else if blockType == "thinking" {
                try requireInertMetadata(block, ["type", "thinking", "signature"])
                let text = Data(try Self.string(block, "thinking").utf8)
                let signature = Data(try Self.string(block, "signature").utf8)
                message.activeBlock = .thinking(text: text, signature: signature)
                message.nonToolBlocks[index] = .thinking(text: text, signature: signature)
            } else if blockType == "redacted_thinking" {
                try requireInertMetadata(block, ["type", "data"])
                let data = Data(try Self.string(block, "data").utf8)
                guard !data.isEmpty else { throw NativeSubscriptionToolError.invalidResult }
                message.activeBlock = .redactedThinking(data)
                message.nonToolBlocks[index] = .redactedThinking(data)
            } else {
                throw NativeSubscriptionToolError.unsupported
            }
            message.activeIndex = index; message.nextIndex += 1; currentMessage = message
        case "content_block_delta":
            try requireInertMetadata(event, ["type", "index", "delta"])
            check = .streamActiveBlock
            guard var message = currentMessage, !message.stopped,
                  let index = try Self.integer(event, "index"), index == message.activeIndex,
                  let active = message.activeBlock, !message.mirroredNonToolBlocks.contains(index) else { throw NativeSubscriptionToolError.invalidPhase }
            check = .streamPayload
            let delta = try Self.object(event, "delta")
            switch active {
            case .tool(let id, let name, var arguments):
                try require(delta, ["type", "partial_json"])
                guard try Self.string(delta, "type") == "input_json_delta" else { throw NativeSubscriptionToolError.unsupported }
                let piece = Data(try Self.string(delta, "partial_json").utf8)
                check = .streamBudget
                guard streamedArgumentBytes + piece.count <= limits.maximumArgumentBytesPerSource else {
                    throw NativeSubscriptionToolError.limit
                }
                streamedArgumentBytes += piece.count; arguments.append(piece)
                message.activeBlock = .tool(id: id, name: name, arguments: arguments)
                try chargeOther(max(0, frame.count - piece.count))
            case .text(var blockText):
                try requireInertMetadata(delta, ["type", "text"])
                guard try Self.string(delta, "type") == "text_delta" else { throw NativeSubscriptionToolError.unsupported }
                let text = try Self.string(delta, "text")
                check = .streamBudget
                guard text.utf8.count <= 16_384 - visibleText.count else { throw NativeSubscriptionToolError.limit }
                visibleText.append(contentsOf: text.utf8)
                blockText.append(contentsOf: text.utf8)
                message.activeBlock = .text(blockText)
                message.nonToolBlocks[index] = .text(blockText)
                if !text.isEmpty { emitText(text, into: &actions) }
                try chargeOther(max(0, frame.count - text.utf8.count))
            case .redactedThinking:
                throw NativeSubscriptionToolError.unsupported
            case .thinking(var text, var signature):
                let kind = try Self.string(delta, "type")
                if kind == "thinking_delta" {
                    var fields = delta
                    let countKey = Self.key("estimated_tokens")
                    let count = fields.removeValue(forKey: countKey)
                    try requireInertMetadata(fields, ["type", "thinking"])
                    guard signature.isEmpty else { throw NativeSubscriptionToolError.invalidPhase }
                    if let count {
                        // The strict JSON parser has already validated the number syntax.
                        guard !count.isEmpty, count.allSatisfy({ (48...57).contains($0) }) else {
                            throw NativeSubscriptionToolError.invalidJSON
                        }
                        ignoredMetadata.observe([countKey: count])
                    }
                    text.append(contentsOf: try Self.string(fields, "thinking").utf8)
                } else if kind == "signature_delta" {
                    try requireInertMetadata(delta, ["type", "signature"])
                    signature.append(contentsOf: try Self.string(delta, "signature").utf8)
                } else { throw NativeSubscriptionToolError.unsupported }
                // Opaque vendor reasoning is protocol data, never a UI delta or
                // tool argument. Charge its entire wire size to residual output.
                check = .streamBudget
                try chargeOther(frame.count)
                message.activeBlock = .thinking(text: text, signature: signature)
                message.nonToolBlocks[index] = .thinking(text: text, signature: signature)
            }
            currentMessage = message
            return actions
        case "content_block_stop":
            try requireInertMetadata(event, ["type", "index"])
            check = .streamActiveBlock
            guard var message = currentMessage, let active = message.activeBlock,
                  try Self.integer(event, "index") == message.activeIndex else {
                throw NativeSubscriptionToolError.invalidPhase
            }
            check = .streamPayload
            if case .tool(let id, let name, let arguments) = active {
                if rejectedTools[id] == nil, try acceptsArguments(arguments, tool: id, name: name, message: message.id) {
                    try ledger.recordStream(message: message.id, index: message.activeIndex!, toolUse: id,
                                            name: name, arguments: arguments)
                }
                validatedToolStreams.insert(id)
                if (validatedToolMirrors.contains(id) || rejectedTools[id] != nil),
                   let pending = pendingCallbacks.removeValue(forKey: id) {
                    pendingCallbackBytes -= pending.frame.count
                    try recordCallback(pending, message: message.id)
                }
            }
            message.activeBlock = nil; message.activeIndex = nil; currentMessage = message
        case "message_delta":
            _ = try requireWithMetadata(event, ["type", "delta", "usage"], optional: ["context_management"])
            guard var message = currentMessage, message.activeBlock == nil, !message.messageDeltaSeen else {
                throw NativeSubscriptionToolError.invalidPhase
            }
            let delta = try Self.object(event, "delta")
            _ = try requireWithMetadata(delta, ["stop_reason", "stop_sequence"],
                                         optional: ["container", "diagnostics", "stop_details"])
            if !protocolProfile.isCandidate, try !Self.isNull(delta, "stop_sequence") { throw NativeSubscriptionToolError.unsupported }
            let reason = protocolProfile.isCandidate ? ((try? Self.string(delta, "stop_reason")) ?? "unknown") : try Self.string(delta, "stop_reason")
            guard protocolProfile.isCandidate || (message.toolCount > 0 ? reason == "tool_use" : ["end_turn", "max_tokens"].contains(reason)) else {
                throw NativeSubscriptionToolError.invalidResult
            }
            message.stopReason = reason; message.messageDeltaSeen = true; currentMessage = message
        case "message_stop":
            try requireInertMetadata(event, ["type"])
            guard var message = currentMessage, message.activeBlock == nil,
                  message.messageDeltaSeen, !message.stopped,
                  (protocolProfile.isCandidate || message.allNonToolMirrorsSeen) else {
                throw NativeSubscriptionToolError.invalidPhase
            }
            message.stopped = true; currentMessage = message; completedMessages.insert(message.id)
            if toolMessages.values.contains(message.id) { try ledger.recordMessageStopped(message.id) }
        default:
            throw NativeSubscriptionToolError.unsupported
        }
        check = .streamBudget
        try chargeOther(frame.count)
        check = .streamPayload
        actions += try advance()
        return actions
    }

    private mutating func appendStreamedThinking(_ delta: [Data: Data], type: String, index: Int?,
                                                 messageID: NativeSubscriptionOpaqueID?) {
        guard let index, var message = currentMessage, messageID == nil || message.id == messageID, !message.stopped,
              message.activeIndex == index, !message.mirroredNonToolBlocks.contains(index),
              case .thinking(var text, var signature) = message.activeBlock else { return }
        if type == "thinking_delta" {
            guard let piece = try? Self.string(delta, "thinking") else { return }
            text.append(contentsOf: piece.utf8)
        } else {
            guard let piece = try? Self.string(delta, "signature") else { return }
            signature.append(contentsOf: piece.utf8)
        }
        // Keep opaque bytes for the exact assistant mirror. Do not publish a delta.
        message.activeBlock = .thinking(text: text, signature: signature)
        message.nonToolBlocks[index] = .thinking(text: text, signature: signature)
        currentMessage = message
    }

    private mutating func receiveAssistant(_ top: [Data: Data], frame: Data) throws -> [Action] {
        if protocolProfile.isCandidate, top[Self.key("error")] != nil {
            throw try apiErrorFailure(top, frame: frame)
        }
        let message = try Self.object(top, "message")
        let content = try Self.singletonArrayElement(message[Self.key("content")] ?? Data())
        let kind = try Self.string(content, "type")
        var extras = ["message"]
        if protocolProfile.isCandidate {
            if kind == "tool_use" { extras.append("tool_use_meta") }
            // Pinned SDKAssistantMessage metadata, not a native/control identity.
            // Validate only its declared string type; existing frame/turn budgets
            // still charge its bytes. Never retain or render the vendor value.
            if let raw = top[Self.key("request_id")] {
                extras.append("request_id")
                ignoredMetadata.observe([Self.key("request_id"): raw])
            }
        }
        try requireSessionEnvelope(top, extra: extras, optional: ["timestamp", "thinking_duration_ms", "thinking_display"])
        guard protocolInputReady, var state = currentMessage, !state.stopped else {
            throw NativeSubscriptionToolError.invalidPhase
        }
        try recordEvent(try Self.opaque(top, "uuid"))
        if protocolProfile.isCandidate { try validateCandidateAssistantToolIdentity(top, content: content) }
        _ = try requireWithMetadata(message, ["id", "type", "role", "content", "model", "stop_reason", "stop_sequence", "usage", "context_management"],
                                     optional: ["container", "diagnostics", "stop_details"])
        if !protocolProfile.isCandidate, try !Self.isNull(message, "context_management") { _ = try Self.object(message, "context_management") }
        guard try Self.opaque(message, "id") == state.id,
              try Self.string(message, "type") == "message",
              try Self.string(message, "role") == "assistant" else {
            throw NativeSubscriptionToolError.invalidIdentity
        }
        if kind == "tool_use" {
            try requireDirectToolBlock(content)
            guard state.toolCount > 0 else { throw NativeSubscriptionToolError.invalidPhase }
            let id = try Self.opaque(content, "id")
            guard toolMessages[id] == state.id || rejectedTools[id]?.message == state.id else { throw NativeSubscriptionToolError.invalidIdentity }
            let wireName = try Self.string(content, "name")
            guard wireName.hasPrefix("mcp__fusion__") else { throw NativeSubscriptionToolError.unsupported }
            let name = String(wireName.dropFirst("mcp__fusion__".count))
            guard streamedToolNames[id] == name else { throw NativeSubscriptionToolError.invalidIdentity }
            let arguments = content[Self.key("input")]!
            guard mirrorArgumentBytes + arguments.count <= limits.maximumArgumentBytesPerSource else {
                throw NativeSubscriptionToolError.limit
            }
            mirrorArgumentBytes += arguments.count
            if let rejected = rejectedTools[id] {
                guard rejected.name == name else { throw NativeSubscriptionToolError.invalidIdentity }
            } else if try acceptsArguments(arguments, tool: id, name: name, message: state.id) {
                try ledger.recordMirror(message: state.id, toolUse: id, name: name, arguments: arguments)
            }
            validatedToolMirrors.insert(id)
            if (validatedToolStreams.contains(id) || rejectedTools[id] != nil),
               let pending = pendingCallbacks.removeValue(forKey: id) {
                pendingCallbackBytes -= pending.frame.count
                try recordCallback(pending, message: state.id)
            }
            try chargeOther(max(0, frame.count - arguments.count))
        } else if kind == "text" {
            try requireInertMetadata(content, ["type", "text"])
            guard let index = state.nonToolBlocks.keys.sorted().first(where: { !state.mirroredNonToolBlocks.contains($0) }),
                  state.activeIndex == index,
                  case .text(let expected) = state.nonToolBlocks[index],
                  Data(try Self.string(content, "text").utf8) == expected else {
                throw NativeSubscriptionToolError.invalidResult
            }
            state.mirroredNonToolBlocks.insert(index); currentMessage = state
            try chargeOther(max(0, frame.count - expected.count))
        } else if kind == "thinking" {
            try requireInertMetadata(content, ["type", "thinking", "signature"])
            guard let index = state.nonToolBlocks.keys.sorted().first(where: { !state.mirroredNonToolBlocks.contains($0) }),
                  state.activeIndex == index,
                  case .thinking(let expectedText, let expectedSignature) = state.nonToolBlocks[index],
                  !expectedSignature.isEmpty,
                  Data(try Self.string(content, "thinking").utf8) == expectedText,
                  Data(try Self.string(content, "signature").utf8) == expectedSignature else {
                throw NativeSubscriptionToolError.invalidResult
            }
            state.mirroredNonToolBlocks.insert(index); currentMessage = state
            try chargeOther(frame.count)
        } else if kind == "redacted_thinking" {
            try requireInertMetadata(content, ["type", "data"])
            guard let index = state.nonToolBlocks.keys.sorted().first(where: { !state.mirroredNonToolBlocks.contains($0) }),
                  state.activeIndex == index,
                  case .redactedThinking(let expected) = state.nonToolBlocks[index],
                  Data(try Self.string(content, "data").utf8) == expected else {
                throw NativeSubscriptionToolError.invalidResult
            }
            state.mirroredNonToolBlocks.insert(index); currentMessage = state
            try chargeOther(frame.count)
        } else {
            throw NativeSubscriptionToolError.unsupported
        }
        return try advance()
    }

    /// A synthetic API failure has no mirror, output or tool authority.
    private mutating func apiErrorFailure(_ top: [Data: Data], frame: Data) throws -> NativeRuntimeError {
        var extras = ["message", "error", "is_api_error_message", "api_error_status", "api_error_origin"]
        if top[Self.key("request_id")] != nil {
            _ = try Self.string(top, "request_id")
            extras.append("request_id")
        }
        try requireSessionEnvelope(top, extra: extras, optional: ["timestamp"])
        guard protocolInputReady else { throw NativeSubscriptionToolError.invalidPhase }
        let event = try Self.opaque(top, "uuid")
        guard let eventUUID = UUID(uuidString: event.string),
              !eventUUIDs.contains(where: { UUID(uuidString: $0.string) == eventUUID }) else {
            throw NativeSubscriptionToolError.replay
        }
        let origin = try Self.string(top, "api_error_origin")
        guard try Self.boolean(top, "is_api_error_message"),
              let status = try Self.integer(top, "api_error_status"), (400...599).contains(status),
              (1...256).contains(origin.utf8.count),
              !origin.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw NativeSubscriptionToolError.invalidJSON
        }
        let message = try Self.object(top, "message")
        try require(message, ["id", "type", "role", "content", "model", "stop_reason", "stop_sequence",
                                   "usage", "context_management", "container", "diagnostics", "stop_details"])
        let id = try Self.opaque(message, "id")
        guard let messageUUID = UUID(uuidString: id.string),
              currentMessage.map({ UUID(uuidString: $0.id.string) != messageUUID }) ?? true,
              !completedMessages.contains(where: { UUID(uuidString: $0.string) == messageUUID }),
              try Self.string(message, "type") == "message",
              try Self.string(message, "role") == "assistant",
              try Self.string(message, "model") == "<synthetic>",
              try Self.string(message, "stop_reason") == "stop_sequence",
              try Self.string(message, "stop_sequence").isEmpty else {
            throw NativeSubscriptionToolError.invalidIdentity
        }
        for name in ["context_management", "container", "diagnostics", "stop_details"] {
            guard try Self.isNull(message, name) else { throw NativeSubscriptionToolError.invalidJSON }
        }
        let rawContent = message[Self.key("content")]!
        guard rawContent.first == 91 else { throw NativeSubscriptionToolError.invalidJSON }
        let content = try Self.singletonArrayElement(rawContent)
        try require(content, ["type", "text"])
        guard try Self.string(content, "type") == "text", try !Self.string(content, "text").isEmpty else {
            throw NativeSubscriptionToolError.invalidJSON
        }
        let usage = try Self.object(message, "usage")
        let zeroFields = ["input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]
        let nullFields = ["output_tokens_details", "service_tier", "inference_geo", "iterations", "speed", "fallback_credit"]
        try require(usage, zeroFields + nullFields + ["server_tool_use", "cache_creation"])
        for name in zeroFields {
            guard try Self.integer(usage, name) == 0 else { throw NativeSubscriptionToolError.invalidJSON }
        }
        for name in nullFields {
            guard try Self.isNull(usage, name) else { throw NativeSubscriptionToolError.invalidJSON }
        }
        for (name, keys) in [("server_tool_use", ["web_search_requests", "web_fetch_requests"]),
                             ("cache_creation", ["ephemeral_1h_input_tokens", "ephemeral_5m_input_tokens"])] {
            let fields = try Self.object(usage, name)
            try require(fields, keys)
            for key in keys {
                guard try Self.integer(fields, key) == 0 else { throw NativeSubscriptionToolError.invalidJSON }
            }
        }
        let code: String
        switch try Self.string(top, "error") {
        case "authentication_failed", "oauth_org_not_allowed", "account_on_hold":
            code = "claude-workspace-account-rejected"
        case "rate_limit": code = "claude-workspace-rate-limited"
        case "billing_error", "overloaded", "invalid_request", "model_not_found", "server_error",
             "max_output_tokens", "cloud_credential_error", "unknown": code = "claude-workspace-provider-error"
        default: throw NativeSubscriptionToolError.unsupported
        }
        try recordEvent(event)
        try chargeOther(frame.count)
        return .runtimeFailure(code: code, message: "")
    }

    // MARK: - Echo and terminal

    private mutating func receiveToolProgress(_ top: [Data: Data], frame: Data) throws -> [Action] {
        guard protocolProfile.isCandidate, handshakeAccepted else { throw NativeSubscriptionToolError.invalidPhase }
        try requireInertMetadata(top, ["type", "tool_use_id", "tool_name", "parent_tool_use_id",
                                      "heartbeat", "session_id", "uuid"], optional: ["elapsed_time_seconds"])
        try requireSession(top)
        let parent = try Self.opaque(top, "parent_tool_use_id"), heartbeat = try Self.opaque(top, "tool_use_id")
        let name = try Self.string(top, "tool_name")
        guard try Self.boolean(top, "heartbeat"), name.hasPrefix("mcp__fusion__"), heartbeat != parent else {
            throw NativeSubscriptionToolError.invalidResult
        }
        try ledger.requirePendingCall(toolUse: parent, name: String(name.dropFirst("mcp__fusion__".count)))
        try recordEvent(try Self.opaque(top, "uuid"))
        guard heartbeatIDs.insert(heartbeat).inserted else { throw NativeSubscriptionToolError.replay }
        try chargeOther(frame.count)
        return []
    }

    private mutating func receiveRecoveryNotice(_ top: [Data: Data], frame: Data) throws -> [Action] {
        guard protocolProfile.isCandidate, handshakeAccepted,
              var message = currentMessage, message.stopped, message.stopReason == "max_tokens",
              message.toolCount == 0, message.allNonToolMirrorsSeen, !message.recoveryNoticeSeen,
              recoveryCount < 3 else { throw NativeSubscriptionToolError.invalidPhase }
        try requireSessionEnvelope(top, extra: ["message", "timestamp", "isSynthetic"])
        let timestamp = try Self.string(top, "timestamp")
        guard try Self.boolean(top, "isSynthetic"), (1...256).contains(timestamp.utf8.count),
              !timestamp.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw NativeSubscriptionToolError.invalidJSON
        }
        let body = try Self.object(top, "message")
        try require(body, ["role", "content"])
        let content = try Self.singletonArrayElement(body[Self.key("content")] ?? Data())
        try require(content, ["type", "text"])
        let expected = "Output token limit hit. Resume directly — no apology, no recap of what you were doing. Pick up mid-thought if that is where the cut happened. Break remaining work into smaller pieces."
        guard try Self.string(body, "role") == "user", try Self.string(content, "type") == "text",
              try Data(Self.string(content, "text").utf8) == Data(expected.utf8) else {
            throw NativeSubscriptionToolError.invalidResult
        }
        try recordEvent(try Self.opaque(top, "uuid"))
        try chargeOther(frame.count)
        message.recoveryNoticeSeen = true; currentMessage = message
        return []
    }

    private mutating func receiveEcho(_ frame: Data, fields: [Data: Data]) throws -> [Action] {
        if protocolProfile.isCandidate,
           let message = try? Self.object(fields, "message"),
           let content = try? Self.singletonArrayElement(message[Self.key("content")] ?? Data()),
           let tool = try? Self.opaque(content, "tool_use_id"), refusedToolCallbacks.contains(tool) {
            try requireSessionEnvelope(fields, extra: ["message"])
            guard try Self.string(message, "role") == "user", try Self.string(content, "type") == "tool_result" else {
                throw NativeSubscriptionToolError.invalidIdentity
            }
            try recordEvent(try Self.opaque(fields, "uuid"))
            try chargeOther(frame.count)
            return []
        }
        guard handshakeAccepted, let session = vendorSessionID,
              let reservation = activeReservation, let reply = activeReply, activeWrite != nil,
              !activeEchoSeen else { throw NativeSubscriptionToolError.invalidPhase }
        let verified = try NativeClaudeWorkspaceEcho.decode(frame, sessionID: session,
            expectedScope: .claude(session: runID), reply: reply, protocolProfile: protocolProfile)
        guard verified.identity == reservation.call.identity else { throw NativeSubscriptionToolError.invalidIdentity }
        try recordEvent(verified.eventUUID)
        try ledger.recordEcho(toolUse: verified.identity.call, blocks: reply.projection.textBlocks,
                              nativeSuccess: reply.projection.nativeSuccess)
        activeEchoSeen = true
        if activeWriteSucceeded { clearCompletedCall() }
        // Echo payloads are charged by the immutable projection budgets; only its
        // bounded envelope belongs to this parser's residual-output ledger.
        let projectedWire: Int
        if reply.projection.nativeSuccess {
            projectedWire = reply.projection.textBlocks.reduce(0) {
                $0 + 2 * Self.minimumEncodedStringContents($1)
            }
        } else {
            guard reply.projection.textBlocks.count == 1 else { throw NativeSubscriptionToolError.invalidResult }
            let native = reply.projection.textBlocks[0]
            projectedWire = Self.minimumEncodedStringContents(native) +
                Self.minimumEncodedStringContents("Error: " + native)
        }
        try chargeOther(max(0, frame.count - min(frame.count, projectedWire)))
        return try advance()
    }

    private mutating func receiveResult(_ top: [Data: Data], frame: Data) throws -> [Action] {
        let required = ["type", "subtype", "is_error", "session_id", "uuid"]
        if protocolProfile.isCandidate { try requireInertMetadata(top, required) }
        else {
            try require(top, ["type", "subtype", "is_error", "api_error_status", "num_turns", "result", "stop_reason",
                "session_id", "modelUsage", "permission_denials", "terminal_reason", "fast_mode_state", "uuid",
                "duration_ms", "duration_api_ms", "total_cost_usd", "usage"])
        }
        try requireSession(top)
        let locallyPendingWrite = activeReservation != nil && activeWrite != nil && activeEchoSeen &&
            completedCallCount + 1 == toolMessages.count
        guard handshakeAccepted, (ledger.isSettled || locallyPendingWrite), pendingCallbacks.isEmpty,
              let message = currentMessage, message.stopped, protocolProfile.isCandidate || message.toolCount == 0,
              protocolProfile.isCandidate || (message.stopReason == "end_turn" && message.allNonToolMirrorsSeen),
              try Self.string(top, "subtype") == "success",
              try Self.boolean(top, "is_error") == false, !visibleText.isEmpty else {
            throw NativeSubscriptionToolError.invalidResult
        }
        if !protocolProfile.isCandidate {
            guard try Self.isNull(top, "api_error_status"),
                  try Self.string(top, "stop_reason") == "end_turn",
                  try Self.string(top, "terminal_reason") == "completed",
                  (try Self.jsonArray(top, "permission_denials")).isEmpty,
                  case .text(let lastBlock) = message.nonToolBlocks[message.nextIndex - 1],
                  Data(try Self.string(top, "result").utf8) == lastBlock else {
                throw NativeSubscriptionToolError.invalidResult
            }
        }
        try recordEvent(try Self.opaque(top, "uuid"))
        let model = try protocolProfile.isCandidate ? (verifiedModel ?? selectedModel) : terminalModel(top)
        // Only locally streamed, mirrored text is published; result metadata cannot replace it.
        let candidate = TerminalCandidate(text: String(decoding: visibleText, as: UTF8.self), model: model, sessionID: vendorSessionID!)
        terminalCandidate = candidate
        try chargeOther(frame.count)
        return [.terminalCandidate(candidate)]
    }

    private mutating func validateCandidateAssistantToolIdentity(_ top: [Data: Data], content: [Data: Data]) throws {
        guard try Self.string(content, "type") == "tool_use" else { return }
        let metadata = try Self.singletonArrayElement(top[Self.key("tool_use_meta")] ?? Data())
        try requireInertMetadata(metadata, ["id", "tool_name"], optional: ["display_name", "server_display_name"])
        let toolName = try Self.string(metadata, "tool_name")
        guard try Self.opaque(metadata, "id") == Self.opaque(content, "id"),
              try Self.string(content, "name").utf8.elementsEqual("mcp__fusion__\(toolName)".utf8) else {
            throw NativeSubscriptionToolError.invalidIdentity
        }
        if rejectedTools[try Self.opaque(content, "id")] == nil { try catalog.validate(toolName) }
    }

    // MARK: - State advancement

    private mutating func advance() throws -> [Action] {
        var actions = pendingRefusals
        pendingRefusals.removeAll(keepingCapacity: false)
        let succeeded = Set(setupWrites.values.filter { $0.phase == .succeeded }.map(\.kind))
        if !acceptedEmitted, initializeAcknowledged, mcpInitializeSeen, mcpInitializedSeen, toolsListSeen,
           systemInitialized, Set<SetupKind>([.mcpInitialize, .mcpInitialized, .toolsList, .userInput]).isSubset(of: succeeded) {
            handshakeAccepted = true; acceptedEmitted = true; actions.append(.accepted)
            actions += pendingTextDeltas.map(Action.textDelta)
            pendingTextDeltas.removeAll(keepingCapacity: false)
        }
        if handshakeAccepted, activeReservation == nil, let reservation = try ledger.reserveNext() {
            activeReservation = reservation
            activeWriteSucceeded = false; activeEchoSeen = false
            actions.append(.nativeCall(reservation))
        }
        return actions
    }

    private mutating func clearCompletedCall() {
        completedCallCount += 1
        activeReservation = nil; activeReply = nil; activeWrite = nil
        activeWriteSucceeded = false; activeEchoSeen = false
    }

    private mutating func issueSetup(_ kind: SetupKind) throws -> SetupWriteToken {
        guard setupKinds.insert(kind).inserted, setupWrites.count < 4 else {
            throw NativeSubscriptionToolError.replay
        }
        let token = SetupWriteToken(runID: runID, id: UUID())
        setupWrites[token] = SetupWrite(kind: kind, phase: .issued)
        return token
    }

    private mutating func refusalToken(outer: NativeSubscriptionOpaqueID) throws -> SetupWriteToken {
        guard handshakeAccepted, refusalCount < limits.maximumCalls else { throw NativeSubscriptionToolError.limit }
        refusalCount += 1
        let token = SetupWriteToken(runID: runID, id: UUID())
        setupWrites[token] = SetupWrite(kind: .refusal(outer), phase: .issued)
        return token
    }

    private mutating func refuseControl(outer: NativeSubscriptionOpaqueID, permission: Bool = false, method: String? = nil) throws -> [Action] {
        let response: [String: Any] = permission
            ? ["subtype": "success", "request_id": outer.string,
               "response": ["behavior": "deny", "message": "Fusion did not authorize this request."]]
            : ["subtype": "error", "request_id": outer.string, "error": "Unsupported Fusion control request."]
        var bytes = try JSONSerialization.data(withJSONObject: ["type": "control_response", "response": response], options: [.sortedKeys])
        bytes.append(10)
        NativeCLIDisplayDiagnostics.shared.recordRefusal(vendor: .claude, check: .approval, kind: .request, method: method)
        return [.sendControl(try refusalToken(outer: outer), PreparedControlFrame(bytes))]
    }

    private mutating func refuseTool(outer: NativeSubscriptionOpaqueID, rpc: NativeSubscriptionRPCID) throws -> [Action] {
        let reply = try prepareControl(outer: outer, body: ["jsonrpc": "2.0", "id": Self.wire(rpc),
            "result": ["isError": true, "content": [["type": "text", "text": "Fusion refused this tool or its arguments."]]]])
        NativeCLIDisplayDiagnostics.shared.recordRefusal(vendor: .claude, check: .tool, kind: .request, method: "tools/call")
        return [.sendControl(try refusalToken(outer: outer), reply)]
    }

    private mutating func acceptsArguments(_ arguments: Data, tool: NativeSubscriptionOpaqueID,
                                           name: String, message: NativeSubscriptionOpaqueID) throws -> Bool {
        do {
            _ = try NativeClaudeWorkspaceToolSpecifications.argumentKey(arguments, tool: name,
                allowAbsolutePaths: catalog.allowsAbsolutePaths(for: name))
            return true
        } catch NativeSubscriptionToolError.invalidJSON where protocolProfile.isCandidate {
            try ledger.discardUnreserved(tool)
            toolMessages.removeValue(forKey: tool)
            rejectedTools[tool] = (message: message, name: name)
            return false
        }
    }

    private mutating func recordCallback(_ pending: PendingCallback, message: NativeSubscriptionOpaqueID) throws {
        guard streamedToolNames[pending.toolUse] == pending.name else { throw NativeSubscriptionToolError.invalidIdentity }
        let top = try NativeSubscriptionStrictJSON.objectFields(pending.frame)
        let request = try Self.object(top, "request")
        let rpc = try Self.object(request, "message")
        let params = try Self.object(rpc, "params")
        let arguments = params[Self.key("arguments")] ?? Data("null".utf8)
        let accepted = rejectedTools[pending.toolUse] == nil
            ? try acceptsArguments(arguments, tool: pending.toolUse, name: pending.name, message: message) : false
        if !accepted {
            guard refusedToolCallbacks.insert(pending.toolUse).inserted else { throw NativeSubscriptionToolError.replay }
            pendingRefusals += try refuseTool(outer: pending.outer, rpc: pending.rpc)
            return
        }
        let call = try NativeClaudeWorkspaceCall.decode(pending.frame, scope: .claude(session: runID),
            messageID: message, toolUseID: pending.toolUse, expectedNativeToolName: pending.name, catalog: catalog,
            protocolProfile: protocolProfile)
        try ledger.recordCallback(call)
    }

    private mutating func parsePendingCallback(
        _ frame: Data, message: [Data: Data], outer: NativeSubscriptionOpaqueID
    ) throws -> PendingCallback {
        try require(message, ["jsonrpc", "id", "method", "params"])
        let rpc = try Self.rpc(message, "id")
        guard !usedRPCs.contains(rpc) else { throw NativeSubscriptionToolError.replay }
        let params = try Self.object(message, "params")
        try require(params, protocolProfile.isCandidate ? ["name", "_meta"] : ["name", "arguments", "_meta"])
        let name = try Self.string(params, "name")
        try catalog.validate(name)
        let arguments = params[Self.key("arguments")] ?? Data("null".utf8)
        if !protocolProfile.isCandidate {
            _ = try NativeClaudeWorkspaceToolSpecifications.argumentKey(arguments, tool: name, allowAbsolutePaths: catalog.allowsAbsolutePaths(for: name))
        }
        let meta = try Self.object(params, "_meta")
        try require(meta, ["claudecode/toolUseId", "progressToken"])
        let toolUse = try Self.opaque(meta, "claudecode/toolUseId")
        guard try Self.rpc(meta, "progressToken") == rpc else { throw NativeSubscriptionToolError.invalidIdentity }
        return PendingCallback(frame: frame, name: name, toolUse: toolUse, rpc: rpc,
                               outer: outer, argumentBytes: arguments.count)
    }

    private mutating func claimRPC(_ id: NativeSubscriptionRPCID) throws {
        guard usedRPCs.insert(id).inserted else { throw NativeSubscriptionToolError.replay }
    }

    private mutating func recordEvent(_ id: NativeSubscriptionOpaqueID) throws {
        guard UUID(uuidString: id.string) != nil, eventUUIDs.count < 16_384,
              eventUUIDs.insert(id).inserted else { throw NativeSubscriptionToolError.replay }
    }

    private var protocolInputReady: Bool {
        initializeAcknowledged && mcpInitializeSeen && mcpInitializedSeen && toolsListSeen && systemInitialized
    }

    private mutating func emitText(_ value: String, into actions: inout [Action]) {
        if handshakeAccepted { actions.append(.textDelta(value)) }
        else { pendingTextDeltas.append(value) }
    }

    private mutating func chargeOther(_ bytes: Int) throws {
        guard bytes >= 0, otherOutputBytes <= limits.maximumOtherOutputBytes - bytes else {
            throw NativeSubscriptionToolError.limit
        }
        otherOutputBytes += bytes
    }

    private mutating func guarded<T>(allowTerminal: Bool = false, _ body: (inout Self) throws -> T) throws -> T {
        guard !failed, allowTerminal || terminalCandidate == nil else { throw NativeSubscriptionToolError.terminal }
        do { return try body(&self) }
        catch { reject(); throw error }
    }

    // MARK: - Fixed envelope helpers

    private func prepareControl(outer: NativeSubscriptionOpaqueID, body: [String: Any]) throws -> PreparedControlFrame {
        let object: [String: Any] = [
            "type": "control_response",
            "response": ["subtype": "success", "request_id": outer.string,
                         "response": ["mcp_response": body]]
        ]
        guard JSONSerialization.isValidJSONObject(object) else { throw NativeSubscriptionToolError.invalidJSON }
        var bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        bytes.append(10)
        guard bytes.count <= limits.maximumFrameBytesIncludingLF else { throw NativeSubscriptionToolError.limit }
        return PreparedControlFrame(bytes)
    }

    private mutating func requireSession(_ fields: [Data: Data]) throws {
        guard let session = vendorSessionID,
              try Self.opaque(fields, "session_id") == session else {
            throw NativeSubscriptionToolError.invalidIdentity
        }
    }

    private mutating func requireSessionEnvelope(_ fields: [Data: Data], extra: [String], optional: [String] = []) throws {
        try requireInertMetadata(fields, ["type", "session_id", "parent_tool_use_id", "uuid"] + extra, optional: optional)
        try requireSession(fields)
        guard try Self.isNull(fields, "parent_tool_use_id") else { throw NativeSubscriptionToolError.invalidIdentity }
    }

    private func terminalModel(_ top: [Data: Data]) throws -> String {
        let usage = try Self.object(top, "modelUsage")
        guard usage.count == 1, let raw = usage.keys.first,
              let model = String(data: raw, encoding: .utf8), !model.isEmpty else {
            throw NativeSubscriptionToolError.invalidResult
        }
        return model
    }

    private static func key(_ value: String) -> Data { Data(value.utf8) }
    private mutating func require(_ fields: [Data: Data], _ keys: [String]) throws {
        let required = Set(keys.map(Self.key))
        guard protocolProfile.isCandidate ? required.isSubset(of: Set(fields.keys)) : Set(fields.keys) == required else {
            throw NativeSubscriptionToolError.invalidJSON
        }
        if protocolProfile.isCandidate { ignoredMetadata.observe(fields.filter { !required.contains($0.key) }) }
    }
    private mutating func requireInertMetadata(_ fields: [Data: Data], _ keys: [String], optional: [String] = []) throws {
        guard protocolProfile.isCandidate else { return try require(fields, keys) }
        let required = Set(keys.map(Self.key))
        guard required.isSubset(of: Set(fields.keys)) else { throw NativeSubscriptionToolError.invalidJSON }
        let known = required.union(optional.map(Self.key))
        let extra = fields.filter { !known.contains($0.key) }
        try recordDisplayExtras(extra)
    }
    private mutating func recordDisplayExtras(_ extra: [Data: Data]) throws {
        // Unconsumed fields never enter a tool, permission or publication handler.
        ignoredMetadata.observe(extra)
    }
    /// Current API tool blocks identify direct invocation explicitly. Legacy
    /// blocks omit caller; server/code-execution callers are never admitted.
    private mutating func requireDirectToolBlock(_ fields: [Data: Data]) throws {
        var semanticFields = fields
        if let raw = semanticFields.removeValue(forKey: Self.key("caller")) {
            let caller = try NativeSubscriptionStrictJSON.objectFields(raw)
            try require(caller, ["type"])
            guard try Self.string(caller, "type") == "direct" else { throw NativeSubscriptionToolError.unsupported }
        }
        try require(semanticFields, ["type", "id", "name", "input"])
    }
    /// Only the four message metadata objects use this helper. Unknown fields
    /// remain charged to frame/turn budgets and never enter semantic decoding.
    private mutating func requireWithMetadata(_ fields: [Data: Data], _ keys: [String], optional: [String]) throws -> [Data: Data] {
        let informational: Set<String> = ["usage", "stop_reason", "stop_sequence", "model", "context_management"]
        let required = Set(keys.filter { !protocolProfile.isCandidate || !informational.contains($0) }.map(Self.key))
        guard required.isSubset(of: Set(fields.keys)) else { throw NativeSubscriptionToolError.invalidJSON }
        var metadata = fields.filter { !required.contains($0.key) }
        for name in optional {
            guard let value = metadata.removeValue(forKey: Self.key(name)) else { continue }
            if protocolProfile.isCandidate { ignoredMetadata.observe([Self.key(name): value]) }
            if !protocolProfile.isCandidate, value != Data("null".utf8) {
                _ = try NativeSubscriptionStrictJSON.objectFields(value)
            }
        }
        if protocolProfile.isCandidate { try recordDisplayExtras(metadata) }
        else { ignoredMetadata.observe(metadata) }
        return fields.filter { required.contains($0.key) }
    }
    private static func object(_ fields: [Data: Data], _ name: String) throws -> [Data: Data] {
        guard let value = fields[key(name)] else { throw NativeSubscriptionToolError.invalidJSON }
        return try NativeSubscriptionStrictJSON.objectFields(value)
    }
    private static func string(_ fields: [Data: Data], _ name: String) throws -> String {
        guard let value = fields[key(name)] else { throw NativeSubscriptionToolError.invalidJSON }
        do { return try JSONDecoder().decode(String.self, from: value) }
        catch { throw NativeSubscriptionToolError.invalidJSON }
    }
    private static func opaque(_ fields: [Data: Data], _ name: String) throws -> NativeSubscriptionOpaqueID {
        try .init(string(fields, name))
    }
    private static func rpc(_ fields: [Data: Data], _ name: String) throws -> NativeSubscriptionRPCID {
        guard let value = fields[key(name)] else { throw NativeSubscriptionToolError.invalidJSON }
        if value.first == 34 { return .string(try .init(JSONDecoder().decode(String.self, from: value))) }
        guard let text = String(data: value, encoding: .utf8), let number = Int64(text) else {
            throw NativeSubscriptionToolError.invalidIdentity
        }
        return .integer(number)
    }
    private static func integer(_ fields: [Data: Data], _ name: String) throws -> Int? {
        guard let value = fields[key(name)], let text = String(data: value, encoding: .utf8),
              let integer = Int(text), Data(String(integer).utf8) == value else { return nil }
        return integer
    }
    private static func boolean(_ fields: [Data: Data], _ name: String) throws -> Bool {
        guard let value = fields[key(name)] else { throw NativeSubscriptionToolError.invalidJSON }
        if value == Data("true".utf8) { return true }
        if value == Data("false".utf8) { return false }
        throw NativeSubscriptionToolError.invalidJSON
    }
    private static func isNull(_ fields: [Data: Data], _ name: String) throws -> Bool {
        guard let value = fields[key(name)] else { throw NativeSubscriptionToolError.invalidJSON }
        return value == Data("null".utf8)
    }
    private static func jsonObject(_ fields: [Data: Data]) throws -> [String: Any] {
        var result: [String: Any] = [:]
        for (key, value) in fields {
            guard let name = String(data: key, encoding: .utf8) else { throw NativeSubscriptionToolError.invalidJSON }
            result[name] = try JSONSerialization.jsonObject(with: value, options: [.fragmentsAllowed])
        }
        return result
    }
    private static func jsonArray(_ fields: [Data: Data], _ name: String) throws -> [Any] {
        guard let value = fields[key(name)], let array = try JSONSerialization.jsonObject(with: value) as? [Any] else {
            throw NativeSubscriptionToolError.invalidJSON
        }
        return array
    }
    private static func singletonArrayElement(_ data: Data) throws -> [Data: Data] {
        guard let array = try JSONSerialization.jsonObject(with: data) as? [Any], array.count == 1 else {
            throw NativeSubscriptionToolError.invalidJSON
        }
        var bytes = data
        while bytes.first.map({ [9, 10, 13, 32].contains($0) }) == true { bytes.removeFirst() }
        while bytes.last.map({ [9, 10, 13, 32].contains($0) }) == true { bytes.removeLast() }
        guard bytes.first == 91, bytes.last == 93 else { throw NativeSubscriptionToolError.invalidJSON }
        bytes.removeFirst(); bytes.removeLast()
        while bytes.first.map({ [9, 10, 13, 32].contains($0) }) == true { bytes.removeFirst() }
        while bytes.last.map({ [9, 10, 13, 32].contains($0) }) == true { bytes.removeLast() }
        return try NativeSubscriptionStrictJSON.objectFields(bytes)
    }
    private static func wire(_ id: NativeSubscriptionRPCID) -> Any {
        switch id { case .integer(let number): return number; case .string(let value): return value.string }
    }
    /// Lower bound for the original JSON string contents. Any alternate legal
    /// escape spelling is longer and remains charged to residual-output bytes.
    private static func minimumEncodedStringContents(_ value: String) -> Int {
        value.unicodeScalars.reduce(0) { count, scalar in
            switch scalar.value {
            case 8, 9, 10, 12, 13, 34, 92: return count + 2
            case 0...31: return count + 6
            default: return count + String(scalar).utf8.count
            }
        }
    }
}
