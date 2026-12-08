import Foundation
import CryptoKit

/// Native admission intent, never a vendor field or a source of tool authority.
enum NativeSubscriptionRequestPurpose: Equatable, Sendable {
    case summary
    case archiveConversation(NativeSubscriptionHistoryEvidence)
}

/// The immutable request owns the transcript. Only mandatory receipt bytes are
/// retained separately so a serializer cannot silently lose the planner's facts.
struct NativeSubscriptionHistoryEvidence: Equatable, Sendable {
    fileprivate struct Receipt: Equatable, Sendable {
        let historyIndex: Int
        let count: Int
        let utf8: Data
    }
    fileprivate let requestID: String
    fileprivate let historyDigest: Data
    fileprivate let receipt: Receipt?
    var mandatoryReceiptCount: Int { receipt?.count ?? 0 }

    fileprivate init(requestID: String, historyDigest: Data, receipt: Receipt?) {
        self.requestID = requestID
        self.historyDigest = historyDigest
        self.receipt = receipt
    }
}

enum NativeSubscriptionRequestContract {
    static let maximumSummaryOutputBytes = 8_192
    static let summaryTargetOutputTokens = 1_024
    static let maximumSummaryAdmissions = 4
    static let preparationTimeout: Duration = .seconds(240)

    /// An explicit smaller request limit is respected. This is an application
    /// planning value, not a claim that subscription APIs enforce token caps.
    static func summaryOutputTokens(requestedLimit: Int = summaryTargetOutputTokens) throws -> Int {
        guard (64...4_096).contains(requestedLimit) else {
            throw NativeRuntimeError.invalidRequest("The summary output limit is invalid.")
        }
        return min(requestedLimit, summaryTargetOutputTokens)
    }

    static func summaryRequest(
        requestID: String = UUID().uuidString.lowercased(), prompt: String,
        history: [NativeChatHistoryMessage], configuration: NativeModelConfiguration,
        timeout: Duration, maximumOutputTokens: Int = summaryTargetOutputTokens
    ) throws -> NativeRuntimeGenerateRequest {
        guard configuration.provider.kind.isSubscription, configuration.apiKey == nil else {
            throw NativeRuntimeError.unsafeCapabilities
        }
        return try NativeRuntimeGenerateRequest(requestID: requestID, prompt: prompt,
            history: history, provider: configuration.provider, timeout: timeout,
            maximumOutputTokens: summaryOutputTokens(requestedLimit: maximumOutputTokens),
            subscriptionConnectionID: configuration.subscriptionConnectionID,
            subscriptionPurpose: .summary, reasoningEffort: configuration.reasoningEffort)
    }

    static func folderPurpose(
        requestID: String, history: [NativeChatHistoryMessage],
        expectation: NativeRuntimeCriticalStateExpectation? = nil
    ) throws -> NativeSubscriptionRequestPurpose {
        let receipt: NativeSubscriptionHistoryEvidence.Receipt?
        if let expectation {
            guard expectation.matches(history) else { throw invalidEvidence() }
            receipt = .init(historyIndex: expectation.historyIndex, count: expectation.receiptCount,
                            utf8: Data(history[expectation.historyIndex].content.utf8))
        } else {
            receipt = nil
        }
        return .archiveConversation(.init(requestID: requestID,
            historyDigest: try historyDigest(history), receipt: receipt))
    }

    static func validate(_ request: NativeRuntimeGenerateRequest) throws {
        if request.provider.kind.isSubscription, request.attachmentPublication?.isCurrent == false {
            throw NativeRuntimeError.cancelled
        }
        guard let purpose = request.subscriptionPurpose else { return }
        guard request.provider.kind.isSubscription, request.subscriptionConnectionID != nil,
              request.inferenceProfile == nil, request.contextPolicy == nil,
              request.criticalStateExpectation == nil, request.expandedFrameAuthorization == nil,
              request.maximumTurnOutputTokens == nil, request.apiKey == nil,
              request.workspace == nil, request.fileAssistance == nil else {
            throw NativeRuntimeError.unsafeCapabilities
        }
        switch purpose {
        case .summary:
            guard request.browserBinding == nil, request.maximumOutputTokens <= summaryTargetOutputTokens else {
                throw NativeRuntimeError.invalidRequest("The summary output limit is invalid.")
            }
        case .archiveConversation(let evidence):
            guard evidence.requestID == request.requestID,
                  evidence.historyDigest == (try historyDigest(request.history)) else { throw invalidEvidence() }
            if let receipt = evidence.receipt {
                guard (1...512).contains(receipt.count), !receipt.utf8.isEmpty,
                      request.history.indices.contains(receipt.historyIndex),
                      request.history[receipt.historyIndex].role == .assistant,
                      request.history[receipt.historyIndex].content.utf8.elementsEqual(receipt.utf8) else {
                    throw invalidEvidence()
                }
                var copies = occurrences(of: receipt.utf8,
                    in: Data(try NativeSubscriptionAttachmentAdmission.prompt(request).utf8))
                for message in request.history {
                    copies += occurrences(of: receipt.utf8, in: Data(message.content.utf8))
                    guard copies <= 1 else { throw invalidEvidence() }
                }
                guard copies == 1 else { throw invalidEvidence() }
            }
        }
    }

    /// Call with the *decoded serialized payload*, not a second projection.
    /// This proves the adapter's bytes, not the provider's internal prompt.
    static func validateSerializedConversation(
        _ request: NativeRuntimeGenerateRequest,
        history: [NativeChatHistoryMessage], prompt: String
    ) throws {
        guard request.provider.kind.isSubscription else { throw NativeRuntimeError.unsafeCapabilities }
        try validate(request)
        guard history.count == request.history.count,
              prompt.utf8.elementsEqual(try NativeSubscriptionAttachmentAdmission.prompt(request).utf8) else { throw invalidEvidence() }
        for (actual, expected) in zip(history, request.history) {
            guard actual.role == expected.role,
                  actual.content.utf8.elementsEqual(expected.content.utf8) else { throw invalidEvidence() }
        }
    }

    private static func occurrences(of needle: Data, in data: Data) -> Int {
        var count = 0
        var start = data.startIndex
        while start < data.endIndex, let range = data.range(of: needle, in: start..<data.endIndex) {
            count += 1
            if count > 1 { return count }
            start = range.lowerBound + 1
        }
        return count
    }

    private static func historyDigest(_ history: [NativeChatHistoryMessage]) throws -> Data {
        struct Envelope: Encodable {
            let domain = "fusion.native-subscription-history"
            let version = 1
            let messages: [NativeChatHistoryMessage]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return Data(SHA256.hash(data: try encoder.encode(Envelope(messages: history))))
    }

    private static func invalidEvidence() -> NativeRuntimeError {
        .invalidRequest("Subscription conversation evidence could not be verified.")
    }
}
