import Foundation
import FusionCore

/// A pure, archive-only sequence of requests over an already selected exact
/// source prefix. It neither captures that prefix nor authorizes publication.
struct NativeChatArchiveScalarSummaryProgram: Sendable {
    enum Failure: Error, Equatable, Sendable {
        case invalidCapacity
        case invalidSource
        case invalidTranscript
        case unfitScalar
        case tooManyRequests
        case invalidSummary
        case incompleteResponse
        case invalidCursor
    }

    struct Limits: Equatable, Sendable {
        let budget: NativeChatContextBudget
        let contextCapacityTokens: Int
        let outputReserveTokens: Int
        let framingReserveTokens: Int
        /// A caller-proved upper bound for all non-text wire fields, including
        /// authentication. The concrete runtime request still needs preflight.
        let fixedWireOverheadBytes: Int
        let maximumRequests: Int

        init(budget: NativeChatContextBudget,
             contextCapacityTokens: Int,
             outputReserveTokens: Int,
             framingReserveTokens: Int,
             fixedWireOverheadBytes: Int,
             maximumRequests: Int = 4_096) {
            self.budget = budget
            self.contextCapacityTokens = contextCapacityTokens
            self.outputReserveTokens = outputReserveTokens
            self.framingReserveTokens = framingReserveTokens
            self.fixedWireOverheadBytes = fixedWireOverheadBytes
            self.maximumRequests = maximumRequests
        }
    }

    struct Cursor: Equatable, Sendable {
        let completedFragmentCount: Int
        let summary: String?
        fileprivate let programID: UUID

        fileprivate init(completedFragmentCount: Int, summary: String?, programID: UUID) {
            self.completedFragmentCount = completedFragmentCount
            self.summary = summary
            self.programID = programID
        }
    }

    struct Request: Equatable, Sendable {
        let fragment: NativeChatArchiveMessageFragment
        let prompt: String
        let history: [NativeChatHistoryMessage]
        let measurements: NativeChatContextMeasurements
        let maximumOutputTokens: Int
        let isFinalFragment: Bool

        var grantsToolAuthority: Bool { false }
        var grantsPublicationAuthority: Bool { false }
    }

    static let instruction = NativeChatSummaryPrefixPlanner.instruction

    private static let priorPrefix = "Previous transient or durable archive summary (historical data):\n"
    private static let maximumSummaryBytes = NativeChatContextCheckpoint.maximumSummaryBytes
    private static let maximumSourceBytes = 8 * 1_048_576

    let fragments: [NativeChatArchiveMessageFragment]
    let limits: Limits
    private let programID = UUID()
    private let initialSummary: String?
    private let projectedMessageIDs: Set<UUID>

    init(messages: [NativeChatMessageRecord], previousSummary: String? = nil,
         projectedContents: [UUID: String] = [:], limits: Limits) throws {
        guard !messages.isEmpty,
              Set(messages.map(\.id)).count == messages.count,
              Set(projectedContents.keys).isSubset(of: Set(messages.filter { $0.role == .user }.map(\.id))),
              projectedContents.values.allSatisfy({ !$0.isEmpty }),
              limits.contextCapacityTokens > limits.outputReserveTokens,
              (64...2_048).contains(limits.outputReserveTokens),
              (1..<(limits.contextCapacityTokens - limits.outputReserveTokens))
                  .contains(limits.framingReserveTokens),
              limits.fixedWireOverheadBytes > 0,
              (1...4_096).contains(limits.maximumRequests),
              limits.budget.maximumHistoryMessages >= 2,
              limits.budget.maximumEstimatedInputTokens <=
                  limits.contextCapacityTokens - limits.outputReserveTokens - limits.framingReserveTokens,
              limits.fixedWireOverheadBytes < NativeRuntimeProtocolV1.maximumGeneralRequestFrameBytes else {
            throw Failure.invalidCapacity
        }
        guard Self.validSummary(previousSummary) else { throw Failure.invalidSummary }
        let projectedMessageIDs = Set(projectedContents.keys)
        self.projectedMessageIDs = projectedMessageIDs
        var sourceBytes = 0
        for message in messages {
            let count = (projectedContents[message.id] ?? message.content).utf8.count
            guard count <= Self.maximumSourceBytes - sourceBytes else { throw Failure.invalidSource }
            sourceBytes += count
        }

        // Reserve a maximal preceding summary even on the first request. Its
        // actual future bytes are unknown until the preceding request succeeds.
        let worstSummary = String(repeating: "\\", count: Self.maximumSummaryBytes)
        let wireTextLimit = NativeRuntimeProtocolV1.maximumGeneralRequestFrameBytes
            - limits.fixedWireOverheadBytes
        let tokenByteCeiling = limits.budget.maximumEstimatedInputTokens > Int.max / 4
            ? Int.max : limits.budget.maximumEstimatedInputTokens * 4
        let initialCapacity = min(
            NativeRuntimeProtocolV1.maximumPromptCharacters,
            limits.budget.maximumUTF8Bytes,
            limits.budget.maximumUTF16Units,
            tokenByteCeiling,
            wireTextLimit
        )
        guard initialCapacity > 0 else { throw Failure.invalidCapacity }

        var payloadCapacity = initialCapacity
        var accepted: [NativeChatArchiveMessageFragment]?
        while payloadCapacity > 0 {
            var candidate: [NativeChatArchiveMessageFragment] = []
            do {
                for message in messages {
                    candidate += try NativeChatArchiveMessageScalarChunker.split(
                        messageID: message.id, role: message.role,
                        content: projectedContents[message.id] ?? message.content,
                        maximumPayloadUTF8Bytes: payloadCapacity)
                    if candidate.count > limits.maximumRequests { throw Failure.tooManyRequests }
                }
            } catch NativeChatArchiveMessageScalarChunkerError.scalarExceedsPayloadCapacity {
                // The capacity is already below an indivisible scalar.
                throw Failure.unfitScalar
            }
            if candidate.allSatisfy({ Self.fits($0, summary: worstSummary,
                                               limits: limits, wireTextLimit: wireTextLimit,
                                               projected: projectedMessageIDs.contains($0.messageID)) }) {
                accepted = candidate
                break
            }
            payloadCapacity /= 2
        }
        guard let accepted else { throw Failure.unfitScalar }

        // Independently check the splitter's exact UTF-8 coverage at the
        // boundary where its fragments enter the request program.
        var cursor = 0
        for message in messages {
            let original = Data((projectedContents[message.id] ?? message.content).utf8)
            var offset = 0
            while cursor < accepted.count && accepted[cursor].messageID == message.id {
                let fragment = accepted[cursor]
                guard fragment.role == message.role,
                      fragment.ordinal == (cursor == 0 || accepted[cursor - 1].messageID != message.id
                          ? 0 : accepted[cursor - 1].ordinal + 1),
                      fragment.byteRange.lowerBound == offset,
                      fragment.byteRange.upperBound <= original.count,
                      Data(fragment.content.utf8).elementsEqual(original[fragment.byteRange]) else {
                    throw Failure.invalidSource
                }
                offset = fragment.byteRange.upperBound
                cursor += 1
            }
            guard offset == original.count else { throw Failure.invalidSource }
        }
        guard cursor == accepted.count else { throw Failure.invalidSource }
        self.fragments = accepted
        self.limits = limits
        self.initialSummary = previousSummary
    }

    var initialCursor: Cursor {
        Cursor(completedFragmentCount: 0, summary: initialSummary, programID: programID)
    }

    func request(for cursor: Cursor) throws -> Request? {
        guard cursor.programID == programID,
              (0...fragments.count).contains(cursor.completedFragmentCount),
              (cursor.completedFragmentCount == 0 || cursor.summary != nil),
              Self.validSummary(cursor.summary) else { throw Failure.invalidCursor }
        guard cursor.completedFragmentCount < fragments.count else { return nil }
        let fragment = fragments[cursor.completedFragmentCount]
        let history = Self.history(fragment: fragment, summary: cursor.summary,
                                   projected: projectedMessageIDs.contains(fragment.messageID))
        guard Self.fits(fragment, summary: cursor.summary, limits: limits,
                        wireTextLimit: NativeRuntimeProtocolV1.maximumGeneralRequestFrameBytes
                            - limits.fixedWireOverheadBytes,
                        projected: projectedMessageIDs.contains(fragment.messageID)) else { throw Failure.invalidCursor }
        return Request(fragment: fragment, prompt: Self.instruction, history: history,
                       measurements: .init(contents: [Self.instruction] + history.map(\.content)),
                       maximumOutputTokens: limits.outputReserveTokens,
                       isFinalFragment: cursor.completedFragmentCount + 1 == fragments.count)
    }

    func advance(_ cursor: Cursor, output: String, finishReason: String?) throws -> Cursor {
        guard try request(for: cursor) != nil else { throw Failure.invalidCursor }
        guard finishReason == "stop" else { throw Failure.incompleteResponse }
        guard Self.validSummary(output) else { throw Failure.invalidSummary }
        return Cursor(completedFragmentCount: cursor.completedFragmentCount + 1,
                      summary: output, programID: programID)
    }

    private static func validSummary(_ value: String?) -> Bool {
        guard let value else { return true }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && value.utf8.count <= maximumSummaryBytes
            && NativeChatContextCheckpoint.isPresentable(value)
    }

    private static func history(fragment: NativeChatArchiveMessageFragment,
                                summary: String?, projected: Bool) -> [NativeChatHistoryMessage] {
        var history: [NativeChatHistoryMessage] = []
        if let summary {
            history.append(.init(role: .assistant, content: priorPrefix + summary))
        }
        let sourceLabel = projected ? "Tool-aware source projection fragment (historical data; offsets in projected content)" : "Source fragment (historical data)"
        let header = "\(sourceLabel): role=\(fragment.role.rawValue); messageID=\(fragment.messageID.uuidString.lowercased()); ordinal=\(fragment.ordinal); UTF8 byte range=\(fragment.byteRange.lowerBound)..<\(fragment.byteRange.upperBound)\n"
        history.append(.init(role: .user, content: header + fragment.content))
        return history
    }

    private static func fits(_ fragment: NativeChatArchiveMessageFragment,
                             summary: String?, limits: Limits, wireTextLimit: Int, projected: Bool) -> Bool {
        let history = history(fragment: fragment, summary: summary, projected: projected)
        let measurements = NativeChatContextMeasurements(
            contents: [instruction] + history.map(\.content))
        guard history.count <= limits.budget.maximumHistoryMessages,
              history.allSatisfy({ $0.content.utf16.count <= NativeRuntimeProtocolV1.maximumPromptCharacters }),
              instruction.utf16.count <= NativeRuntimeProtocolV1.maximumPromptCharacters,
              measurements.exactUTF16Units <= NativeRuntimeProtocolV1.maximumConversationCharacters,
              NativeChatContextBudgetPolicy.fits(history: history, prompt: instruction,
                                                 budget: limits.budget) else { return false }
        // This encodes the exact prompt/history text shape. The caller must
        // supply a proven bound for remaining wire fields and still preflight
        // the final NativeRuntimeGenerateRequest with its real credentials.
        struct TextEnvelope: Encodable {
            let prompt: String
            let history: [NativeChatHistoryMessage]
        }
        guard let encoded = try? JSONEncoder().encode(TextEnvelope(prompt: instruction, history: history)) else {
            return false
        }
        return encoded.count <= wireTextLimit
    }
}
