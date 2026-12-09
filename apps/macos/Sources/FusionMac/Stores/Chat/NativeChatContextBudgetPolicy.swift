import Foundation
import FusionCore

/// Resolves bounded input context budgets and validates prompt/history context fits
/// for local model connections.
///
/// NOTE: Headroom reserves (output and framing) are planning heuristics, not a tokenizer
/// upper bound or tool-schema guarantee. Wire preflight and model request validation
/// remain independent contracts handled separately by the runtime.
enum NativeChatContextBudgetPolicy {
    enum Purpose { case summary, conversation, localWorker }


    /// The resolved local model context budget along with its component reservations.
    struct Resolution: Equatable, Sendable {
        /// The effective context capacity (either provided or resolved fallback).
        let capacity: NativeModelContextCapacity

        /// Reserved token headroom for model generation response.
        let outputReserve: Int

        /// Reserved token headroom for runtime framing, file assistance, and tool schemas.
        let framingReserve: Int

        /// Bounded model input allowance in estimated tokens (capacity - reserves).
        let modelInputAllowance: Int

        /// The validated local chat context budget for message assembly and planning.
        let budget: NativeChatContextBudget

        /// Computed maximum output tokens requested from the provider, matching outputReserve.
        var maximumOutputTokens: Int {
            outputReserve
        }

        init(
            capacity: NativeModelContextCapacity,
            outputReserve: Int,
            framingReserve: Int,
            modelInputAllowance: Int,
            budget: NativeChatContextBudget
        ) {
            self.capacity = capacity
            self.outputReserve = outputReserve
            self.framingReserve = framingReserve
            self.modelInputAllowance = modelInputAllowance
            self.budget = budget
        }
    }

    /// Resolves an optional model context capacity into a validated `Resolution`.
    ///
    /// - Parameter capacity: An optional `NativeModelContextCapacity`. If nil, the documented
    ///   fallback capacity (16,384 tokens with `.fallback` provenance) is resolved.
    /// - Returns: A `Resolution` containing the capacity, reserves, allowance, and validated budget.
    /// - Throws: `NativeChatContextPlanningError.invalidBudget` if an explicit capacity's limit
    ///   falls outside `[NativeModelContextCapacity.minimumLimit...NativeModelContextCapacity.maximumLimit]`.
    static func resolve(
        _ capacity: NativeModelContextCapacity?,
        purpose: Purpose = .summary,
        providerMaximumOutputTokens: Int? = nil,
        localGenerationOutputAllowanceTokens: Int? = nil,
        requestedOutputOverrideTokens: Int? = nil
    ) throws -> Resolution {
        let resolvedCapacity: NativeModelContextCapacity
        if let capacity {
            guard (NativeModelContextCapacity.minimumLimit...NativeModelContextCapacity.maximumLimit).contains(capacity.limit) else {
                throw NativeChatContextPlanningError.invalidBudget
            }
            resolvedCapacity = capacity
        } else {
            resolvedCapacity = NativeModelContextCapacity(
                limit: NativeModelContextCapacity.fallbackLimit,
                provenance: .fallback
            )
        }

        let limit = resolvedCapacity.limit
        let summaryReserve = min(2048, max(256, limit / 4))
        // A proof authorizes the measured shared context window. Its historical
        // output reservation is evidence about that total, not a generation cap.
        // Summary and worker requests retain their established allocations.
        let legacyOutputReserve = purpose == .summary
            ? summaryReserve : min(8192, max(summaryReserve, limit - 8192))
        let framingReserve = min(2048, max(128, limit / 8))
        let knownConversation = purpose == .conversation && resolvedCapacity.provenance != .fallback
        let outputReserve: Int
        if purpose == .conversation {
            let allowance = localGenerationOutputAllowanceTokens ?? 32_768
            guard (64...65_536).contains(allowance),
                  providerMaximumOutputTokens.map({ (64...NativeModelContextCapacity.maximumLimit).contains($0) }) ?? true,
                  requestedOutputOverrideTokens.map({ (64...NativeRuntimeProtocolV3.maximumContextOutputTokens).contains($0) }) ?? true else {
                throw NativeChatContextPlanningError.invalidBudget
            }
            let quarter = max(256, limit / 4)
            let target: Int
            if knownConversation {
                if let providerMaximumOutputTokens {
                    target = max(quarter, providerMaximumOutputTokens)
                } else {
                    target = requestedOutputOverrideTokens ?? quarter
                }
            } else {
                target = min(legacyOutputReserve, requestedOutputOverrideTokens ?? legacyOutputReserve)
            }
            // Keep a usable input envelope even for a large advertised reply cap
            // on a small window. Runtime full-body accounting remains independent.
            let contextOutputCeiling = max(quarter,
                NativeRuntimeContextPolicy.conversationOutputCeiling(forCapacityTokens: limit))
            outputReserve = min(target, allowance,
                providerMaximumOutputTokens ?? NativeRuntimeProtocolV3.maximumContextOutputTokens,
                NativeRuntimeProtocolV3.maximumContextOutputTokens,
                contextOutputCeiling)
        } else {
            outputReserve = legacyOutputReserve
        }
        let modelInputAllowance = limit - outputReserve - framingReserve

        let nativeDefault = NativeChatContextBudget.nativeDefault
        let effectiveEstimatedInputTokens: Int
        if purpose == .conversation, resolvedCapacity.source == .liveProven {
            // Match the authenticated runtime's working target: retain a 5%
            // residual safety margin, then use at most 80% of the remaining
            // input window. This lets an exact live proof expand native
            // assembly without filling the route to its rejection boundary.
            let safetyMargin = max(128, (limit + 19) / 20)
            let workingInput = max(0, (limit - outputReserve - safetyMargin) * 4 / 5)
            // Native estimates use four UTF-8 bytes per token. Preserve that
            // display unit while reserving the exact gateway's denser JSON estimate.
            let nativeTextInput = workingInput * resolvedCapacity.conversationPlanningUTF8BytesPerToken / 4
            effectiveEstimatedInputTokens = min(modelInputAllowance, nativeTextInput)
        } else {
            // Unverified manual/advertised capacity cannot widen input admission.
            // A smaller output reserve likewise does not silently expand it.
            effectiveEstimatedInputTokens = min(
                nativeDefault.maximumEstimatedInputTokens,
                min(modelInputAllowance, limit - legacyOutputReserve - framingReserve)
            )
        }
        let maximumUTF8Bytes = min(
            NativeChatContextBudget.maximumUTF8Bytes,
            effectiveEstimatedInputTokens * 4
        )
        let maximumUTF16Units = min(
            NativeChatContextBudget.maximumUTF16Units,
            maximumUTF8Bytes
        )
        let maximumHistoryMessages = nativeDefault.maximumHistoryMessages

        let budget = try NativeChatContextBudget(
            maximumHistoryMessages: maximumHistoryMessages,
            maximumUTF8Bytes: maximumUTF8Bytes,
            maximumUTF16Units: maximumUTF16Units,
            maximumEstimatedInputTokens: effectiveEstimatedInputTokens
        )

        return Resolution(
            capacity: resolvedCapacity,
            outputReserve: outputReserve,
            framingReserve: framingReserve,
            modelInputAllowance: modelInputAllowance,
            budget: budget
        )
    }

    /// Checks whether the given prompt and history messages fit within the specified budget.
    ///
    /// - Parameters:
    ///   - history: The prior chat history messages to measure.
    ///   - prompt: The user prompt string to measure.
    ///   - budget: The resolved `NativeChatContextBudget` containing the limit thresholds.
    /// - Returns: `true` if history count and prompt + history text measurements satisfy all
    ///   exact budget fields; `false` otherwise.
    static func fits(
        history: [NativeChatHistoryMessage],
        prompt: String,
        budget: NativeChatContextBudget
    ) -> Bool {
        guard history.count <= budget.maximumHistoryMessages else {
            return false
        }
        let contents = [prompt] + history.map(\.content)
        let measurements = NativeChatContextMeasurements(contents: contents)
        return measurements.exactUTF8Bytes <= budget.maximumUTF8Bytes &&
               measurements.exactUTF16Units <= budget.maximumUTF16Units &&
               measurements.estimatedInputTokens <= budget.maximumEstimatedInputTokens
    }
}

extension NativeQwenContextNegotiation {
    /// Worker budget authority derived from the exact local Qwen route.
    ///
    /// `/v1/models` fields such as `max_input_tokens` and
    /// `model_info.max_input_tokens` are advertised metadata only. They become
    /// worker budget authority only when an ephemeral live proof for the same
    /// canonical LiteLLM route, exact model ID, and advertised limit also covers
    /// the output reserve selected by `NativeChatContextBudgetPolicy`.
    enum WorkerCapabilityEvidence: String, Sendable, Equatable {
        case conservativeFallback
        case serverAdvertised
        case liveConfirmed
    }

    struct WorkerBudget: Sendable, Equatable {
        let evidence: WorkerCapabilityEvidence
        let advertisedContextLimit: Int?
        let confirmedContextLimit: Int?
        let resolution: NativeChatContextBudgetPolicy.Resolution

        var effectiveContextLimit: Int { resolution.capacity.limit }
        var effectiveInputTokens: Int { resolution.budget.maximumEstimatedInputTokens }
        var maximumOutputTokens: Int { resolution.maximumOutputTokens }
        var framingReserveTokens: Int { resolution.framingReserve }
    }

    /// A measured request may finish a small distance below a server's advertised
    /// limit because token accounting includes provider framing that Fusion cannot
    /// reproduce byte-for-byte. Never round that result *up*: a nearly-full,
    /// marker-verified request may raise the worker only to the capacity it
    /// actually demonstrated. A shorter request remains conservative.
    static let maximumProbeCoverageGap = 1_024

    /// Resolves the deliberately bounded Local Worker budget independently of
    /// the normal Chat budget selected for the same verified route.
    /// A configured manual target or discovery advertisement remains conservative
    /// until an exact route/model live proof covers that target.
    static func workerBudget(
        for connection: NativeModelConnection,
        liveProof: NativeModelContextLiveProof?,
        viaTailscale: Bool = false
    ) throws -> WorkerBudget {
        let metadataAvailability = connection.contextCapacity(viaTailscale: viaTailscale).advertisedMetadataAvailability
        let fallback = try NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(
                limit: NativeModelContextCapacity.fallbackLimit,
                provenance: .fallback,
                advertisedMetadataAvailability: metadataAvailability
            ),
            purpose: .localWorker
        )

        guard let targetLimit = localWorkerTargetLimit(for: connection, viaTailscale: viaTailscale) else {
            return WorkerBudget(
                evidence: .conservativeFallback,
                advertisedContextLimit: nil,
                confirmedContextLimit: nil,
                resolution: fallback
            )
        }

        let usesManualTarget = connection.customContextLimit != nil
        let advertisedLimit = usesManualTarget ? nil : connection.advertisedContextLimit
        let targetCapacity = NativeModelContextCapacity(
            limit: targetLimit,
            provenance: usesManualTarget ? .manual : .advertised,
            advertisedMetadataAvailability: metadataAvailability
        )
        let targetResolution = try NativeChatContextBudgetPolicy.resolve(
            targetCapacity,
            purpose: .localWorker
        )
        guard let liveProof, liveProof.viaTailscale == viaTailscale,
              liveProof.matches(
                  kind: connection.kind,
                  baseURL: connection.baseURL,
                  modelID: connection.modelID
              ),
              liveProof.requestedOutputTokens == targetResolution.maximumOutputTokens,
              liveProof.provenContextLimit >= targetLimit - maximumProbeCoverageGap else {
            return WorkerBudget(
                evidence: usesManualTarget ? .conservativeFallback : .serverAdvertised,
                advertisedContextLimit: advertisedLimit,
                confirmedContextLimit: nil,
                resolution: fallback
            )
        }

        // A server that accepts a larger context must not silently increase the
        // configured target. Conversely, a proof that lands just
        // beneath it is still used at its exact measured value rather than being
        // rounded up to a capacity Fusion did not observe.
        let confirmedLimit = min(liveProof.provenContextLimit, targetLimit)
        let confirmedTarget = NativeModelContextCapacity(
            limit: confirmedLimit,
            provenance: usesManualTarget ? .manual : .advertised,
            advertisedMetadataAvailability: metadataAvailability
        )

        let confirmedCapacity = confirmedTarget.applying(
            liveProof: liveProof,
            kind: connection.kind,
            baseURL: connection.baseURL,
            modelID: connection.modelID
        )
        return WorkerBudget(
            evidence: .liveConfirmed,
            advertisedContextLimit: advertisedLimit,
            confirmedContextLimit: confirmedLimit,
            resolution: try NativeChatContextBudgetPolicy.resolve(
                confirmedCapacity,
                purpose: .localWorker
            )
        )
    }
}
