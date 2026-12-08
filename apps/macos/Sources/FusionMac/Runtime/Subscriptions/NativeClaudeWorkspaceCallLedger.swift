import Foundation

/// Pure association/publication ledger, owned by one future workspace-client actor.
/// The enclosing protocol parser must first validate stream/assistant/echo envelopes,
/// session IDs, event UUIDs, block completeness and the handshake. These typed facts
/// do not authorize filesystem work: dispatch still uses the original native binding.
/// No production Claude capability is enabled by constructing this ledger.
struct NativeClaudeWorkspaceCallLedger: Sendable {
    struct CallToken: Hashable, Sendable {
        fileprivate let runID: UUID
        fileprivate let id: UUID
    }
    struct WriteToken: Hashable, Sendable {
        fileprivate let call: CallToken
        fileprivate let id: UUID
    }
    struct Reservation: Sendable {
        let token: CallToken
        let call: NativeSubscriptionVendorCall
    }
    private struct Fact: Sendable {
        let message: NativeSubscriptionOpaqueID
        let name: String
        let key: NativeClaudeWorkspaceArgumentKey
    }
    private enum Phase: Sendable { case associating, reserved, running, prepared, publishing, written, echoed }
    private struct Record: Sendable {
        var stream: Fact?
        var mirror: Fact?
        var callback: NativeSubscriptionVendorCall?
        var callbackKey: NativeClaudeWorkspaceArgumentKey?
        var phase: Phase = .associating
        var token: CallToken?
        var reply: NativeSubscriptionPreparedReply?
        var write: WriteToken?
        var admission: NativeSubscriptionPublicationAdmission?
        var echoSeen = false
    }

    private let runID = UUID()
    private let scope: NativeSubscriptionVendorScope
    private let catalog: NativeSubscriptionToolCatalog
    private let maximumCalls: Int
    private var records: [NativeSubscriptionOpaqueID: Record] = [:]
    private var refusedTools = Set<NativeSubscriptionOpaqueID>()
    private var streamOrder: [NativeSubscriptionOpaqueID] = []
    private var lastToolIndex: [NativeSubscriptionOpaqueID: Int] = [:]
    private var stoppedMessages = Set<NativeSubscriptionOpaqueID>()
    private var usedRPCs = Set<NativeSubscriptionRPCID>()
    private var usedOuterControls = Set<NativeSubscriptionOpaqueID>()
    private var argumentBytes = [0, 0, 0]
    private var active: NativeSubscriptionOpaqueID?
    private(set) var failed = false
    private(set) var finished = false

    init(scope: NativeSubscriptionVendorScope, catalog: NativeSubscriptionToolCatalog,
         maximumCalls: Int = 24, handshakeRPCs: Set<NativeSubscriptionRPCID> = [],
         handshakeOuterControls: Set<NativeSubscriptionOpaqueID> = []) throws {
        guard case .claude = scope,
              catalog.capability == .reads || catalog.capability == .reviewedMutations || catalog.capability == .reviewedCommands,
              (1...24).contains(maximumCalls), handshakeRPCs.count <= 8,
              handshakeOuterControls.count <= 8 else { throw NativeSubscriptionToolError.unsupported }
        self.scope = scope; self.catalog = catalog; self.maximumCalls = maximumCalls
        usedRPCs = handshakeRPCs; usedOuterControls = handshakeOuterControls
    }

    /// Complete arguments from an individually stopped tool block. Message stop is
    /// independent: pinned Claude emits each singleton assistant mirror before stop.
    mutating func recordStream(message: NativeSubscriptionOpaqueID, index: Int,
                               toolUse: NativeSubscriptionOpaqueID, name: String,
                               arguments: Data) throws {
        try guarded { ledger in
            guard (0..<1024).contains(index), !ledger.stoppedMessages.contains(message),
                  index > (ledger.lastToolIndex[message] ?? -1) else { throw NativeSubscriptionToolError.invalidPhase }
            var record = try ledger.record(toolUse)
            guard record.stream == nil else { throw NativeSubscriptionToolError.replay }
            record.stream = try ledger.fact(message: message, name: name, arguments: arguments, source: 0)
            try ledger.checkAssociation(record)
            ledger.records[toolUse] = record
            ledger.lastToolIndex[message] = index
            ledger.streamOrder.append(toolUse)
        }
    }

    /// One verified singleton assistant tool mirror; never a replacement for all
    /// the tool blocks in its message. Repeating an individual mirror is replay.
    mutating func recordMirror(message: NativeSubscriptionOpaqueID, toolUse: NativeSubscriptionOpaqueID,
                               name: String, arguments: Data) throws {
        try guarded { ledger in
            var record = try ledger.record(toolUse)
            guard record.mirror == nil else { throw NativeSubscriptionToolError.replay }
            record.mirror = try ledger.fact(message: message, name: name, arguments: arguments, source: 1)
            try ledger.checkAssociation(record)
            ledger.records[toolUse] = record
        }
    }

    /// Call must come from NativeClaudeWorkspaceCall.decode on the original frame.
    /// The enclosing parser buffers callbacks with an as-yet unknown message owner;
    /// it must not guess that owner from arrival order or the most recent message.
    mutating func recordCallback(_ call: NativeSubscriptionVendorCall) throws {
        try guarded { ledger in
            guard call.identity.scope == ledger.scope, let message = call.identity.message,
                  let outer = call.identity.outerControl else { throw NativeSubscriptionToolError.invalidIdentity }
            var record = try ledger.record(call.identity.call)
            guard record.phase == .associating, record.callback == nil, !ledger.usedRPCs.contains(call.identity.rpc),
                  !ledger.usedOuterControls.contains(outer) else { throw NativeSubscriptionToolError.replay }
            let fact = try ledger.fact(message: message, name: call.nativeToolName,
                                       arguments: call.argumentsJSON, source: 2)
            record.callback = call; record.callbackKey = fact.key
            try ledger.checkAssociation(record)
            ledger.records[call.identity.call] = record
            ledger.usedRPCs.insert(call.identity.rpc); ledger.usedOuterControls.insert(outer)
        }
    }

    mutating func recordMessageStopped(_ message: NativeSubscriptionOpaqueID) throws {
        try guarded { ledger in
            guard ledger.lastToolIndex[message] != nil else { throw NativeSubscriptionToolError.invalidIdentity }
            guard ledger.stoppedMessages.insert(message).inserted else { throw NativeSubscriptionToolError.replay }
        }
    }

    /// Heartbeats observe associated work, including queued calls; they never reserve or settle it.
    func requirePendingCall(toolUse: NativeSubscriptionOpaqueID, name: String) throws {
        guard !failed, !finished, let record = records[toolUse], let stream = record.stream,
              record.mirror != nil, record.callback != nil, stoppedMessages.contains(stream.message),
              !record.echoSeen, record.phase != .echoed, Data(stream.name.utf8) == Data(name.utf8) else {
            throw NativeSubscriptionToolError.invalidIdentity
        }
        try checkAssociation(record)
    }

    /// A later ready call cannot overtake an earlier streamed but incomplete call.
    /// Only one reserved/running/publishing call may exist; echoes never grant authority.
    mutating func reserveNext() throws -> Reservation? {
        try guarded { ledger in
            guard ledger.active == nil else { return nil }
            guard let id = ledger.streamOrder.first(where: { ledger.records[$0]?.phase != .echoed }),
                  var record = ledger.records[id], let stream = record.stream,
                  record.mirror != nil, let call = record.callback,
                  ledger.stoppedMessages.contains(stream.message) else { return nil }
            guard record.phase == .associating else { throw NativeSubscriptionToolError.invalidPhase }
            try ledger.checkAssociation(record)
            let token = CallToken(runID: ledger.runID, id: UUID())
            record.token = token; record.phase = .reserved
            ledger.records[id] = record; ledger.active = id
            return Reservation(token: token, call: call)
        }
    }

    mutating func nativeStarted(_ token: CallToken) throws {
        try guarded { ledger in
            let id = try ledger.activeID(token)
            guard ledger.records[id]?.phase == .reserved else { throw NativeSubscriptionToolError.invalidPhase }
            ledger.records[id]?.phase = .running
        }
    }

    mutating func prepared(_ reply: NativeSubscriptionPreparedReply, for token: CallToken) throws {
        try guarded { ledger in
            let id = try ledger.activeID(token)
            guard var record = ledger.records[id], record.phase == .running,
                  reply.identity == record.callback?.identity else { throw NativeSubscriptionToolError.invalidPhase }
            // Reply construction validates native projection/identity. The ledger
            // retains this exact object; neither the model nor the echo replaces it.
            record.reply = reply; record.phase = .prepared; ledger.records[id] = record
        }
    }

    mutating func publicationBegan(_ token: CallToken,
                                  admission: NativeSubscriptionPublicationAdmission) throws -> WriteToken {
        try guarded { ledger in
            let id = try ledger.activeID(token)
            guard var record = ledger.records[id], record.phase == .prepared,
                  record.reply != nil, !admission.wasUsed else { throw NativeSubscriptionToolError.invalidPhase }
            let write = WriteToken(call: token, id: UUID())
            record.write = write; record.admission = admission; record.phase = .publishing
            ledger.records[id] = record; return write
        }
    }

    /// Owner calls only after this exact physical write returned success. A used
    /// admission alone is insufficient (its synchronous pipe write could have failed).
    mutating func publicationSucceeded(_ write: WriteToken) throws {
        try guarded { ledger in
            let id = try ledger.activeID(write.call)
            guard var record = ledger.records[id], record.phase == .publishing,
                  record.write == write, record.admission?.wasUsed == true else { throw NativeSubscriptionToolError.invalidPhase }
            record.phase = .written; ledger.records[id] = record
            ledger.completeIfEchoed(id)
        }
    }

    /// Enclosing parser validates the complete per-call echo envelope and BOTH
    /// copies, including error representation; pass only the verified shared blocks.
    /// An echo may outrun the writer's actor callback, but cannot settle that write.
    mutating func recordEcho(toolUse: NativeSubscriptionOpaqueID, blocks: [String], nativeSuccess: Bool) throws {
        try guarded { ledger in
            guard ledger.active == toolUse, var record = ledger.records[toolUse],
                  record.phase == .publishing || record.phase == .written,
                  !record.echoSeen, let reply = record.reply,
                  nativeSuccess == reply.projection.nativeSuccess,
                  blocks.count == reply.projection.textBlocks.count,
                  zip(blocks, reply.projection.textBlocks).allSatisfy({ Data($0.utf8) == Data($1.utf8) })
            else { throw NativeSubscriptionToolError.invalidResult }
            record.echoSeen = true; ledger.records[toolUse] = record
            ledger.completeIfEchoed(toolUse)
        }
    }

    /// Invalid arguments can refuse an associated call before any native reservation.
    mutating func discardUnreserved(_ toolUse: NativeSubscriptionOpaqueID) throws {
        try guarded { ledger in
            guard ledger.active != toolUse else { throw NativeSubscriptionToolError.invalidPhase }
            if let record = ledger.records[toolUse] {
                guard record.phase == .associating else { throw NativeSubscriptionToolError.invalidPhase }
            }
            guard ledger.records[toolUse] != nil || ledger.refusedTools.contains(toolUse) ||
                  ledger.records.count + ledger.refusedTools.count < ledger.maximumCalls else { throw NativeSubscriptionToolError.limit }
            ledger.refusedTools.insert(toolUse)
            ledger.records.removeValue(forKey: toolUse)
            ledger.streamOrder.removeAll { $0 == toolUse }
        }
    }

    var isSettled: Bool {
        !failed && active == nil && records.count == streamOrder.count &&
        records.values.allSatisfy { $0.phase == .echoed }
    }

    /// This closes only the pure call ledger. The owner still requires a verified
    /// terminal frame, reader/writer/native joins, natural EOF and exact process exit.
    mutating func finish() throws {
        try guarded { ledger in
            guard ledger.isSettled else { throw NativeSubscriptionToolError.invalidPhase }
            ledger.finished = true
        }
    }
    mutating func reject() { failed = true; releasePayloads() }

    private mutating func guarded<T>(_ body: (inout Self) throws -> T) throws -> T {
        guard !failed, !finished else { throw NativeSubscriptionToolError.terminal }
        do { return try body(&self) }
        catch { reject(); throw error }
    }
    private func record(_ id: NativeSubscriptionOpaqueID) throws -> Record {
        guard !refusedTools.contains(id) else { throw NativeSubscriptionToolError.replay }
        if let record = records[id] { return record }
        guard records.count + refusedTools.count < maximumCalls else { throw NativeSubscriptionToolError.limit }
        return Record()
    }
    private mutating func fact(message: NativeSubscriptionOpaqueID, name: String,
                               arguments: Data, source: Int) throws -> Fact {
        try catalog.validate(name)
        guard arguments.count <= 8_388_608 - argumentBytes[source] else { throw NativeSubscriptionToolError.limit }
        let key = try NativeClaudeWorkspaceToolSpecifications.argumentKey(arguments, tool: name, allowAbsolutePaths: catalog.allowsAbsolutePaths(for: name))
        argumentBytes[source] += arguments.count
        return Fact(message: message, name: name, key: key)
    }
    private func checkAssociation(_ record: Record) throws {
        var facts = [record.stream, record.mirror].compactMap { $0 }
        if let callback = record.callback, let message = callback.identity.message, let key = record.callbackKey {
            facts.append(Fact(message: message, name: callback.nativeToolName, key: key))
        }
        guard let first = facts.first else { return }
        guard facts.allSatisfy({ $0.message == first.message && Data($0.name.utf8) == Data(first.name.utf8) && $0.key == first.key })
        else { throw NativeSubscriptionToolError.invalidIdentity }
    }
    private func activeID(_ token: CallToken) throws -> NativeSubscriptionOpaqueID {
        guard token.runID == runID, let id = active, records[id]?.token == token else { throw NativeSubscriptionToolError.invalidIdentity }
        return id
    }
    private mutating func completeIfEchoed(_ id: NativeSubscriptionOpaqueID) {
        guard var record = records[id], record.phase == .written, record.echoSeen else { return }
        record.phase = .echoed; record.reply = nil; record.admission = nil
        // Preserve replay/identity tombstones but release the original argument bytes.
        record.callback = nil; record.callbackKey = nil
        records[id] = record; active = nil
    }
    private mutating func releasePayloads() {
        for id in records.keys {
            records[id]?.reply = nil; records[id]?.admission = nil
            records[id]?.callback = nil; records[id]?.callbackKey = nil
        }
    }
}
