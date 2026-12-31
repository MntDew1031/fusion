import Foundation
import FusionCore

enum NativeBrowserToolLimits {
    static let names = NativeChatBrowserToolHistory.toolNames
    static let scopedTools = names.filter { $0 != "browser_open" }
    static let siteTools = names.filter { $0 != "browser_open" }
    static let maximumCalls = 48
    static let maximumResultBytes = NativeChatBrowserToolHistory.maximumOutputBytes
    static let maximumResultBytesPerTurn = NativeChatBrowserToolHistory.maximumOutputBytesPerExecution
}

struct NativeBrowserConfiguration: Encodable, Equatable, Sendable {
    let version = 1
    let grantId: String
    let origin: String
    let tools: [String]
    let tabScoped: Bool?

    init(grantID: String, origin: String, tools: [String] = NativeBrowserToolLimits.siteTools,
         tabScoped: Bool = false) throws {
        guard NativeWorkspaceToolLimits.validID(grantID),
              let url = URL(string: origin), NativeBrowserAuthority.origin(of: url) == origin,
              url.path.isEmpty, url.query == nil, url.fragment == nil,
              origin.utf8.count <= 4096, !tools.isEmpty,
              Set(tools).count == tools.count, tools.allSatisfy(NativeBrowserToolLimits.names.contains),
              tabScoped || !tools.contains("browser_open") else {
            throw NativeRuntimeError.unsafeCapabilities
        }
        self.grantId = grantID; self.origin = origin; self.tools = tools
        self.tabScoped = tabScoped ? true : nil
    }
}

struct NativeBrowserFormField: Decodable, Equatable, Sendable {
    let ref: String
    let text: String
    init(ref: String, text: String) { self.ref = ref; self.text = text }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: BrowserCodingKey.self)
        guard Set(values.allKeys.map(\.stringValue)) == ["ref", "text"] else { throw NativeRuntimeError.malformedResponse }
        ref = try values.decode(String.self, forKey: BrowserCodingKey(stringValue: "ref")!)
        text = try values.decode(String.self, forKey: BrowserCodingKey(stringValue: "text")!)
    }
}

struct NativeBrowserToolArguments: Decodable, Equatable, Sendable {
    let documentId: String?
    let ref: String?
    let text: String?
    let optionRef: String?
    let url: String?
    let deltaX: Int?
    let deltaY: Int?
    let timeoutMs: Int?
    let targetRef: String?
    let fields: [NativeBrowserFormField]?
    let key: String?
    let submit: Bool?
    let mode: String?
    let width: Int?
    let height: Int?
    let action: String?
    let tabId: String?
    let dialogId: String?
    let accept: Bool?
    let newTab: Bool?
    private enum CodingKeys: String, CodingKey, CaseIterable {
        case documentId, ref, text, optionRef, url, deltaX, deltaY, timeoutMs
        case targetRef, fields, key, submit, mode, width, height, action, tabId, dialogId, accept, newTab
    }
    init(documentId: String? = nil, ref: String? = nil, text: String? = nil, optionRef: String? = nil,
         url: String? = nil, deltaX: Int? = nil, deltaY: Int? = nil, timeoutMs: Int? = nil,
         targetRef: String? = nil, fields: [NativeBrowserFormField]? = nil, key: String? = nil,
         submit: Bool? = nil, mode: String? = nil, width: Int? = nil, height: Int? = nil, action: String? = nil,
         tabId: String? = nil, dialogId: String? = nil, accept: Bool? = nil, newTab: Bool? = nil) {
        self.documentId = documentId; self.ref = ref; self.text = text; self.optionRef = optionRef
        self.url = url; self.deltaX = deltaX; self.deltaY = deltaY; self.timeoutMs = timeoutMs
        self.targetRef = targetRef; self.fields = fields; self.key = key; self.submit = submit; self.mode = mode
        self.width = width; self.height = height; self.action = action; self.tabId = tabId
        self.dialogId = dialogId; self.accept = accept; self.newTab = newTab
    }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: BrowserCodingKey.self)
        guard Set(raw.allKeys.map(\.stringValue)).isSubset(of: Set(CodingKeys.allCases.map(\.rawValue))),
              try raw.allKeys.allSatisfy({ try !raw.decodeNil(forKey: $0) }) else { throw NativeRuntimeError.malformedResponse }
        let v = try decoder.container(keyedBy: CodingKeys.self)
        documentId = try v.decodeIfPresent(String.self, forKey: .documentId)
        ref = try v.decodeIfPresent(String.self, forKey: .ref)
        text = try v.decodeIfPresent(String.self, forKey: .text)
        optionRef = try v.decodeIfPresent(String.self, forKey: .optionRef)
        url = try v.decodeIfPresent(String.self, forKey: .url)
        deltaX = try v.decodeIfPresent(Int.self, forKey: .deltaX)
        deltaY = try v.decodeIfPresent(Int.self, forKey: .deltaY)
        timeoutMs = try v.decodeIfPresent(Int.self, forKey: .timeoutMs)
        targetRef = try v.decodeIfPresent(String.self, forKey: .targetRef)
        fields = try v.decodeIfPresent([NativeBrowserFormField].self, forKey: .fields)
        key = try v.decodeIfPresent(String.self, forKey: .key)
        submit = try v.decodeIfPresent(Bool.self, forKey: .submit)
        mode = try v.decodeIfPresent(String.self, forKey: .mode)
        width = try v.decodeIfPresent(Int.self, forKey: .width)
        height = try v.decodeIfPresent(Int.self, forKey: .height)
        action = try v.decodeIfPresent(String.self, forKey: .action)
        tabId = try v.decodeIfPresent(String.self, forKey: .tabId)
        dialogId = try v.decodeIfPresent(String.self, forKey: .dialogId)
        accept = try v.decodeIfPresent(Bool.self, forKey: .accept)
        newTab = try v.decodeIfPresent(Bool.self, forKey: .newTab)
    }
    private var present: Set<String> {
        let values: [(String, Bool)] = [("documentId",documentId != nil),("ref",ref != nil),("text",text != nil),
            ("optionRef",optionRef != nil),("url",url != nil),("deltaX",deltaX != nil),("deltaY",deltaY != nil),
            ("timeoutMs",timeoutMs != nil),("targetRef",targetRef != nil),("fields",fields != nil),
            ("key",key != nil),("submit",submit != nil),("mode",mode != nil),("width",width != nil),("height",height != nil),
            ("action",action != nil),("tabId",tabId != nil),("dialogId",dialogId != nil),("accept",accept != nil),("newTab",newTab != nil)]
        return Set(values.filter(\.1).map(\.0))
    }
    static func validRef(_ value: String) -> Bool {
        value.hasPrefix("br_") && NativeWorkspaceToolLimits.validID(String(value.dropFirst(3)))
    }
    private static func validText(_ value: String, limit: Int = 8192) -> Bool {
        value.utf8.count <= limit && !value.contains("\0")
    }
    private static func validURL(_ value: String) -> Bool {
        guard value.utf8.count <= 4096, !value.contains("\\"),
              !value.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }),
              let parsed = URL(string: value), parsed.baseURL == nil,
              case .success = LocalPreviewURLPolicy.validate(parsed) else { return false }
        return true
    }
    func validate(tool: String) throws {
        func require(_ condition: Bool) throws { if !condition { throw NativeRuntimeError.malformedResponse } }
        if tool == "browser_snapshot" { try require(present.isEmpty); return }
        if tool == "browser_open" {
            let validQuery = text.map { value in
                Self.validText(value, limit: 256) && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                    !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format }
            } ?? false
            let base = present.subtracting(["newTab"])
            try require(base == ["url"] && url.map(Self.validURL) == true || base == ["text"] && validQuery)
            return
        }
        if tool == "browser_tabs" {
            try require(documentId.map(NativeWorkspaceToolLimits.validID) ?? true)
        } else {
            try require(documentId.map(NativeWorkspaceToolLimits.validID) == true)
        }
        let p = present.subtracting(["documentId"])
        switch tool {
        case "browser_navigate_back", "browser_navigate_forward", "browser_reload", "browser_take_screenshot":
            try require(p.isEmpty)
        case "browser_wait", "browser_wait_for":
            try require(p == ["text","timeoutMs"] && text.map({ !$0.isEmpty && Self.validText($0, limit: 256) }) == true && timeoutMs.map({ (250...30_000).contains($0) }) == true)
        case "browser_find":
            try require(p == ["text"] && text.map({ !$0.isEmpty && Self.validText($0, limit: 256) }) == true)
        case "browser_scroll", "browser_mouse_wheel":
            try require(p == ["deltaX","deltaY"] && deltaX.map({ (-4000...4000).contains($0) }) == true && deltaY.map({ (-4000...4000).contains($0) }) == true && (deltaX != 0 || deltaY != 0))
        case "browser_navigate":
            try require(p == ["url"] && url.map(Self.validURL) == true)
        case "browser_click", "browser_hover", "browser_upload":
            try require(p == ["ref"] && ref.map(Self.validRef) == true)
        case "browser_fill":
            try require(p == ["ref","text"] && ref.map(Self.validRef) == true && text.map({ Self.validText($0) }) == true)
        case "browser_type":
            try require(p.isSubset(of: ["ref","text","submit","mode"]) && (mode == nil || mode == "replace" || mode == "append") && ref.map(Self.validRef) == true && text.map({ Self.validText($0) }) == true)
        case "browser_select_option":
            try require(p == ["ref","optionRef"] && ref.map(Self.validRef) == true && optionRef.map({ $0.hasPrefix("bo_") && NativeWorkspaceToolLimits.validID(String($0.dropFirst(3))) }) == true)
        case "browser_drag":
            try require(p == ["ref","targetRef"] && ref.map(Self.validRef) == true && targetRef.map(Self.validRef) == true && ref != targetRef)
        case "browser_fill_form":
            guard p == ["fields"], let fields, (1...16).contains(fields.count), Set(fields.map(\.ref)).count == fields.count,
                  fields.allSatisfy({ Self.validRef($0.ref) && Self.validText($0.text) }),
                  fields.reduce(0, { $0 + $1.text.utf8.count }) <= 32_768 else { throw NativeRuntimeError.malformedResponse }
        case "browser_press_key":
            try require(p == ["ref","key"] && ref.map(Self.validRef) == true && key.map({ ["Enter","Tab","Escape","ArrowUp","ArrowDown","ArrowLeft","ArrowRight","Home","End","PageUp","PageDown","Backspace","Delete"].contains($0) }) == true)
        case "browser_resize":
            try require(p == ["width","height"] && width.map({ (240...1920).contains($0) }) == true && height.map({ (160...1440).contains($0) }) == true)
        case "browser_tabs":
            switch action {
            case "list": try require(p == ["action"])
            case "new": try require(p == ["action","url"] && url.map(Self.validURL) == true)
            case "select", "close": try require(p == ["action","tabId"] && tabId.map(NativeWorkspaceToolLimits.validID) == true)
            default: throw NativeRuntimeError.malformedResponse
            }
        case "browser_handle_dialog":
            try require(p.isSubset(of: ["dialogId","accept","text"]) && dialogId.map(NativeWorkspaceToolLimits.validID) == true && accept != nil && (text.map({ Self.validText($0) }) ?? true))
        default: throw NativeRuntimeError.malformedResponse
        }
    }
}

private struct BrowserCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

struct NativeBrowserToolCall: Equatable, Sendable {
    let callID: String
    let grantID: String
    let toolName: String
    let arguments: NativeBrowserToolArguments
    func validate(configuration: NativeBrowserConfiguration) throws {
        guard NativeWorkspaceToolLimits.validID(callID), grantID == configuration.grantId,
              configuration.tools.contains(toolName) else { throw NativeRuntimeError.unsafeCapabilities }
        try arguments.validate(tool: toolName)
        if toolName == "browser_tabs", configuration.tabScoped != true, arguments.documentId == nil {
            throw NativeRuntimeError.malformedResponse
        }
    }
}

/// The encoded tool receipt carries only metadata derived by the native host.
struct NativeBrowserScreenshotReceipt: Codable {
    let mimeType: String
    let documentId: String
    let width: Int
    let height: Int
    let sha256: String
    let capturedAtMilliseconds: Int64

    static func validate(_ output: Data, for call: NativeBrowserToolCall) throws {
        let keys = Set(try NativeSubscriptionStrictJSON.objectFields(output, maximumBytes: 512).keys)
        let allowed = ["mimeType", "documentId", "width", "height", "sha256", "capturedAtMilliseconds"]
        guard keys == Set(allowed.map { Data($0.utf8) }) else { throw NativeRuntimeError.malformedResponse }
        let receipt = try JSONDecoder().decode(Self.self, from: output)
        guard receipt.mimeType == "image/jpeg",
              receipt.documentId == call.arguments.documentId,
              (1...1_920).contains(receipt.width), (1...1_440).contains(receipt.height),
              receipt.sha256.utf8.count == 64,
              receipt.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              receipt.capturedAtMilliseconds >= 0 else { throw NativeRuntimeError.malformedResponse }
    }
}

struct NativeBrowserTabAction: Sendable {
    let output: String
    let afterDelivery: (@MainActor @Sendable () async -> Void)?
    init(output: String, afterDelivery: (@MainActor @Sendable () async -> Void)? = nil) {
        self.output = output; self.afterDelivery = afterDelivery
    }
}

struct NativeBrowserToolResult: Sendable {
    let success: Bool
    let output: String
    let permit: NativeBrowserPublicationPermit
    let outcomeStatus: NativeChatToolOutcomeStatus
    let afterDelivery: (@MainActor @Sendable () async -> Void)?
    init(success: Bool, output: String, permit: NativeBrowserPublicationPermit,
         afterDelivery: (@MainActor @Sendable () async -> Void)? = nil,
         outcomeStatus: NativeChatToolOutcomeStatus? = nil) {
        self.success = success; self.output = output; self.permit = permit
        self.outcomeStatus = outcomeStatus ?? (success ? .completed : .failed)
        self.afterDelivery = afterDelivery
    }
}

/// Native review lifecycle only; this grants no browser or transfer authority.
struct NativeBrowserTransferReviewContext: Sendable {
    let begin: @Sendable (BrowserTransferRequest, Duration) async throws -> Void
    let end: @Sendable (BrowserTransferRequest) async throws -> Void
}

/// Immutable target selected at the user's Send, before memory preparation or
/// durable branch creation may suspend. It holds no executable run permission.
@MainActor
final class NativeBrowserSendTarget {
    private let bindBody: @MainActor (NativeBrowserNavigationConsent?, NativeBrowserPublicationPermit?) throws -> NativeBrowserRunBinding
    let opensBrowserOnDemand: Bool

    init(session: LocalPreviewSession, transferApprovalOwner: NativeBrowserAuthority.TransferApprovalOwner? = nil) throws {
        guard session.isBrowserAgentVisible(), session.canAllowBrowserAgent, let grant = session.browserAuthority.grant,
              let documentID = session.browserAuthority.documentID else {
            throw NativeRuntimeError.invalidRequest("Wait for the browser page to finish loading, then send again.")
        }
        opensBrowserOnDemand = false
        bindBody = { consent, prerequisite in
            guard session.isBrowserAgentVisible(), session.browserAuthority.grant == grant,
                  session.browserAuthority.documentID == documentID else {
                throw NativeRuntimeError.invalidRequest("The browser page changed while preparing this message. Check the page and send again.")
            }
            return try NativeBrowserRunBinding(session: session, transferApprovalOwner: transferApprovalOwner,
                                               prerequisite: prerequisite, navigationConsent: consent)
        }
    }

    init(transferApprovalOwner: NativeBrowserAuthority.TransferApprovalOwner, existing: NativeBrowserSendTarget?,
         consent: @escaping @MainActor (NativeBrowserPublicationPermit) -> NativeBrowserNavigationConsent,
         tabs: NativeBrowserAgentTabController? = nil,
         open: @escaping @MainActor @Sendable () throws -> LocalPreviewSession) {
        opensBrowserOnDemand = existing == nil
        bindBody = { _, _ in
            try NativeBrowserRunBinding(transferApprovalOwner: transferApprovalOwner, existing: existing,
                                        consent: consent, tabs: tabs, open: open)
        }
    }

    func bind(consent: NativeBrowserNavigationConsent? = nil,
              prerequisite: NativeBrowserPublicationPermit? = nil) throws -> NativeBrowserRunBinding {
        try bindBody(consent, prerequisite)
    }
}

/// Exact native session/run captured at Send. Only its value configuration is
/// encoded to the child; this object and its publication fence stay native.
final class NativeBrowserRunBinding: @unchecked Sendable, Equatable {
    let configuration: NativeBrowserConfiguration
    private let permit: NativeBrowserPublicationPermit
    private let lifetime: NativeBrowserRunLifetime
    let chatHistoryBridge: NativeBrowserChatHistoryBridge?
    private let attachRendererHistory: @MainActor @Sendable (NativeBrowserChatHistoryBridge) -> Void
    private let currentActivityOrigin: @MainActor @Sendable () -> String?
    private let executeBody: @MainActor @Sendable (NativeBrowserToolCall, NativeBrowserTransferReviewContext?) async throws -> NativeBrowserToolResult
    static func == (lhs: NativeBrowserRunBinding, rhs: NativeBrowserRunBinding) -> Bool { lhs === rhs }

    @MainActor init(session: LocalPreviewSession, transferApprovalOwner: NativeBrowserAuthority.TransferApprovalOwner? = nil,
                    prerequisite: NativeBrowserPublicationPermit? = nil,
                    navigationConsent: NativeBrowserNavigationConsent? = nil) throws {
        let run = try session.beginBrowserAgentRun(transferApprovalOwner: transferApprovalOwner, prerequisite: prerequisite)
        let config = try NativeBrowserConfiguration(grantID: run.grant.id.uuidString.lowercased(),
            origin: run.grant.origin, tools: run.grant.tabScoped ? NativeBrowserToolLimits.scopedTools : NativeBrowserToolLimits.siteTools,
            tabScoped: run.grant.tabScoped)
        let runPermit = try session.browserAuthority.runLifetimePermit(for: run)
        if let navigationConsent { session.agentNavigationConsent = navigationConsent }
        configuration = config
        permit = runPermit
        currentActivityOrigin = { [weak session] in
            guard let session, session.browserAuthority.run == run else { return nil }
            return Self.observedOrigin(in: session)
        }
        lifetime = NativeBrowserRunLifetime(permit: runPermit) { [weak session] in
            session?.cancelBrowserAgentRun(run)
        }
        chatHistoryBridge = nil
        attachRendererHistory = { history in
            session.observeRendererTermination(for: run, history.recordRendererTermination)
        }
        let executeAction: @MainActor @Sendable (NativeBrowserToolCall) async throws -> NativeBrowserToolResult = { call in
            guard session.isBrowserAgentVisible() else { session.stopBrowserAgentAccess(); throw NativeRuntimeError.cancelled }
            guard runPermit.authorize(), !Task.isCancelled else { throw NativeRuntimeError.cancelled }
            guard await session.authorizeCurrentAgentPage() else {
                return .init(success: false, output: "The local network address was not approved.", permit: runPermit)
            }
            guard runPermit.authorize(), !Task.isCancelled else { throw NativeRuntimeError.cancelled }
            do {
                try session.browserAuthority.requireAgentControl()
                if call.toolName == "browser_snapshot" {
                    let value = try await session.browserSnapshot(for: run)
                    // Wire IDs always belong to the native admission owner.
                    let snapshot = NativeBrowserDOMSnapshot(documentID: value.documentID.uuidString.lowercased(),
                        origin: value.page.origin, url: value.page.url, title: value.page.title,
                        text: value.page.text, controls: value.page.controls, headings: value.page.headings, dialog: value.page.dialog)
                    let data = try JSONEncoder().encode(snapshot)
                    return NativeBrowserToolResult(success: true, output: String(decoding: data, as: UTF8.self), permit: value.publicationPermit)
                }
                guard let rawID = call.arguments.documentId, let documentID = UUID(uuidString: rawID) else { throw NativeRuntimeError.malformedResponse }
                if call.toolName == "browser_scroll" {
                    guard let deltaX = call.arguments.deltaX, let deltaY = call.arguments.deltaY else { throw NativeRuntimeError.malformedResponse }
                    let permit = try await session.browserScroll(deltaX: deltaX, deltaY: deltaY, documentID: documentID, for: run)
                    let data = try JSONEncoder().encode(ActionReceipt(documentId: rawID))
                    return NativeBrowserToolResult(success: true, output: String(decoding: data, as: UTF8.self), permit: permit)
                }
                if call.toolName == "browser_navigate_back" {
                    let permit = try await session.browserNavigateBack(documentID: documentID, for: run)
                    let data = try JSONEncoder().encode(ActionReceipt(documentId: rawID))
                    return NativeBrowserToolResult(success: true, output: String(decoding: data, as: UTF8.self), permit: permit)
                }
                if call.toolName == "browser_navigate_forward" {
                    let permit = try await session.browserNavigateForward(documentID: documentID, for: run)
                    let data = try JSONEncoder().encode(ActionReceipt(documentId: rawID))
                    return NativeBrowserToolResult(success: true, output: String(decoding: data, as: UTF8.self), permit: permit)
                }
                if call.toolName == "browser_reload" {
                    let permit = try await session.browserReload(documentID: documentID, for: run)
                    let data = try JSONEncoder().encode(ActionReceipt(documentId: rawID))
                    return NativeBrowserToolResult(success: true, output: String(decoding: data, as: UTF8.self), permit: permit)
                }
                if call.toolName == "browser_wait" || call.toolName == "browser_wait_for" {
                    guard let text = call.arguments.text, let timeoutMs = call.arguments.timeoutMs else {
                        throw NativeRuntimeError.malformedResponse
                    }
                    let value = try await session.browserWaitForText(
                        text, timeoutMs: timeoutMs, documentID: documentID, for: run
                    )
                    let data = try JSONEncoder().encode(WaitReceipt(
                        status: value.matched ? "matched" : "timedOut", documentId: rawID
                    ))
                    return NativeBrowserToolResult(success: true, output: String(decoding: data, as: UTF8.self), permit: value.publicationPermit)
                }
                if call.toolName == "browser_navigate" {
                    guard let rawURL = call.arguments.url, let url = URL(string: rawURL) else { throw NativeRuntimeError.malformedResponse }
                    let permit = try await session.browserNavigate(to: url, documentID: documentID, for: run)
                    let data = try JSONEncoder().encode(NavigationReceipt(documentId: rawID, url: rawURL))
                    return NativeBrowserToolResult(success: true, output: String(decoding: data, as: UTF8.self), permit: permit)
                }
                if ["browser_drag", "browser_fill_form", "browser_find", "browser_handle_dialog", "browser_hover",
                    "browser_press_key", "browser_resize", "browser_tabs", "browser_take_screenshot", "browser_type", "browser_mouse_wheel"].contains(call.toolName) {
                    return try await session.browserGovernedTool(call, documentID: documentID, for: run)
                }
                guard let ref = call.arguments.ref else { throw NativeRuntimeError.malformedResponse }
                let value: LocalPreviewSession.BrowserClickReceipt
                if call.toolName == "browser_upload" {
                    let permit = try await session.browserUpload(ref: ref, documentID: documentID, for: run)
                    let data = try JSONEncoder().encode(UploadReceipt(documentId: rawID, ref: ref))
                    return NativeBrowserToolResult(success: true, output: String(decoding: data, as: UTF8.self), permit: permit)
                } else if call.toolName == "browser_fill", let text = call.arguments.text {
                    value = try await session.browserFill(ref: ref, text: text, documentID: documentID, for: run)
                } else if call.toolName == "browser_select_option", let optionRef = call.arguments.optionRef {
                    value = try await session.browserSelectOption(ref: ref, optionRef: optionRef, documentID: documentID, for: run)
                } else {
                    value = try await session.browserClick(ref: ref, documentID: documentID, for: run)
                }
                let data = try JSONEncoder().encode(ClickReceipt(documentId: rawID, ref: ref))
                return NativeBrowserToolResult(success: true, output: String(decoding: data, as: UTF8.self), permit: value.publicationPermit)
            } catch {
                guard runPermit.authorize(), !Task.isCancelled else { throw NativeRuntimeError.cancelled }
                // Bounded native diagnostics contain no renderer/page/provider error text.
                let message: String
                var outcomeStatus = NativeChatToolOutcomeStatus.failed
                switch error {
                case NativeBrowserAuthority.Failure.userHasControl:
                    let data = try JSONSerialization.data(withJSONObject: ["status": "userHasControl",
                        "message": "User has control. Wait for handback before taking a fresh snapshot."], options: [.sortedKeys])
                    return NativeBrowserToolResult(success: false, output: String(decoding: data, as: UTF8.self), permit: runPermit)
                case NativeBrowserDOMEngineError.dialogPending:
                    let data = try JSONSerialization.data(withJSONObject: ["status": "dialogPending",
                        "message": "A page dialog is blocking this operation. Completion is unconfirmed. Use browser_snapshot and browser_handle_dialog; do not repeat the original action."], options: [.sortedKeys])
                    return NativeBrowserToolResult(success: false, output: String(decoding: data, as: UTF8.self), permit: runPermit,
                        outcomeStatus: .unknown)
                case NativeBrowserDOMEngineError.needsUser:
                    session.noteBrowserNeedsUser()
                    let data = try JSONSerialization.data(withJSONObject: ["status":"needsUser",
                        "message": NativeBrowserDOMEngineError.needsUser.localizedDescription], options: [.sortedKeys])
                    return NativeBrowserToolResult(success: false, output: String(decoding: data, as: UTF8.self), permit: runPermit)
                case NativeBrowserDOMEngineError.partialAction:
                    outcomeStatus = .unknown
                    message = NativeBrowserDOMEngineError.partialAction.localizedDescription
                case NativeBrowserAuthority.Failure.staleDocument,
                     NativeBrowserDOMEngineError.staleDocument,
                     NativeBrowserDOMEngineError.staleReference,
                     NativeBrowserDOMEngineError.changedControl:
                    message = "Stale page: the page or control changed. Inspect the current page again before another action."
                case NativeBrowserDOMEngineError.disabledControl:
                    message = "This control is disabled. No action was submitted."
                case NativeBrowserDOMEngineError.missingOption:
                    message = "The requested option is not an exact current option. No selection was submitted."
                case NativeBrowserDOMEngineError.disabledOption:
                    message = "The requested option is disabled. No selection was submitted."
                case NativeBrowserDOMEngineError.unsupportedControl:
                    if call.toolName == "browser_drag" {
                        message = "This control does not support semantic HTML drag events. A trusted pointer drag requires the user."
                    } else if call.toolName == "browser_hover" {
                        message = "This control cannot receive semantic hover events. Native pointer-only effects require the user."
                    } else if call.toolName == "browser_press_key" {
                        message = "This control and key combination is unsupported. No system shortcut or arbitrary key event was sent."
                    } else if call.toolName == "browser_resize" {
                        message = "The visible browser viewport could not be resized to those dimensions. Resize the work panel manually."
                    } else if call.toolName == "browser_tabs" {
                        message = "That browser tab operation is unavailable for this visible session. No tab change was queued."
                    } else if call.toolName == "browser_handle_dialog" {
                        message = "This dialog needs the user. No dialog decision was submitted."
                    } else if call.toolName == "browser_select_option" {
                        message = "This control is not a supported HTML select. No selection was submitted."
                    } else if call.toolName == "browser_click" {
                        message = "This control cannot be activated safely. Unsupported controls, another origin, or actions requiring a trusted user gesture need manual interaction."
                    } else {
                        message = "This field cannot be filled by the agent. Password, file, credential/payment, read-only and unsupported controls require manual interaction."
                    }
                case NativeBrowserAgentTabError.tabLimitReached:
                    message = NativeBrowserAgentTabError.limitMessage
                case WorkspaceLayoutError.paneLimitReached:
                    message = "Close a pane to open another browser tab."
                case NativeBrowserDOMEngineError.uploadToolRequired:
                    message = "File inputs require browser_upload. No file was selected."
                case LocalPreviewSession.BrowserUploadFailure.notApproved:
                    message = "The file was not approved or the chooser was cancelled. Nothing was selected."
                case LocalPreviewSession.BrowserUploadFailure.chooserUnavailable:
                    message = "The visible file input did not open a chooser. No file was selected."
                case NativeBrowserDOMEngineError.changedValue:
                    message = call.toolName == "browser_select_option"
                        ? "The selection changed since inspection. Inspect the current page before selecting an option."
                        : "The field changed since inspection. Inspect the current page before replacing its value."
                case NativeBrowserDOMEngineError.invalidText:
                    message = call.toolName == "browser_select_option"
                        ? "The option reference is invalid. No selection was submitted."
                        : "The text cannot be entered unchanged or exceeds the field limit. No replacement was submitted."
                case NativeBrowserDOMEngineError.noHistory:
                    message = call.toolName == "browser_navigate_forward"
                        ? "There is no later page in this browser tab. No navigation was submitted."
                        : "There is no earlier page in this browser tab. No navigation was submitted."
                case NativeBrowserAuthority.Failure.accessRequired:
                    message = "Navigation to another site needs browser access. Open that destination in the browser and allow agent access, then send again."
                default:
                    outcomeStatus = .unknown
                    message = "The browser operation could not be confirmed. Inspect the page; do not automatically repeat an action."
                }
                return NativeBrowserToolResult(success: false, output: message, permit: runPermit, outcomeStatus: outcomeStatus)
            }
        }
        executeBody = { call, reviewContext in
            guard session.isBrowserAgentVisible() else { session.stopBrowserAgentAccess(); throw NativeRuntimeError.cancelled }
            try call.validate(configuration: config)
            func rendererReport(interrupted: Bool) async throws -> NativeBrowserToolResult? {
                guard let report = try await session.nextRendererRecoveryReport(for: run) else { return nil }
                guard runPermit.authorize(), !Task.isCancelled else { throw NativeRuntimeError.cancelled }
                let data = try JSONSerialization.data(withJSONObject: ["status": report.rawValue,
                    "message": report.message], options: [.sortedKeys])
                return NativeBrowserToolResult(success: false, output: String(decoding: data, as: UTF8.self),
                    permit: runPermit, outcomeStatus: interrupted ? .unknown : .failed)
            }
            if let report = try await rendererReport(interrupted: false) { return report }
            let contextID = try session.installBrowserTransferReviewContext(reviewContext, for: run)
            defer { session.removeBrowserTransferReviewContext(contextID) }
            let previousRequestID = session.agentTransferSource?.requestID
            do {
                let result = try await executeAction(call)
                if let report = try await rendererReport(interrupted: true) { return report }
                if let source = session.agentTransferSource, source.requestID != previousRequestID {
                    do { try await session.waitForBrowserAgentTransfer(source) }
                    catch NativeBrowserAuthority.Failure.userHasControl {
                        let data = try JSONSerialization.data(withJSONObject: ["status": "userHasControl",
                            "message": "User has control. Wait for handback before taking a fresh snapshot."], options: [.sortedKeys])
                        return NativeBrowserToolResult(success: false, output: String(decoding: data, as: UTF8.self), permit: runPermit)
                    }
                }
                if let report = try await rendererReport(interrupted: true) { return report }
                return result
            } catch {
                if let report = try await rendererReport(interrupted: true) { return report }
                throw error
            }
        }
    }

    @MainActor fileprivate init(transferApprovalOwner: NativeBrowserAuthority.TransferApprovalOwner,
                                existing: NativeBrowserSendTarget?,
                                consent: @MainActor (NativeBrowserPublicationPermit) -> NativeBrowserNavigationConsent,
                                tabs: NativeBrowserAgentTabController? = nil,
                                open: @escaping @MainActor @Sendable () throws -> LocalPreviewSession) throws {
        // The wire shape requires an origin before the browser opens. This
        // reserved value is not a document observation and is never displayed.
        let config = try NativeBrowserConfiguration(grantID: UUID().uuidString.lowercased(), origin: "https://browser.invalid",
            tools: ["browser_open"] + NativeBrowserToolLimits.scopedTools, tabScoped: true)
        let runPermit = NativeBrowserPublicationPermit.opening()
        let deferred = NativeBrowserOpening(permit: runPermit, approvalOwner: transferApprovalOwner,
                                           existing: existing, consent: consent(runPermit), tabs: tabs, open: open)
        configuration = config
        permit = runPermit
        currentActivityOrigin = { deferred.observedOrigin }
        lifetime = NativeBrowserRunLifetime(permit: runPermit) { deferred.cancel() }
        chatHistoryBridge = nil
        attachRendererHistory = { history in deferred.history = history }
        executeBody = { call, transferReview in
            try await deferred.execute(call, transferReview: transferReview)
        }
    }

    @MainActor func toolActivityPath(for toolName: String) -> String {
        guard permit.authorize(), toolName != "browser_open", toolName != "browser_navigate" else { return "" }
        return currentActivityOrigin() ?? ""
    }

    @MainActor fileprivate static func observedOrigin(in session: LocalPreviewSession) -> String? {
        guard session.isBrowserAgentVisible(), session.browserAuthority.documentID != nil,
              !session.webView.isLoading, let url = session.browserAuthority.documentURL,
              session.webView.url == url else { return nil }
        return NativeBrowserAuthority.origin(of: url)
    }

    func execute(_ call: NativeBrowserToolCall, transferReview: NativeBrowserTransferReviewContext? = nil) async throws -> NativeBrowserToolResult {
        guard permit.authorize(), !Task.isCancelled else { throw NativeRuntimeError.cancelled }
        try call.validate(configuration: configuration)
        return try await executeBody(call, transferReview)
    }
    /// Synchronous revocation precedes task cancellation/renderer callback join.
    func cancel() { lifetime.cancel() }
    @MainActor private init(copying original: NativeBrowserRunBinding, history: NativeBrowserChatHistoryBridge) {
        configuration = original.configuration; permit = original.permit; lifetime = original.lifetime
        executeBody = original.executeBody; chatHistoryBridge = history
        attachRendererHistory = original.attachRendererHistory
        currentActivityOrigin = original.currentActivityOrigin
        attachRendererHistory(history)
    }

    @MainActor func withChatHistoryBridge(_ history: NativeBrowserChatHistoryBridge) -> NativeBrowserRunBinding {
        NativeBrowserRunBinding(copying: self, history: history)
    }

    private struct ActionReceipt: Encodable {
        let status = "submitted"
        let documentId: String
        let inspectAgain = true
    }

    private struct NavigationReceipt: Encodable {
        let status = "submitted"
        let documentId: String
        let url: String
        let navigationMayFollow = true
    }

    private struct UploadReceipt: Encodable {
        let status = "fileSelected"
        let documentId: String
        let ref: String
    }

    private struct ClickReceipt: Encodable {
        let status = "submitted"
        let documentId: String
        let ref: String
        let navigationMayFollow = true
    }

    private struct WaitReceipt: Encodable {
        let status: String
        let documentId: String
        let inspectAgain = true
    }
}

enum NativeBrowserAgentTabError: Error, Equatable, Sendable {
    case tabLimitReached
    case foreignTab
    case closedTab

    static let limitMessage = "Four agent tabs are open. Close one of your tabs or navigate in one."
}

struct NativeBrowserAgentTabEntry: Equatable, Sendable {
    let tabID: UUID
    let title: String
    let url: String?
    let isCurrent: Bool
    let isPersonOwned: Bool
}

@MainActor struct NativeBrowserAgentTabController {
    let openTab: @MainActor @Sendable (_ newTab: Bool) throws -> LocalPreviewSession
    let listTabs: @MainActor @Sendable () -> [NativeBrowserAgentTabEntry]
    let selectTab: @MainActor @Sendable (_ tabID: UUID) throws -> LocalPreviewSession
    let closeTab: @MainActor @Sendable (_ tabID: UUID) throws -> LocalPreviewSession?
    let isTabOpen: @MainActor @Sendable (_ tabID: UUID) -> Bool
}

/// The agent may open pages in its current tab or in a new tab (up to 4 agent
/// tabs per chat) and list, switch between, or close only its own tabs.
@MainActor private final class NativeBrowserOpening {
    private let permit: NativeBrowserPublicationPermit
    private let approvalOwner: NativeBrowserAuthority.TransferApprovalOwner
    private let existing: NativeBrowserSendTarget?
    private let consent: NativeBrowserNavigationConsent
    private let tabs: NativeBrowserAgentTabController?
    private let open: @MainActor @Sendable () throws -> LocalPreviewSession
    private var session: LocalPreviewSession?
    private var binding: NativeBrowserRunBinding?
    var history: NativeBrowserChatHistoryBridge?

    init(permit: NativeBrowserPublicationPermit, approvalOwner: NativeBrowserAuthority.TransferApprovalOwner,
         existing: NativeBrowserSendTarget?, consent: NativeBrowserNavigationConsent,
         tabs: NativeBrowserAgentTabController? = nil,
         open: @escaping @MainActor @Sendable () throws -> LocalPreviewSession) {
        self.permit = permit
        self.approvalOwner = approvalOwner
        self.existing = existing
        self.consent = consent
        self.tabs = tabs
        self.open = open
    }

    var observedOrigin: String? {
        if let session { return NativeBrowserRunBinding.observedOrigin(in: session) }
        return binding?.toolActivityPath(for: "browser_snapshot")
    }

    private func mapOpenError(_ error: Error) throws -> NativeBrowserToolResult {
        switch error {
        case NativeBrowserAgentTabError.tabLimitReached:
            return .init(success: false, output: NativeBrowserAgentTabError.limitMessage, permit: permit)
        case NativeBrowserAgentTabError.closedTab:
            return .init(success: false, output: "That browser tab was closed and is no longer open.", permit: permit)
        case NativeBrowserAgentTabError.foreignTab:
            return .init(success: false, output: "That tab is not an agent tab for this chat.", permit: permit)
        case WorkspaceLayoutError.paneLimitReached:
            return .init(success: false, output: "Close a pane to open the browser.", permit: permit)
        case NativeBrowserAuthority.Failure.busy:
            return .init(success: false, output: "Wait for the current browser action to finish.", permit: permit)
        case NativeBrowserAuthority.Failure.userHasControl:
            return .init(success: false, output: "Hand back browser control to open the page.", permit: permit)
        case NativeBrowserAuthority.Failure.unavailable:
            return .init(success: false, output: "The browser is unavailable right now.", permit: permit)
        default:
            throw error
        }
    }

    private func encodeJSON(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func openOrReuse(url: URL, search: String?, newTab: Bool, inspectAgain: Bool) async throws -> NativeBrowserToolResult {
        guard case .success = LocalPreviewURLPolicy.validate(url),
              await consent.authorize(url, opening: true, search: search) else {
            return .init(success: false, output: "The browser was not opened.", permit: permit)
        }
        guard permit.authorize(), !Task.isCancelled else {
            throw NativeRuntimeError.cancelled
        }
        binding?.cancel()
        binding = nil
        let opened: LocalPreviewSession
        do {
            if let tabs {
                opened = try tabs.openTab(newTab)
            } else {
                opened = try open()
            }
        } catch {
            return try mapOpenError(error)
        }
        guard permit.authorize(), !Task.isCancelled else {
            throw NativeRuntimeError.cancelled
        }
        opened.agentNavigationConsent = consent
        opened.navigate(to: url.absoluteString, asAgent: true)
        session = opened
        var receipt: [String: Any] = ["status": "opened", "tabId": opened.paneID.uuidString.lowercased()]
        if inspectAgain { receipt["inspectAgain"] = true }
        return .init(success: true, output: try encodeJSON(receipt), permit: permit)
    }

    func execute(_ call: NativeBrowserToolCall, transferReview: NativeBrowserTransferReviewContext?) async throws -> NativeBrowserToolResult {
        guard permit.authorize(), !Task.isCancelled else { throw NativeRuntimeError.cancelled }

        if call.toolName == "browser_open" {
            let url: URL
            if let address = call.arguments.url, let parsed = URL(string: address) {
                url = parsed
            } else if let query = call.arguments.text {
                url = try BrowserSearchEngine.current.search(for: query).get()
            } else {
                throw NativeRuntimeError.malformedResponse
            }
            return try await openOrReuse(url: url, search: call.arguments.text, newTab: call.arguments.newTab == true, inspectAgain: false)
        }

        if call.toolName == "browser_tabs" {
            guard let tabs, let action = call.arguments.action else {
                return .init(success: false, output: "Browser tab management is unavailable right now.", permit: permit)
            }
            switch action {
            case "list":
                let entries = tabs.listTabs().map { entry -> [String: Any] in
                    var dict: [String: Any] = [
                        "tabId": entry.tabID.uuidString.lowercased(),
                        "title": entry.title.utf8.count <= 1_024 ? entry.title : "Browser tab",
                        "current": entry.isCurrent,
                        "owner": entry.isPersonOwned ? "person" : "agent",
                    ]
                    if let url = entry.url { dict["url"] = url }
                    return dict
                }
                var payload: [String: Any] = ["status": "listed", "tabs": entries]
                if let docID = call.arguments.documentId { payload["documentId"] = docID }
                return .init(success: true, output: try encodeJSON(payload), permit: permit)
            case "new":
                guard let raw = call.arguments.url, let url = URL(string: raw) else {
                    throw NativeRuntimeError.malformedResponse
                }
                return try await openOrReuse(url: url, search: nil, newTab: true, inspectAgain: true)
            case "select":
                guard let rawID = call.arguments.tabId, let targetID = UUID(uuidString: rawID) else {
                    throw NativeRuntimeError.malformedResponse
                }
                guard permit.authorize(), !Task.isCancelled else { throw NativeRuntimeError.cancelled }
                let selected: LocalPreviewSession
                do {
                    selected = try tabs.selectTab(targetID)
                } catch {
                    return try mapOpenError(error)
                }
                guard permit.authorize(), !Task.isCancelled else {
                    binding?.cancel()
                    binding = nil
                    throw NativeRuntimeError.cancelled
                }
                binding?.cancel()
                binding = nil
                session = selected
                selected.agentNavigationConsent = consent
                return .init(success: true, output: try encodeJSON([
                    "status": "selected",
                    "tabId": selected.paneID.uuidString.lowercased(),
                    "inspectAgain": true,
                ]), permit: permit)
            case "close":
                guard let rawID = call.arguments.tabId, let targetID = UUID(uuidString: rawID) else {
                    throw NativeRuntimeError.malformedResponse
                }
                guard permit.authorize(), !Task.isCancelled else { throw NativeRuntimeError.cancelled }
                let remaining: LocalPreviewSession?
                do {
                    remaining = try tabs.closeTab(targetID)
                } catch {
                    return try mapOpenError(error)
                }
                guard permit.authorize(), !Task.isCancelled else { throw NativeRuntimeError.cancelled }
                binding?.cancel()
                binding = nil
                session = remaining
                var receipt: [String: Any] = [
                    "status": "closed",
                    "tabId": targetID.uuidString.lowercased(),
                    "inspectAgain": true,
                ]
                if let remaining { receipt["activeTabId"] = remaining.paneID.uuidString.lowercased() }
                return .init(success: true, output: try encodeJSON(receipt), permit: permit)
            default:
                throw NativeRuntimeError.malformedResponse
            }
        }

        if let activeSession = session, let tabs, !tabs.isTabOpen(activeSession.paneID) {
            binding?.cancel()
            binding = nil
            session = nil
            return .init(success: false, output: "The active browser tab was closed. Open a page or switch to another open tab.", permit: permit)
        }

        if binding == nil {
            if let session {
                let deadline = ContinuousClock.now.advanced(by: .seconds(12))
                while !session.canAllowBrowserAgent && ContinuousClock.now < deadline {
                    guard permit.authorize() else { throw NativeRuntimeError.cancelled }
                    try await Task.sleep(for: .milliseconds(40))
                }
                guard permit.authorize(), !Task.isCancelled else { throw NativeRuntimeError.cancelled }
                if let tabs, !tabs.isTabOpen(session.paneID) {
                    self.session = nil
                    return .init(success: false, output: "The active browser tab was closed. Open a page or switch to another open tab.", permit: permit)
                }
                guard session.isBrowserAgentVisible(), session.canAllowBrowserAgent else {
                    return .init(success: false, output: "The browser page is still loading or is no longer visible.", permit: permit)
                }
                if binding == nil {
                    try session.allowBrowserAgentOnCurrentSite(tabScoped: true)
                    let granted = try NativeBrowserRunBinding(session: session, transferApprovalOwner: approvalOwner,
                                                              prerequisite: permit, navigationConsent: consent)
                    binding = history.map { granted.withChatHistoryBridge($0) } ?? granted
                }
            } else if let existing {
                let granted = try existing.bind(consent: consent, prerequisite: permit)
                binding = history.map { granted.withChatHistoryBridge($0) } ?? granted
            } else {
                return .init(success: false, output: "Call browser_open first.", permit: permit)
            }
        }
        guard let activeBinding = binding else { throw NativeRuntimeError.cancelled }
        let scoped = NativeBrowserToolCall(callID: call.callID, grantID: activeBinding.configuration.grantId,
                                           toolName: call.toolName, arguments: call.arguments)
        let result = try await activeBinding.execute(scoped, transferReview: transferReview)
        if session == nil, call.toolName == "browser_navigate", !result.success, result.outcomeStatus == .failed {
            activeBinding.cancel()
            binding = nil
        }
        return result
    }

    func cancel() {
        consent.cancel()
        binding?.cancel()
        binding = nil
    }
}

private final class NativeBrowserRunLifetime: @unchecked Sendable {
    let permit: NativeBrowserPublicationPermit
    private let lock = NSLock()
    private var cancelled = false
    private let cleanup: @MainActor @Sendable () -> Void
    init(permit: NativeBrowserPublicationPermit, cleanup: @escaping @MainActor @Sendable () -> Void) {
        self.permit = permit; self.cleanup = cleanup
    }
    func cancel() {
        // Fence immediately on any executor; the native owner dismisses its
        // exact run's dialog on MainActor so WebKit can then unwind and drain.
        permit.revoke()
        let first = lock.withLock {
            guard !cancelled else { return false }
            cancelled = true
            return true
        }
        guard first else { return }
        let cleanup = cleanup
        Task { @MainActor in cleanup() }
    }
    deinit { cancel() }
}
