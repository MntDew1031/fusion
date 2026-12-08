import CryptoKit
import CoreFoundation
import Foundation

/// Vendor-reported last-turn usage against the reported model window. This is
/// descriptive telemetry, not a remaining-context or admission calculation.
struct NativeCodexContextUsage: Equatable, Sendable {
    let lastTotalTokens: UInt64
    let modelContextWindow: UInt64

    static func decode(_ frame: Data, threadID: String, turnID: String) -> Self? {
        guard frame.count <= NativeCodexProtocol.maximumFrameBytes,
              let root = try? JSONSerialization.jsonObject(with: frame) as? [String: Any],
              root["method"] as? String == "thread/tokenUsage/updated",
              let params = root["params"] as? [String: Any] else { return nil }
        return decode(params: params, threadID: threadID, turnID: turnID)
    }

    static func decode(params: [String: Any], threadID: String, turnID: String) -> Self? {
        guard Set(params.keys) == ["threadId", "turnId", "tokenUsage"],
              params["threadId"] as? String == threadID,
              params["turnId"] as? String == turnID,
              let usage = params["tokenUsage"] as? [String: Any],
              Set(usage.keys) == ["total", "last", "modelContextWindow"],
              let total = usage["total"] as? [String: Any],
              let last = usage["last"] as? [String: Any],
              let window = integer(usage["modelContextWindow"]), window > 0,
              let cumulative = tokens(total), let recent = tokens(last),
              cumulative >= recent, recent <= window else { return nil }
        return .init(lastTotalTokens: recent, modelContextWindow: window)
    }

    private static func tokens(_ value: [String: Any]) -> UInt64? {
        let names = ["totalTokens", "inputTokens", "cachedInputTokens", "cacheWriteInputTokens",
                     "outputTokens", "reasoningOutputTokens"]
        guard Set(value.keys) == Set(names),
              names.allSatisfy({ integer(value[$0]) != nil }) else { return nil }
        return integer(value["totalTokens"])
    }

    private static func integer(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              "cCsSiIlLqQ".contains(String(cString: number.objCType)),
              (0...1_000_000_000).contains(number.int64Value) else { return nil }
        return number.uint64Value
    }
}

/// Descriptive native metadata only. Never retained as model context or authority.
struct NativeSubscriptionEvidenceToken: Equatable, Sendable {
    let utf8SHA256: String
    let display: String?

    init(_ value: String) {
        utf8SHA256 = SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.[]".utf8)
        display = !value.isEmpty && value.utf8.count <= 128 && value.utf8.allSatisfy(allowed.contains) ? value : nil
    }

    var label: String { display ?? "SHA256 " + utf8SHA256 }
}

enum NativeSubscriptionEvidenceEffort: Equatable, Sendable {
    case providerDefault
    case explicit(NativeSubscriptionEvidenceToken)

    init(_ value: String?) { self = value.map { .explicit(.init($0)) } ?? .providerDefault }
    var label: String { switch self { case .providerDefault: "Provider default"; case .explicit(let token): token.label } }
}

enum NativeSubscriptionWriteOutcome: Equatable, Sendable {
    case notAttempted, attemptedOutcomeUnknown, completedLocally
    var label: String {
        switch self {
        case .notAttempted: "Not attempted"
        case .attemptedOutcomeUnknown: "Attempted; outcome unknown"
        case .completedLocally: "Completed locally; backend receipt not established"
        }
    }
}

enum NativeSubscriptionDispatchPurpose: Equatable, Sendable { case conversation, archiveSummary }

struct NativeSubscriptionDispatchIdentity: Equatable, Sendable {
    let requestID: String
    let provider: NativeLocalProviderKind
    let purpose: NativeSubscriptionDispatchPurpose
    let connectionSHA256: String?
    let selectedModel: NativeSubscriptionEvidenceToken
    let requestedEffort: NativeSubscriptionEvidenceEffort

    static func capture(_ request: NativeRuntimeGenerateRequest) -> Self? {
        guard request.provider.kind.isSubscription else { return nil }
        return .init(requestID: request.requestID, provider: request.provider.kind,
            purpose: request.isSubscriptionSummary ? .archiveSummary : .conversation,
            connectionSHA256: request.subscriptionConnectionID.map {
                NativeSubscriptionEvidenceToken("fusion.subscription.connection.v1\0" + $0).utf8SHA256
            }, selectedModel: .init(request.provider.modelId), requestedEffort: .init(request.reasoningEffort))
    }
}

struct NativeSubscriptionDispatchSnapshot: Equatable, Sendable {
    let identity: NativeSubscriptionDispatchIdentity
    let serializedModel: NativeSubscriptionEvidenceToken?
    let serializedEffort: NativeSubscriptionEvidenceEffort?
    let metadataInconsistent: Bool
    let modelWrite: NativeSubscriptionWriteOutcome
    let inputWrite: NativeSubscriptionWriteOutcome
    let claudeIgnoredMetadataCount: Int
    let codexContextUsage: NativeCodexContextUsage?

    var accounting: NativeRuntimeContextAccountingSnapshot {
        .init(requestID: identity.requestID, policy: nil, progress: nil, charges: [],
              finalReceipt: .notRequested, isFrozen: false, subscriptionDispatch: self)
    }
}

/// Last Send only. Rows are registered from prepared handles, never inferred
/// from admission counts. A failed preparation can therefore have no row.
struct NativeSubscriptionDispatchGroup: Equatable, Sendable {
    let id: UUID
    let threadID: UUID?
    let selectionGeneration: UInt64
    var rows: [NativeSubscriptionDispatchSnapshot] = []
    var summaryAdmissions = 0
}

/// Passive observations of one existing prepared reservation. No callbacks,
/// transport admission, cancellation, or request payloads are owned here.
final class NativeSubscriptionDispatchRecord: @unchecked Sendable {
    enum WriteStage { case model, input }
    let identity: NativeSubscriptionDispatchIdentity
    private let lock = NSLock()
    private var model: NativeSubscriptionEvidenceToken?
    private var effort: NativeSubscriptionEvidenceEffort?
    private var inconsistent = false
    private var modelWrite: NativeSubscriptionWriteOutcome = .notAttempted
    private var inputWrite: NativeSubscriptionWriteOutcome = .notAttempted
    private var claudeIgnoredMetadataCount = 0
    private var codexContextUsage: NativeCodexContextUsage?

    init(identity: NativeSubscriptionDispatchIdentity) { self.identity = identity }
    static func capture(_ request: NativeRuntimeGenerateRequest) -> NativeSubscriptionDispatchRecord? {
        NativeSubscriptionDispatchIdentity.capture(request).map { .init(identity: $0) }
    }
    var snapshot: NativeSubscriptionDispatchSnapshot {
        lock.withLock {
            .init(identity: identity, serializedModel: model, serializedEffort: effort,
                  metadataInconsistent: inconsistent, modelWrite: modelWrite, inputWrite: inputWrite,
                  claudeIgnoredMetadataCount: claudeIgnoredMetadataCount,
                  codexContextUsage: inconsistent ? nil : codexContextUsage)
        }
    }
    func observeCodexUsage(_ frame: Data, threadID: String, turnID: String) {
        observeCodexUsage(NativeCodexContextUsage.decode(frame, threadID: threadID, turnID: turnID))
    }
    func observeCodexUsage(_ usage: NativeCodexContextUsage?) {
        lock.withLock {
            guard identity.provider == .codex, !inconsistent,
                  model != nil, effort != nil,
                  modelWrite == .completedLocally, inputWrite == .completedLocally else { return }
            codexContextUsage = usage
        }
    }
    func observeClaudeIgnoredMetadata(_ count: Int) {
        lock.withLock {
            guard identity.provider == .claude else { return }
            let remaining = NativeClaudeWorkspaceDiagnostic.IgnoredMetadata.maximumKeysPerRun - claudeIgnoredMetadataCount
            claudeIgnoredMetadataCount += max(0, min(count, remaining))
        }
    }
    func observeClaudeArguments(_ arguments: [String]) {
        func value(_ flag: String, required: Bool) -> (String?, Bool) {
            let indices = arguments.indices.filter { arguments[$0] == flag }
            guard indices.count == 1, let index = indices.first, arguments.indices.contains(index + 1) else {
                return (nil, !required && indices.isEmpty)
            }
            return (arguments[index + 1], true)
        }
        let selected = value("--model", required: true), reasoning = value("--effort", required: false)
        lock.withLock {
            guard identity.provider == .claude, selected.1, reasoning.1,
                  let raw = selected.0, model == nil, effort == nil else { inconsistent = true; return }
            model = .init(raw); effort = .init(reasoning.0)
            if model != identity.selectedModel || effort != identity.requestedEffort { inconsistent = true }
        }
    }
    func observeCodexFrame(_ frame: Data) {
        // Existing transports bound their frame before this observation. Never
        // retain the decoded object or any transcript/input field.
        guard frame.count <= NativeCodexProtocol.maximumFrameBytes,
              let object = try? JSONSerialization.jsonObject(with: frame) as? [String: Any],
              let method = object["method"] as? String,
              method == "thread/start" || method == "turn/start" else { return }
        lock.withLock {
            guard identity.provider == .codex, let params = object["params"] as? [String: Any] else {
                inconsistent = true; return
            }
            if method == "thread/start" {
                guard model == nil, let raw = params["model"] as? String else { inconsistent = true; return }
                model = .init(raw)
            } else {
                guard effort == nil else { inconsistent = true; return }
                if let raw = params["effort"] {
                    guard let raw = raw as? String else { inconsistent = true; return }
                    effort = .explicit(.init(raw))
                } else { effort = .providerDefault }
                if effort != identity.requestedEffort { inconsistent = true }
            }
        }
    }
    func willWrite(_ stage: WriteStage) {
        lock.withLock {
            switch stage {
            case .model:
                if modelWrite != .notAttempted { inconsistent = true }
                modelWrite = .attemptedOutcomeUnknown
            case .input:
                if inputWrite != .notAttempted { inconsistent = true }
                inputWrite = .attemptedOutcomeUnknown
            }
        }
    }
    func didWrite(_ stage: WriteStage) {
        lock.withLock {
            switch stage {
            case .model:
                if modelWrite != .attemptedOutcomeUnknown { inconsistent = true }
                modelWrite = .completedLocally
            case .input:
                if inputWrite != .attemptedOutcomeUnknown { inconsistent = true }
                inputWrite = .completedLocally
            }
        }
    }
}
