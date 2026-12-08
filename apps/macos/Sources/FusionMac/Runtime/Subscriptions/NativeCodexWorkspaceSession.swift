import CoreFoundation
import Foundation

/// The live item ledger owns one vendor turn and its verified native tool mirrors.
/// Terminal summaries are opaque display metadata and cannot grant execution.
struct NativeCodexWorkspaceSession {
    let scope:NativeSubscriptionVendorScope
    let catalog:NativeSubscriptionToolCatalog
    let maximumCalls:Int
    let namespace:String?
    private(set) var started=false
    private(set) var terminal=false
    private(set) var text=""
    private(set) var lastContextUsage:NativeCodexContextUsage?
    private(set) var contextUsageRevision=0
    private(set) var compactions=0
    private(set) var callCount=0
    private var open=[NativeSubscriptionOpaqueID:Item]()
    private var completedTypes=[NativeSubscriptionOpaqueID:String]()
    private var calls=[NativeSubscriptionOpaqueID:Call]()
    private var refusedCalls=Set<NativeSubscriptionOpaqueID>()
    private var rpcIDs=Set<NativeSubscriptionRPCID>()
    private var agentID:NativeSubscriptionOpaqueID?
    private var warnings=0
    private(set) var displayCounts = NativeCodexDisplayCounts()
    private var ignoredNotifications = Set<String>()
    private var reportedRetries = Set<String>()
    private let settings:NativeCodexThreadSettings?
    private var settingsObserved=false
    private var lastAgent:NativeSubscriptionOpaqueID?
    private struct Item { let type:String;let raw:[String:Any] }
    private struct Call {
        let identity:NativeSubscriptionVendorCallIdentity
        var reply:NativeSubscriptionPreparedReply?
        var admission:NativeSubscriptionPublicationAdmission?
    }
    init(scope:NativeSubscriptionVendorScope,catalog:NativeSubscriptionToolCatalog,maximumCalls:Int,namespace:String?=nil,settings:NativeCodexThreadSettings?=nil)throws{
        guard case .codex=scope,(1...NativeWorkspaceToolLimits.maximumCalls).contains(maximumCalls),!catalog.names.isEmpty,
              namespace == nil || namespace == "fusion" else { throw NativeSubscriptionToolError.unsupported }
        self.scope=scope;self.catalog=catalog;self.maximumCalls=maximumCalls;self.namespace=namespace;self.settings=settings
    }
    mutating func reserve(_ frame:Data)throws->NativeSubscriptionVendorCall{
        guard started,!terminal,rpcIDs.count<maximumCalls+NativeCodexProtocol.maximumServerRequests else { throw NativeSubscriptionToolError.limit }
        let fields = try NativeSubscriptionStrictJSON.objectFields(frame)
        guard let rawID = fields[Data("id".utf8)],
              let object = try JSONSerialization.jsonObject(with: frame) as? [String: Any],
              let method = object["method"] as? String, let params = object["params"] as? [String: Any] else {
            throw NativeSubscriptionToolError.invalidJSON
        }
        let rpc = try NativeCodexWorkspaceCall.rpcID(rawID)
        try matchThread(params["threadId"]); try matchTurn(params["turnId"])
        guard !rpcIDs.contains(rpc) else { throw NativeSubscriptionToolError.replay }
        guard method == "item/tool/call" else {
            rpcIDs.insert(rpc)
            throw try NativeCodexRequestRefusal(rawID: rawID, method: method)
        }
        let callID = try Self.id(params["callId"])
        guard calls[callID] == nil,!refusedCalls.contains(callID),
              let item=open[callID],item.type=="dynamicToolCall" else { throw NativeSubscriptionToolError.replay }
        guard Self.canonical(item.raw["arguments"])==Self.canonical(params["arguments"]),
              Self.canonical(item.raw["tool"])==Self.canonical(params["tool"]),
              matchesNamespace(params["namespace"]) else { throw NativeSubscriptionToolError.invalidIdentity }
        let call: NativeSubscriptionVendorCall
        do {
            call=try NativeCodexWorkspaceCall.decode(frame,scope:scope,catalog:catalog,namespace:namespace,
                acceptsAdditiveFields: true)
            try NativeSubscriptionBrowserTools.validateArguments(call.argumentsJSON, tool:call.nativeToolName,
                allowAbsolutePaths: catalog.allowsAbsolutePaths(for: call.nativeToolName))
        } catch {
            // Only name/argument admission is recoverable; scope, RPC and mirror identity were checked above.
            rpcIDs.insert(rpc); refusedCalls.insert(callID)
            throw try NativeCodexRequestRefusal(rawID: rawID, method: method)
        }
        guard callCount<maximumCalls else {throw NativeSubscriptionToolError.limit}
        calls[call.identity.call]=Call(identity:call.identity);rpcIDs.insert(call.identity.rpc);callCount += 1
        return call
    }
    mutating func prepared(_ reply:NativeSubscriptionPreparedReply)throws{
        guard !terminal,var call=calls[reply.identity.call],call.identity==reply.identity,call.reply==nil else { throw NativeSubscriptionToolError.invalidIdentity }
        call.reply=reply;calls[reply.identity.call]=call
    }
    mutating func publishing(_ reply:NativeSubscriptionPreparedReply,_ admission:NativeSubscriptionPublicationAdmission)throws{
        guard !terminal,var call=calls[reply.identity.call],call.identity==reply.identity,
              call.reply?.projection === reply.projection,call.admission==nil else { throw NativeSubscriptionToolError.invalidIdentity }
        call.admission=admission;calls[reply.identity.call]=call
    }
    /// Returns newly streamed assistant text. Metadata/progress never extends time.
    mutating func receive(_ frame:Data)throws->String?{
        let fields=try NativeSubscriptionStrictJSON.objectFields(frame)
        guard fields[Data("id".utf8)]==nil,
              let object=try JSONSerialization.jsonObject(with:frame) as? [String:Any],
              let method=object["method"] as? String else { throw NativeSubscriptionToolError.invalidJSON }
        let p=object["params"] as? [String:Any] ?? [:]
        let acceptsAdditiveFields = settings?.acceptsAdditiveFields == true
        _ = try NativeCodexProtocol.decode(frame, acceptsAdditiveFields: acceptsAdditiveFields)
        displayCounts.observe(method: method, object: object, params: p)
        if !NativeCodexProtocol.consumesNotification(method) {
            ignoreNotification(method)
            return nil
        }
        if let rawTurn = p["turnId"], !(rawTurn is NSNull) {try matchTurn(rawTurn)}
        guard !terminal else {throw NativeSubscriptionToolError.terminal}
        if method=="remoteControl/status/changed" {
            try NativeCodexProtocol.validateDisabledRemoteControl(frame, acceptsAdditiveFields: acceptsAdditiveFields)
            return nil
        }
        if method=="warning" {
            guard warnings<16 else {throw NativeSubscriptionToolError.limit}
            if let value=p["threadId"],!(value is NSNull){try matchThread(value)}
            warnings += 1;return nil
        }
        if method=="account/rateLimits/updated" {
            if let rawThread=p["threadId"],!(rawThread is NSNull){try matchThread(rawThread)}
            return nil
        }
        if method=="thread/started" {
            guard let thread=p["thread"] as? [String:Any] else {throw NativeSubscriptionToolError.invalidJSON}
            try matchThread(thread["id"]);return nil
        }
        try matchThread(p["threadId"])
        if method=="thread/settings/updated" {
            guard !started,!settingsObserved,let settings,case .codex(_,let thread,_)=scope else {throw NativeSubscriptionToolError.invalidPhase}
            try settings.validate(p,threadID:thread.string)
            settingsObserved=true;return nil
        }
        if method=="thread/status/changed" {return nil}
        if method == "thread/name/updated" {
            ignoreNotification(method)
            return nil
        }
        if method=="turn/started" || method=="turn/completed" {
            guard let turn=p["turn"] as? [String:Any] else {throw NativeSubscriptionToolError.invalidJSON}
            try matchTurn(turn["id"])
            if let extraTurn = p["turnId"] { try matchTurn(extraTurn) }
            if method=="turn/started" {
                guard !started,Self.exact(turn["status"],"inProgress") else {throw NativeSubscriptionToolError.replay}
                started=true;return nil
            }
            if started, Self.exact(turn["status"], "failed") {
                throw (turn["error"] as? [String: Any]).flatMap { NativeCodexTextSession.reportedFailure($0,settings:settings) } ?? .remoteFailure
            }
            guard started,open.isEmpty,calls.values.allSatisfy({$0.reply != nil && $0.admission?.wasUsed == true}),
                  callCount==completedTypes.filter({$0.value=="dynamicToolCall" && !refusedCalls.contains($0.key)}).count,
                  Self.exact(turn["status"],"completed"),!text.isEmpty,lastAgent != nil else {throw NativeSubscriptionToolError.terminal}
            displayCounts.observeTerminalMetadata(turn)
            terminal=true;displayCounts.record();return nil
        }
        guard started else {throw NativeSubscriptionToolError.invalidPhase};try matchTurn(p["turnId"])
        if method == "error" {
            guard let failure = p["error"] as? [String: Any], let retrying = Self.boolean(p["willRetry"]),
                  let reason = NativeCodexTextSession.reportedFailure(failure,settings:settings) else { throw NativeCodexTransportError.malformedFrame }
            if retrying {
                if reportedRetries.insert(NativeCodexWorkspaceDiagnostic.providerErrorCode(failure)).inserted {
                    NativeCodexWorkspaceDiagnostic.recordRetry(failure)
                }
                return nil
            }
            throw reason
        }
        if method=="turn/moderationMetadata" {
            guard case .codex(_,let thread,let turn)=scope else {throw NativeSubscriptionToolError.invalidIdentity}
            try NativeCodexProtocol.validateTurnModerationMetadata(frame,threadID:thread.string,turnID:turn.string)
            return nil
        }
        if method=="thread/tokenUsage/updated" {
            guard case .codex(_,let thread,let turn)=scope else {throw NativeSubscriptionToolError.invalidIdentity}
            lastContextUsage=NativeCodexContextUsage.decode(params:p,threadID:thread.string,turnID:turn.string)
            contextUsageRevision += 1
            return nil
        }
        // These pinned notices are advisory. They have no effect on the item
        // ledger, workspace grant, or the text delivered to the chat.
        let advisoryPayloadValid = NativeCodexProtocol.advisoryPayloadValid(method, params: p)
        if let advisoryPayloadValid {
            guard advisoryPayloadValid else { throw NativeCodexTransportError.malformedFrame }
            ignoreNotification(method)
            return nil
        }
        if method=="item/agentMessage/delta" {
            let id=try Self.id(p["itemId"])
            guard id==agentID,open[id]?.type=="agentMessage",let delta=p["delta"] as? String,!delta.isEmpty,
                  text.utf8.count+delta.utf8.count<=16_384 else {throw NativeSubscriptionToolError.limit}
            text += delta;return delta
        }
        if ["item/reasoning/summaryTextDelta","item/reasoning/textDelta","item/reasoning/summaryPartAdded"].contains(method){
            guard open[try Self.id(p["itemId"])]?.type=="reasoning" else {throw NativeSubscriptionToolError.invalidIdentity};return nil
        }
        guard method=="item/started" || method=="item/completed" else {throw NativeSubscriptionToolError.unsupported}
        guard let item=p["item"] as? [String:Any],let type=item["type"] as? String else {throw NativeSubscriptionToolError.invalidJSON}
        guard ["userMessage","reasoning","agentMessage","dynamicToolCall","contextCompaction"].contains(type) else {
            if NativeCodexProtocol.isExecutionItem(type) {throw NativeSubscriptionToolError.unsupported}
            return nil
        }
        let id=try Self.id(item["id"])
        if method=="item/started" {
            guard open[id]==nil,completedTypes[id]==nil,open.count<32,completedTypes.count<128 else {throw NativeSubscriptionToolError.replay}
            if type=="agentMessage" {
                guard agentID==nil,Self.exact(item["text"],"") else {throw NativeSubscriptionToolError.invalidResult}
                agentID=id
                if !text.isEmpty {guard text.utf8.count+2<=16_384 else {throw NativeSubscriptionToolError.limit};text += "\n\n"}
            }
            if type=="dynamicToolCall" {
                guard matchesNamespace(item["namespace"]),
                      Self.exact(item["status"],"inProgress"),item["contentItems"] is NSNull,item["success"] is NSNull else {throw NativeSubscriptionToolError.unsupported}
                // The matching request validates the offered name and arguments and can return a local refusal.
            }
            if type=="contextCompaction" {guard compactions<maximumCalls+1 else {throw NativeSubscriptionToolError.limit};compactions += 1}
            open[id]=Item(type:type,raw:item)
            return type=="agentMessage" && text.hasSuffix("\n\n") ? "\n\n" : nil
        }
        guard let previous=open[id],previous.type==type else {throw NativeSubscriptionToolError.invalidIdentity}
        if type=="agentMessage" {guard id==agentID else {throw NativeSubscriptionToolError.invalidResult};agentID=nil;lastAgent=id}
        if type=="dynamicToolCall" {
            guard Self.canonical(item["tool"])==Self.canonical(previous.raw["tool"]),matchesNamespace(item["namespace"]),
                  Self.canonical(item["arguments"])==Self.canonical(previous.raw["arguments"]) else {throw NativeSubscriptionToolError.invalidResult}
            let success: Bool, receipt: String
            if refusedCalls.contains(id) {
                success=false;receipt=NativeCodexRequestRefusal.toolMessage
            } else {
                guard let call=calls[id],let reply=call.reply,call.admission?.wasUsed==true else {throw NativeSubscriptionToolError.invalidResult}
                success=reply.projection.nativeSuccess;receipt=String(decoding:reply.projection.sourceReceiptUTF8,as:UTF8.self)
            }
            guard Self.exact(item["status"],success ? "completed" : "failed"),Self.boolean(item["success"])==success,
                  let content=item["contentItems"] as? [[String:Any]],content.count==1,
                  Self.exact(content[0]["type"],"inputText"),Self.exact(content[0]["text"],receipt) else {throw NativeSubscriptionToolError.invalidResult}
        }
        open[id]=nil;completedTypes[id]=type;return nil
    }
    private mutating func ignoreNotification(_ method: String) {
        guard !NativeCodexProtocol.isDisplayExtension(method) else { return }
        if ignoredNotifications.insert(method).inserted { NativeCodexWorkspaceDiagnostic.recordIgnoredNotification(method) }
    }

    private func matchThread(_ value:Any?)throws{guard case .codex(_,let thread,_)=scope,try Self.id(value)==thread else {throw NativeSubscriptionToolError.invalidIdentity}}
    private func matchesNamespace(_ value:Any?)->Bool{
        if let namespace{return Self.exact(value,namespace)}
        return value == nil || value is NSNull
    }
    private func matchTurn(_ value:Any?)throws{guard case .codex(_,_,let turn)=scope,try Self.id(value)==turn else {throw NativeSubscriptionToolError.invalidIdentity}}
    static func id(_ value:Any?)throws->NativeSubscriptionOpaqueID{guard let value=value as? String else {throw NativeSubscriptionToolError.invalidIdentity};return try .init(value)}
    static func exact(_ value:Any?,_ expected:String)->Bool{guard let value=value as? String else{return false};return Data(value.utf8)==Data(expected.utf8)}
    static func boolean(_ value:Any?)->Bool?{guard let value=value as? NSNumber,CFGetTypeID(value)==CFBooleanGetTypeID() else{return nil};return value.boolValue}
    static func canonical(_ value:Any?)->Data?{guard let value else{return nil};return try? JSONSerialization.data(withJSONObject:value,options:[.sortedKeys,.fragmentsAllowed,.withoutEscapingSlashes])}
}
