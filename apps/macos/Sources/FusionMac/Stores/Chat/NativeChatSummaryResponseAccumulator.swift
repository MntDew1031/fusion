import Foundation
import FusionCore

/// Pure accumulator for streaming or non-streaming summary runtime responses.
///
/// Collects and verifies events from `NativeRuntimeClient` for a tool-free summary generation run.
///
/// Critical contract:
/// - Optional `.accepted` event at most once and strictly before data events.
/// - No runtime events permitted after terminal completion.
/// - Deltas are appended with checked bounded UTF-8 bytes <= `NativeChatContextCheckpoint.maximumSummaryBytes` (16,384); never truncated.
/// - Completed event must have `finishReason` exactly `"stop"`, non-empty trimmed text, and bounded UTF-8 bytes.
/// - If any deltas were received, completed text must EXACTLY match the UTF-8 bytes of concatenated deltas
///   (distinguishing byte representation from Swift String canonical Unicode equivalence).
/// - Non-streaming completions (no preceding deltas) are admitted if they satisfy terminal invariants.
/// - Rejects tool activity, file proposals, duplicate/conflicting completions, missing completion, oversize, and malformed ordering.
/// - Pure computation: no IO, runtime process management, tool authority, or canonical storage mutations.
struct NativeChatSummaryResponseAccumulator: Sendable {
    struct VerifiedCompletion: Equatable, Sendable {
        let text: String
        let finishReason: String
    }

    private var hasAccepted: Bool = false
    private var hasDeltas: Bool = false
    private var accumulatedData = Data()
    private var completion: VerifiedCompletion? = nil
    private let maximumBytes: Int

    init(maximumBytes: Int = NativeChatContextCheckpoint.maximumSummaryBytes) {
        self.maximumBytes = max(0, min(maximumBytes, NativeChatContextCheckpoint.maximumSummaryBytes))
    }

    /// Whether a terminal `.completed` event has been successfully accepted.
    var isFinished: Bool {
        completion != nil
    }

    /// The total UTF-8 byte count accumulated from deltas so far.
    var accumulatedByteCount: Int {
        accumulatedData.count
    }

    /// Ingests a single runtime event into the accumulator, enforcing sequencing and bounds.
    mutating func accept(_ event: NativeRuntimeEvent) throws {
        guard completion == nil else {
            throw NativeRuntimeError.unexpectedEvent("Received runtime event after completion.")
        }

        switch event {
        case .accepted:
            guard !hasAccepted else {
                throw NativeRuntimeError.unexpectedEvent("Duplicate accepted event.")
            }
            guard !hasDeltas else {
                throw NativeRuntimeError.unexpectedEvent("Accepted event received after data.")
            }
            hasAccepted = true

        case .waitingForConnection:
            guard !hasAccepted, !hasDeltas else {
                throw NativeRuntimeError.unexpectedEvent("Connection wait received after summary started.")
            }

        case .reasoningDelta, .answeringModel:
            break

        case .delta(let text):
            let bytes = text.utf8
            guard bytes.count <= maximumBytes - accumulatedData.count else {
                throw NativeRuntimeError.outputTooLarge
            }
            hasDeltas = true
            accumulatedData.append(contentsOf: bytes)

        case .completed(let text, let finishReason, _):
            guard let finishReason, finishReason == "stop" else {
                throw NativeRuntimeError.malformedResponse
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw NativeRuntimeError.malformedResponse
            }
            guard text.utf8.count <= maximumBytes else {
                throw NativeRuntimeError.outputTooLarge
            }
            if hasDeltas {
                guard text.utf8.elementsEqual(accumulatedData) else {
                    throw NativeRuntimeError.malformedResponse
                }
            }
            completion = VerifiedCompletion(text: text, finishReason: finishReason)

        case .contextProgress, .contextSettled, .requestWitness:
            // Durable memory summarization has no in-turn tool cycles and does
            // not negotiate this separate context-management contract.
            throw NativeRuntimeError.unexpectedEvent("Context telemetry is not permitted during summary generation.")

        case .toolActivity, .workspaceToolActivity, .toolReceiptDelivered:
            throw NativeRuntimeError.unexpectedEvent("Tool activity is not permitted during summary generation.")

        case .fileProposal:
            throw NativeRuntimeError.unexpectedEvent("File proposals are not permitted during summary generation.")
        }
    }

    /// Returns the verified terminal summary text.
    ///
    /// Throws `NativeRuntimeError.malformedResponse` if called before a terminal `.completed` event is accepted.
    func finish() throws -> String {
        try finishVerified().text
    }

    /// Carries the observed terminal reason with the exact validated bytes.
    /// Scalar archive transcripts must be assembled from this result, rather
    /// than manufacturing a successful terminal reason from a text string.
    func finishVerified() throws -> VerifiedCompletion {
        guard let completion else {
            throw NativeRuntimeError.malformedResponse
        }
        return completion
    }
}
