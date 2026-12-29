import CryptoKit
import Foundation

/// Host-observed facts only. Assistant prose and child-process termination are
/// never evidence that a tool succeeded or that the model received its result.
public enum NativeChatToolOutcomeStatus: String, Codable, Sendable {
    case completed, failed, denied, cancelled, unknown
}

public enum NativeChatToolDelivery: String, Codable, Sendable {
    case pending, delivered, notDelivered, uncertain
}

/// Browser receipts retain the complete bounded observation; workspace tools
/// retain their existing excerpts. These names are also the runtime allowlist.
public enum NativeChatBrowserToolHistory {
    public static let toolNames = ["browser_snapshot", "browser_open", "browser_click", "browser_fill", "browser_select_option", "browser_navigate", "browser_scroll", "browser_navigate_back", "browser_navigate_forward", "browser_reload", "browser_wait", "browser_drag", "browser_fill_form", "browser_find", "browser_handle_dialog", "browser_hover", "browser_mouse_wheel", "browser_press_key", "browser_resize", "browser_tabs", "browser_take_screenshot", "browser_type", "browser_wait_for", "browser_upload"]
    public static let maximumOutputBytes = 65_536
    public static let maximumOutputBytesPerExecution = 524_288
}

public struct NativeChatToolOutput: Codable, Equatable, Sendable {
    public static let maximumExcerptBytes = 2_048
    public let excerpt: String
    public let sha256: Data
    public let totalByteCount: Int
    public let sourceTruncated: Bool
    public var isTruncated: Bool { excerpt.utf8.count < totalByteCount }

    /// The digest describes the exact observed UTF-8 bytes, not the excerpt.
    /// This is bounded retained user content, not a secret-redaction guarantee.
    public init(observedUTF8 text: String, sourceTruncated: Bool = false) {
        self.init(observedUTF8: text, sourceTruncated: sourceTruncated, maximumBytes: Self.maximumExcerptBytes)
    }

    public init(browserObservedUTF8 text: String) throws {
        guard text.utf8.count <= NativeChatBrowserToolHistory.maximumOutputBytes else {
            throw NativeChatLibraryError.invalidExecution
        }
        self.init(observedUTF8: text, sourceTruncated: false,
                  maximumBytes: NativeChatBrowserToolHistory.maximumOutputBytes)
    }

    private init(observedUTF8 text: String, sourceTruncated: Bool, maximumBytes: Int) {
        self.sourceTruncated = sourceTruncated
        let data = Data(text.utf8)
        var end = min(data.count, maximumBytes)
        while end > 0 && String(data: data.prefix(end), encoding: .utf8) == nil { end -= 1 }
        excerpt = String(data: data.prefix(end), encoding: .utf8) ?? ""
        sha256 = Data(SHA256.hash(data: data))
        totalByteCount = data.count
    }

    private enum CodingKeys: String, CodingKey { case excerpt, sha256, totalByteCount, sourceTruncated }
    public init(from decoder: Decoder) throws {
        try rejectToolHistoryKeys(decoder, allowed: ["excerpt", "sha256", "totalByteCount", "sourceTruncated"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        excerpt = try values.decode(String.self, forKey: .excerpt)
        sha256 = try values.decode(Data.self, forKey: .sha256)
        totalByteCount = try values.decode(Int.self, forKey: .totalByteCount)
        sourceTruncated = try values.decode(Bool.self, forKey: .sourceTruncated)
        guard excerpt.utf8.count <= NativeChatBrowserToolHistory.maximumOutputBytes, totalByteCount >= excerpt.utf8.count,
              sha256.count == 32 else { throw NativeChatLibraryError.corrupt }
        if !isTruncated, Data(SHA256.hash(data: Data(excerpt.utf8))) != sha256 {
            throw NativeChatLibraryError.corrupt
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.excerpt.utf8.elementsEqual(rhs.excerpt.utf8) && lhs.sha256 == rhs.sha256 &&
            lhs.totalByteCount == rhs.totalByteCount && lhs.sourceTruncated == rhs.sourceTruncated
    }
}

public struct NativeChatToolOutcome: Codable, Equatable, Sendable {
    public let status: NativeChatToolOutcomeStatus
    public let observedAtMilliseconds: Int64
    public let exitCode: Int32?
    public let output: NativeChatToolOutput?
    public let detail: String?

    public init(status: NativeChatToolOutcomeStatus, observedAtMilliseconds: Int64,
                exitCode: Int32? = nil, output: NativeChatToolOutput? = nil, detail: String? = nil) throws {
        guard observedAtMilliseconds >= 0,
              status != .completed || exitCode == nil || exitCode == 0,
              status != .denied || exitCode == nil else {
            throw NativeChatLibraryError.invalidExecution
        }
        guard detail.map({ $0.utf8.count <= 4_096 }) ?? true else { throw NativeChatLibraryError.invalidExecution }
        self.detail = detail
        self.status = status; self.observedAtMilliseconds = observedAtMilliseconds
        self.exitCode = exitCode; self.output = output
    }
    private enum CodingKeys: String, CodingKey { case status, observedAtMilliseconds, exitCode, output, detail }
    public init(from decoder: Decoder) throws {
        try rejectToolHistoryKeys(decoder, allowed: ["status", "observedAtMilliseconds", "exitCode", "output", "detail"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(status: values.decode(NativeChatToolOutcomeStatus.self, forKey: .status),
            observedAtMilliseconds: values.decode(Int64.self, forKey: .observedAtMilliseconds),
            exitCode: values.decodeIfPresent(Int32.self, forKey: .exitCode),
            output: values.decodeIfPresent(NativeChatToolOutput.self, forKey: .output),
            detail: values.decodeIfPresent(String.self, forKey: .detail))
    }
}

// Exact UTF-8 equality prevents canonically equivalent retained text from
// silently substituting different receipt bytes on a duplicate publication.
extension NativeChatToolOutcome {
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.status == rhs.status && lhs.observedAtMilliseconds == rhs.observedAtMilliseconds &&
            lhs.exitCode == rhs.exitCode && lhs.output == rhs.output &&
            lhs.detail.map({ Array($0.utf8) }) == rhs.detail.map({ Array($0.utf8) })
    }
}

public struct NativeChatToolRecord: Codable, Equatable, Identifiable, Sendable {
    public var id: String { "\(executionID.utf8.count):" + executionID + callID }
    public let executionID: String
    public let callID: String
    public let sequence: Int
    public let toolName: String
    public let relativePath: String?
    /// Durable intent precedes dispatch; it does not prove execution began.
    public let requestedAtMilliseconds: Int64
    public let outcome: NativeChatToolOutcome?
    public let delivery: NativeChatToolDelivery
    public let review: NativeChatToolReview?

    public init(executionID: String, callID: String, sequence: Int, toolName: String,
                relativePath: String? = nil, requestedAtMilliseconds: Int64,
                outcome: NativeChatToolOutcome? = nil, delivery: NativeChatToolDelivery = .pending,
                review: NativeChatToolReview? = nil) throws {
        guard NativeChatExecutionRecord.isValidExecutionID(executionID),
              Self.safe(callID, limit: 128), sequence > 0,
              sequence <= NativeChatToolHistory.maximumRecordsPerExecution,
              Self.safe(toolName, limit: 128), requestedAtMilliseconds >= 0,
              outcome.map({ $0.observedAtMilliseconds >= requestedAtMilliseconds }) ?? true,
              delivery == .pending || outcome != nil else { throw NativeChatLibraryError.invalidExecution }
        if let output = outcome?.output {
            let maximum = NativeChatBrowserToolHistory.toolNames.contains(toolName)
                ? NativeChatBrowserToolHistory.maximumOutputBytes : NativeChatToolOutput.maximumExcerptBytes
            guard output.excerpt.utf8.count <= maximum else { throw NativeChatLibraryError.invalidExecution }
        }
        if let relativePath {
            guard Self.safe(relativePath, limit: 1_024), !relativePath.hasPrefix("/"),
                  !relativePath.contains("\\"),
                  (relativePath == "." || relativePath.split(separator: "/", omittingEmptySubsequences: false)
                    .allSatisfy({ !$0.isEmpty && $0 != ".." && $0 != "." })) else {
                throw NativeChatLibraryError.invalidExecution
            }
        }
        if let review {
            guard review.executionID.utf8.elementsEqual(executionID.utf8), review.callID.utf8.elementsEqual(callID.utf8),
                  review.action.toolName == toolName,
                  relativePath.map({ Array($0.utf8) }) == Array(review.action.relativePath.utf8),
                  review.preparedAtMilliseconds >= requestedAtMilliseconds else { throw NativeChatLibraryError.invalidExecution }
        }
        self.review = review
        self.executionID = executionID; self.callID = callID; self.sequence = sequence
        self.toolName = toolName; self.relativePath = relativePath
        self.requestedAtMilliseconds = requestedAtMilliseconds; self.outcome = outcome; self.delivery = delivery
    }

    public static let browserRendererTermination = "native_browser_renderer_termination"
    public static let browserRendererStopped = "The page stopped unexpectedly."
    public static let browserRendererRetryLimit = "The page stopped unexpectedly. No automatic reload was available."

    /// This native observation has no dispatched tool, model delivery, or page data.
    public var isBrowserRendererTermination: Bool {
        toolName == Self.browserRendererTermination &&
        UUID(uuidString: callID) != nil && relativePath == nil && review == nil &&
        delivery == .notDelivered && outcome?.status == .failed &&
        outcome?.output == nil && outcome?.exitCode == nil &&
        [Self.browserRendererStopped, Self.browserRendererRetryLimit].contains(outcome?.detail ?? "")
    }

    public func recording(outcome: NativeChatToolOutcome) throws -> Self {
        if let existing = self.outcome {
            guard existing == outcome else { throw NativeChatLibraryError.staleThread }
            return self
        }
        return try Self(executionID: executionID, callID: callID, sequence: sequence, toolName: toolName,
            relativePath: relativePath, requestedAtMilliseconds: requestedAtMilliseconds,
            outcome: outcome, delivery: delivery, review: review)
    }

    public func resolving(delivery: NativeChatToolDelivery) throws -> Self {
        guard delivery != .pending, self.delivery == .pending || self.delivery == delivery else {
            throw NativeChatLibraryError.staleThread
        }
        return try Self(executionID: executionID, callID: callID, sequence: sequence, toolName: toolName,
            relativePath: relativePath, requestedAtMilliseconds: requestedAtMilliseconds,
            outcome: outcome, delivery: delivery, review: review)
    }

    public func recording(review: NativeChatToolReview) throws -> Self {
        if let existing = self.review {
            guard existing == review else { throw NativeChatLibraryError.staleThread }
            return self
        }
        guard outcome == nil, delivery == .pending, review.disposition == .awaitingDecision else {
            throw NativeChatLibraryError.staleThread
        }
        return try Self(executionID: executionID, callID: callID, sequence: sequence, toolName: toolName,
            relativePath: relativePath, requestedAtMilliseconds: requestedAtMilliseconds,
            outcome: outcome, delivery: delivery, review: review)
    }

    public func resolvingReview(id: UUID, disposition: NativeChatToolReviewDisposition,
                                atMilliseconds: Int64) throws -> Self {
        guard let review, review.id == id,
              disposition != .acceptedForThisAttempt || review.disposition == .acceptedForThisAttempt || outcome == nil else {
            throw NativeChatLibraryError.staleThread
        }
        return try Self(executionID: executionID, callID: callID, sequence: sequence, toolName: toolName,
            relativePath: relativePath, requestedAtMilliseconds: requestedAtMilliseconds,
            outcome: outcome, delivery: delivery,
            review: review.resolving(disposition: disposition, atMilliseconds: atMilliseconds))
    }

    public func validateSuccessor(of previous: Self) throws {
        guard executionID == previous.executionID, callID == previous.callID,
              sequence == previous.sequence, toolName.utf8.elementsEqual(previous.toolName.utf8),
              relativePath.map({ Array($0.utf8) }) == previous.relativePath.map({ Array($0.utf8) }),
              requestedAtMilliseconds == previous.requestedAtMilliseconds else {
            throw NativeChatLibraryError.staleThread
        }
        if let priorReview = previous.review {
            guard let review else { throw NativeChatLibraryError.staleThread }
            try review.validateSuccessor(of: priorReview)
            if priorReview.disposition == .awaitingDecision, review.disposition == .acceptedForThisAttempt {
                guard previous.outcome == nil, outcome == nil else { throw NativeChatLibraryError.staleThread }
            }
        } else if let review {
            guard previous.outcome == nil, previous.delivery == .pending, outcome == nil, delivery == .pending,
                  review.disposition == .awaitingDecision else { throw NativeChatLibraryError.staleThread }
        }
        if previous.outcome != nil { guard outcome == previous.outcome else { throw NativeChatLibraryError.staleThread } }
        if previous.delivery != .pending { guard delivery == previous.delivery else { throw NativeChatLibraryError.staleThread } }
    }

    private static func safe(_ value: String, limit: Int) -> Bool {
        !value.isEmpty && value.utf8.count <= limit && value == value.trimmingCharacters(in: .whitespacesAndNewlines) &&
            !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format }
    }
    private enum CodingKeys: String, CodingKey {
        case executionID, callID, sequence, toolName, relativePath, requestedAtMilliseconds, outcome, delivery, review
    }
    public init(from decoder: Decoder) throws {
        try rejectToolHistoryKeys(decoder, allowed: ["executionID", "callID", "sequence", "toolName", "relativePath", "requestedAtMilliseconds", "outcome", "delivery", "review"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(executionID: values.decode(String.self, forKey: .executionID),
            callID: values.decode(String.self, forKey: .callID), sequence: values.decode(Int.self, forKey: .sequence),
            toolName: values.decode(String.self, forKey: .toolName), relativePath: values.decodeIfPresent(String.self, forKey: .relativePath),
            requestedAtMilliseconds: values.decode(Int64.self, forKey: .requestedAtMilliseconds),
            outcome: values.decodeIfPresent(NativeChatToolOutcome.self, forKey: .outcome),
            delivery: values.decode(NativeChatToolDelivery.self, forKey: .delivery),
            review: values.decodeIfPresent(NativeChatToolReview.self, forKey: .review))
    }
}

public struct NativeChatToolHistory: Codable, Equatable, Sendable {
    // One execution can use all 96 workspace and 48 browser calls.
    public static let maximumRecordsPerExecution = 144
    public static let maximumRecordsPerThread = 512
    public let formatVersion: Int
    public let records: [NativeChatToolRecord]

    public init(records: [NativeChatToolRecord]) throws {
        guard records.count <= Self.maximumRecordsPerThread,
              Set(records.map(\.id)).count == records.count,
              Set(records.compactMap { $0.review?.id }).count == records.filter({ $0.review != nil }).count else {
            throw NativeChatLibraryError.invalidExecution
        }
        var sequences: [String: Int] = [:]
        var browserBytes: [String: Int] = [:]
        for record in records {
            if NativeChatBrowserToolHistory.toolNames.contains(record.toolName) {
                // An admitted intent funds the largest possible receipt before
                // dispatch; completed calls consume only their actual bytes.
                let bytes = record.outcome == nil ? NativeChatBrowserToolHistory.maximumOutputBytes
                    : record.outcome?.output?.totalByteCount ?? 0
                let previous = browserBytes[record.executionID, default: 0]
                guard bytes <= NativeChatBrowserToolHistory.maximumOutputBytesPerExecution - previous else {
                    throw NativeChatLibraryError.invalidExecution
                }
                browserBytes[record.executionID] = previous + bytes
            }
            let next = (sequences[record.executionID] ?? 0) + 1
            guard record.sequence == next else { throw NativeChatLibraryError.invalidExecution }
            sequences[record.executionID] = next
        }
        formatVersion = records.contains(where: { $0.review != nil }) ? 2 : 1; self.records = records
    }
    public func selecting(executionIDs: Set<String>) throws -> Self {
        try Self(records: records.filter { executionIDs.contains($0.executionID) })
    }
    private enum CodingKeys: String, CodingKey { case formatVersion, records }
    public init(from decoder: Decoder) throws {
        try rejectToolHistoryKeys(decoder, allowed: ["formatVersion", "records"])
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let version = try values.decode(Int.self, forKey: .formatVersion)
        guard version == 1 || version == 2 else { throw NativeChatLibraryError.unsupportedSchema }
        try self.init(records: values.decode([NativeChatToolRecord].self, forKey: .records))
        guard version == formatVersion else { throw NativeChatLibraryError.corrupt }
    }
}

func rejectToolHistoryKeys(_ decoder: Decoder, allowed: Set<String>) throws {
    let values = try decoder.container(keyedBy: ToolHistoryKey.self)
    guard Set(values.allKeys.map(\.stringValue)).isSubset(of: allowed) else { throw NativeChatLibraryError.corrupt }
    for key in values.allKeys where try values.decodeNil(forKey: key) { throw NativeChatLibraryError.corrupt }
}
private struct ToolHistoryKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}
