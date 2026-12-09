import Foundation
import OSLog

/// Performs the one explicit, non-mutating capability check that can promote
/// Qwen Local Worker context above its conservative fallback. It has no task,
/// project, workspace, browser or subscription inputs.
protocol NativeModelContextProbing: Sendable {
    func prove(_ snapshot: NativeModelRunConfigurationSnapshot) async throws -> NativeModelContextLiveProof
}

enum NativeModelContextProbeError: Error, Equatable, LocalizedError, Sendable {
    case unavailable
    case rejected
    case malformedResponse
    case missingBoundaryMarkers
    case insufficientCoverage
    case sizingDidNotConverge(SizingDiagnostics)
    case finalProofRejected
    case finalProofMissingBoundaryMarkers
    case finalProofInputOutsideCoverage

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Fusion could not contact the local model server to verify Qwen's context capacity."
        case .rejected:
            return "The local model server rejected Fusion's non-project Qwen context check."
        case .malformedResponse:
            return "The local model server returned an invalid Qwen context-check response."
        case .missingBoundaryMarkers:
            return "The Qwen context check may have truncated input, so Fusion kept the conservative context budget."
        case .insufficientCoverage:
            return "The Qwen context check completed but did not cover enough of the advertised window. Fusion kept the conservative context budget."
        case .sizingDidNotConverge(let diagnostics):
            let closest = diagnostics.closestAcceptedInputTokens.map(String.init) ?? "none"
            return "Qwen context verification reached its safe sizing limit: required \(diagnostics.minimumRequiredInputTokens)–\(diagnostics.maximumRequiredInputTokens) input tokens; after \(diagnostics.sizingAttempts) attempts the closest accepted measurement was \(closest); \(diagnostics.rejectedSizingAttempts) sizing request(s) were rejected. Fusion kept the conservative context budget."
        case .finalProofRejected:
            return "The local model server could not complete Fusion's final 8K-output Qwen context check. Fusion kept the conservative context budget."
        case .finalProofMissingBoundaryMarkers:
            return "Qwen's final 8K-output context check did not return both boundary markers. Fusion kept the conservative context budget."
        case .finalProofInputOutsideCoverage:
            return "Qwen's final 8K-output context check reported an input size outside Fusion's required proof range. Fusion kept the conservative context budget."
        }
    }
}

/// Safe, bounded sizing information for a failed synthetic Qwen context probe.
/// It excludes the prompt, markers, completion, route, headers and credentials.
struct SizingDiagnostics: Equatable, Sendable {
    enum Termination: String, Equatable, Sendable { case candidateRangeExhausted, attemptLimit }

    let termination: Termination
    let minimumRequiredInputTokens: Int
    let maximumRequiredInputTokens: Int
    let sizingAttempts: Int
    let closestAcceptedInputTokens: Int?
    let acceptedSizingAttempts: Int
    let rejectedSizingAttempts: Int

    init(
        termination: Termination,
        minimumRequiredInputTokens: Int,
        maximumRequiredInputTokens: Int,
        sizingAttempts: Int,
        closestAcceptedInputTokens: Int?,
        acceptedSizingAttempts: Int,
        rejectedSizingAttempts: Int
    ) {
        self.termination = termination
        self.minimumRequiredInputTokens = minimumRequiredInputTokens
        self.maximumRequiredInputTokens = maximumRequiredInputTokens
        self.sizingAttempts = sizingAttempts
        self.closestAcceptedInputTokens = closestAcceptedInputTokens
        self.acceptedSizingAttempts = acceptedSizingAttempts
        self.rejectedSizingAttempts = rejectedSizingAttempts
    }
}

/// Minimal OpenAI-compatible, one-shot preflight for the exact saved LiteLLM
/// Qwen route. The server reports the input-token count; random boundary
/// markers must come back in the completion so a successful HTTP response alone
/// cannot qualify silently truncated prompt data.
struct NativeModelContextProbe: NativeModelContextProbing {
    private static let logger = Logger(subsystem: "com.obsidian-raven.fusion.mac.app", category: "QwenContextProbe")
    private static let maximumResponseBytes = 524_288
    private static let outputReserve = 8_192
    /// Sizing never creates capability authority. Its deliberately small
    /// response reserve lets Fusion measure a near-window prompt without
    /// rejecting it merely because the final 8K generation headroom is absent.
    private static let sizingOutputReserve = 1_024
    private static let calibrationRepeats = 512
    private static let promptSafetyMargin = 512
    // Sized so the scaled measurement can still cover this model's full native
    // window. The fill line tokenizes to roughly four tokens at worst, and
    // n_ctx_train is 262,144, so 24,000 fell short once the server context was
    // raised past about 128K.
    private static let maximumRepeats = 64_000
    /// The measured request intentionally approaches the advertised 32K
    /// window, so it needs more time than ordinary auth/catalog traffic while
    /// retaining a finite, probe-only deadline.
    // A near-full probe is dominated by prefill, not generation. At a measured
    // 1,106 tokens/second a 122K-token probe needs about 110 seconds, so 120
    // left no margin at all once the server context reached 131,072.
    private static let requestTimeout: TimeInterval = 300
    private static let resourceTimeout: TimeInterval = 305
    // An opaque capacity rejection supplies only a safe upper repeat bound.
    // A 131K manual target can require an accepted overshoot, a tighter opaque
    // rejection, then seven or more bisections before the 1K proof band. Keep
    // this finite but leave room for the actual final in-band measurement.
    private static let maximumSizingAttempts = 12

    private let transport: any NativeHTTPTransport
    /// Requests for a routed provider go only through a transport that checks its open socket.
    private let routed: any NativeHTTPTransport
    private let network: NativeNetworkObservation

    init(transport: (any NativeHTTPTransport)? = nil, network: NativeNetworkObservation = .system) {
        self.transport = transport ?? CookieFreeNativeHTTPTransport(
            requestTimeout: Self.requestTimeout,
            resourceTimeout: Self.resourceTimeout
        )
        routed = transport ?? NativeAdmittedHTTPTransport(timeout: Self.resourceTimeout)
        self.network = network
    }

    func prove(_ snapshot: NativeModelRunConfigurationSnapshot) async throws -> NativeModelContextLiveProof {
        let connection = snapshot.connection
        let configuration = snapshot.configuration
        let viaTailscale = configuration.provider.networkRoute?.path == .tailscale
        guard connection.kind == .litellm,
              NativeQwenContextNegotiation.supportsModel(connection.modelID),
              connection.provider == configuration.provider.withoutNetworkRoute,
              configuration.subscriptionConnectionID == nil,
              !configuration.supportsSubscriptionWorkspaceReads,
              !configuration.supportsSubscriptionWorkspaceMutations,
              !configuration.supportsSubscriptionWorkspaceCommands,
              let targetLimit = NativeQwenContextNegotiation.localWorkerTargetLimit(for: connection, viaTailscale: viaTailscale),
              let endpoint = URL(string: connection.baseURL + "/chat/completions"),
              let host = endpoint.host, !NativeAwayRouting.isLocalDNSHost(host) else {
            throw NativeModelContextProbeError.unavailable
        }

        let first = "fusion-qwen-context-start-\(UUID().uuidString.lowercased())"
        let last = "fusion-qwen-context-end-\(UUID().uuidString.lowercased())"
        let calibrationResult = try await send(
            to: endpoint,
            configuration: configuration,
            firstMarker: first,
            lastMarker: last,
            repeats: Self.calibrationRepeats,
            requestedOutputTokens: Self.sizingOutputReserve
        )
        guard calibrationResult.serverObservedInputTokens > 0 else {
            throw NativeModelContextProbeError.malformedResponse
        }
        guard calibrationResult.preservedBoundaryMarkers else {
            throw NativeModelContextProbeError.missingBoundaryMarkers
        }

        let lowerInput = targetLimit - Self.outputReserve - NativeQwenContextNegotiation.maximumProbeCoverageGap
        let upperInput = targetLimit - Self.outputReserve
        let targetInput = targetLimit - Self.outputReserve - Self.promptSafetyMargin
        guard lowerInput > calibrationResult.serverObservedInputTokens,
              targetInput >= lowerInput,
              targetInput <= upperInput else {
            throw NativeModelContextProbeError.insufficientCoverage
        }
        var lower = Measurement(repeats: Self.calibrationRepeats, result: calibrationResult)
        var upperMeasurement: Measurement?
        var rejectedUpperRepeats: Int?
        var acceptedSizingAttempts = 0
        var rejectedSizingAttempts = 0
        var candidate = Self.initialRepeats(
            calibration: lower,
            targetInput: targetInput
        )

        func sizingFailure(_ termination: SizingDiagnostics.Termination, attempts: Int) -> NativeModelContextProbeError {
            let measurements = [lower] + (upperMeasurement.map { [$0] } ?? [])
            let closest = measurements.min(by: {
                abs($0.inputTokens - targetInput) < abs($1.inputTokens - targetInput)
            })?.inputTokens
            return .sizingDidNotConverge(SizingDiagnostics(
                termination: termination,
                minimumRequiredInputTokens: lowerInput,
                maximumRequiredInputTokens: upperInput,
                sizingAttempts: attempts,
                closestAcceptedInputTokens: closest,
                acceptedSizingAttempts: acceptedSizingAttempts,
                rejectedSizingAttempts: rejectedSizingAttempts
            ))
        }

        for attempt in 1...Self.maximumSizingAttempts {
            guard candidate > lower.repeats,
                  candidate <= Self.maximumRepeats else {
                throw sizingFailure(.candidateRangeExhausted, attempts: attempt - 1)
            }
            do {
                let result = try await send(
                    to: endpoint,
                    configuration: configuration,
                    firstMarker: first,
                    lastMarker: last,
                    repeats: candidate,
                    requestedOutputTokens: Self.sizingOutputReserve
                )
                guard result.preservedBoundaryMarkers else {
                    throw NativeModelContextProbeError.missingBoundaryMarkers
                }
                let measurement = Measurement(repeats: candidate, result: result)
                acceptedSizingAttempts += 1
                if (lowerInput...upperInput).contains(measurement.inputTokens) {
                    let final: Result
                    do {
                        final = try await send(
                            to: endpoint,
                            configuration: configuration,
                            firstMarker: first,
                            lastMarker: last,
                            repeats: measurement.repeats,
                            requestedOutputTokens: Self.outputReserve
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // The sizing request is not evidence that the exact
                        // 8K-output proof fits. A failed final request must
                        // never become an alternate sizing upper bound.
                        throw NativeModelContextProbeError.finalProofRejected
                    }
                    guard final.preservedBoundaryMarkers else {
                        throw NativeModelContextProbeError.finalProofMissingBoundaryMarkers
                    }
                    guard (lowerInput...upperInput).contains(final.serverObservedInputTokens) else {
                        throw NativeModelContextProbeError.finalProofInputOutsideCoverage
                    }
                    do {
                        return try NativeModelContextLiveProof(
                            kind: connection.kind,
                            baseURL: connection.baseURL,
                            modelID: connection.modelID,
                            serverObservedInputTokens: final.serverObservedInputTokens,
                            requestedOutputTokens: Self.outputReserve,
                            preservedBoundaryMarkers: true,
                            viaTailscale: viaTailscale
                        )
                    } catch {
                        throw NativeModelContextProbeError.insufficientCoverage
                    }
                }
                if measurement.inputTokens < lowerInput {
                    lower = measurement
                } else {
                    upperMeasurement = measurement
                }
            } catch let error as NativeModelContextProbeError where error == .rejected {
                rejectedSizingAttempts += 1
                rejectedUpperRepeats = candidate
            }
            candidate = Self.nextRepeats(
                lower: lower,
                upperMeasurement: upperMeasurement,
                rejectedUpperRepeats: rejectedUpperRepeats,
                targetInput: targetInput
            )
        }
        throw sizingFailure(.attemptLimit, attempts: Self.maximumSizingAttempts)
    }

    private struct Result: Sendable {
        let serverObservedInputTokens: Int
        let preservedBoundaryMarkers: Bool
    }

    private struct Measurement: Sendable {
        let repeats: Int
        let inputTokens: Int

        init(repeats: Int, result: Result) {
            self.repeats = repeats
            inputTokens = result.serverObservedInputTokens
        }
    }

    private static func initialRepeats(calibration: Measurement, targetInput: Int) -> Int {
        let scaled = (Double(calibration.repeats) * Double(targetInput)) /
            Double(calibration.inputTokens)
        return min(maximumRepeats, max(calibration.repeats + 1, Int(scaled.rounded(.down))))
    }

    private static func nextRepeats(
        lower: Measurement,
        upperMeasurement: Measurement?,
        rejectedUpperRepeats: Int?,
        targetInput: Int
    ) -> Int {
        // A later opaque rejection may be a tighter bound than an earlier
        // accepted overshoot. Always converge against the tightest known
        // bound; otherwise interpolation can repeat the same rejected request
        // until the sizing-attempt budget expires.
        let upperRepeats = [upperMeasurement?.repeats, rejectedUpperRepeats]
            .compactMap { $0 }
            .min()
        guard let upperRepeats else {
            // A successful low-output probe can still undershoot the target.
            // Until an upper bound arrives, scale from that measured point
            // again instead of abandoning an otherwise valid convergence.
            return initialRepeats(calibration: lower, targetInput: targetInput)
        }
        guard upperRepeats > lower.repeats + 1 else { return 0 }
        let candidate: Int
        if let upperMeasurement,
           upperMeasurement.repeats == upperRepeats,
           upperMeasurement.inputTokens > lower.inputTokens {
            let numerator = (targetInput - lower.inputTokens) * (upperMeasurement.repeats - lower.repeats)
            candidate = lower.repeats + (numerator / (upperMeasurement.inputTokens - lower.inputTokens))
        } else {
            candidate = lower.repeats + ((upperRepeats - lower.repeats) / 2)
        }
        return min(upperRepeats - 1, max(lower.repeats + 1, candidate))
    }

    private func send(
        to endpoint: URL,
        configuration: NativeModelConfiguration,
        firstMarker: String,
        lastMarker: String,
        repeats: Int,
        requestedOutputTokens: Int
    ) async throws -> Result {
        guard (1...Self.maximumRepeats).contains(repeats),
              requestedOutputTokens == Self.sizingOutputReserve || requestedOutputTokens == Self.outputReserve else {
            throw NativeModelContextProbeError.insufficientCoverage
        }
        let prompt = Self.prompt(firstMarker: firstMarker, lastMarker: lastMarker, repeats: repeats)
        var request = URLRequest(
            url: endpoint,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: Self.requestTimeout
        )
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = configuration.apiKey {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": configuration.provider.modelId,
            "messages": [["role": "user", "content": prompt]],
            "max_tokens": requestedOutputTokens,
            "temperature": 0,
            "stream": false,
            // Keep capacity calibration deterministic.
            "chat_template_kwargs": ["enable_thinking": false],
        ], options: [.sortedKeys])
        let response: NativeHTTPResult
        do {
            Self.logger.notice("Qwen probe attempt repeats=\(repeats, privacy: .public) outputReserve=\(requestedOutputTokens, privacy: .public)")
            if let route = configuration.provider.networkRoute {
                let gate = NativeRouteAdmission.gate(route, network: network)
                if route.path == .tailscale {
                    guard let admitted = routed as? NativeAdmittedHTTPTransport else {
                        throw NativeAwayStateError.unavailable
                    }
                    response = try await admitted.send(request, maximumResponseBytes: Self.maximumResponseBytes,
                                                       gate: gate, viaTailscale: true)
                } else {
                    response = try await routed.send(request, maximumResponseBytes: Self.maximumResponseBytes, gate: gate)
                }
            } else {
                response = try await transport.send(request, maximumResponseBytes: Self.maximumResponseBytes)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as NativeAwayStateError {
            throw error
        } catch {
            throw NativeModelContextProbeError.unavailable
        }
        try Task.checkCancellation()
        guard response.url == endpoint,
              response.data.count <= Self.maximumResponseBytes,
              !(300...399).contains(response.statusCode) else {
            throw NativeModelContextProbeError.rejected
        }
        guard (200...299).contains(response.statusCode) else {
            throw NativeModelContextProbeError.rejected
        }
        guard response.mimeType?.lowercased() == "application/json" else {
            throw NativeModelContextProbeError.malformedResponse
        }
        return try Self.parse(response.data, firstMarker: firstMarker, lastMarker: lastMarker)
    }

    private static func prompt(firstMarker: String, lastMarker: String, repeats: Int) -> String {
        var payload = """
        This is Fusion's local Qwen context-capacity check. It has no project, tool, browser, or account authority. Read every marker and reply with both exact marker strings, separated by one space, with no explanation.
        FIRST: \(firstMarker)
        """
        payload.reserveCapacity(256 + repeats * 18)
        for index in 0..<repeats {
            payload += "\ncontext-fill-\(String(index, radix: 16, uppercase: false))"
        }
        payload += "\nLAST: \(lastMarker)"
        return payload
    }

    private static func parse(_ data: Data, firstMarker: String, lastMarker: String) throws -> Result {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let usage = object["usage"] as? [String: Any],
              let promptTokens = usage["prompt_tokens"] as? NSNumber,
              CFGetTypeID(promptTokens) != CFBooleanGetTypeID(),
              promptTokens.doubleValue.rounded(.towardZero) == promptTokens.doubleValue,
              (1...NativeModelContextCapacity.maximumLimit).contains(promptTokens.intValue),
              let choices = object["choices"] as? [[String: Any]],
              choices.count == 1,
              let message = choices[0]["message"] as? [String: Any],
              let content = message["content"] as? String,
              content.utf8.count <= 16_384 else {
            throw NativeModelContextProbeError.malformedResponse
        }
        // Diagnose marker failures without recording prompts, replies, markers,
        // routes or credentials. Arbitrary provider strings never enter logs.
        let hasFirst = content.contains(firstMarker)
        let hasLast = content.contains(lastMarker)
        let outputBytes = content.utf8.count
        let reasoningBytes = (message["reasoning_content"] as? String)?.utf8.count ?? 0
        let hitLength = choices[0]["finish_reason"] as? String == "length"
        logger.notice("Qwen probe: input=\(promptTokens.intValue, privacy: .public) publicBytes=\(outputBytes, privacy: .public) reasoningBytes=\(reasoningBytes, privacy: .public) first=\(hasFirst, privacy: .public) last=\(hasLast, privacy: .public) length=\(hitLength, privacy: .public)")
        return .init(
            serverObservedInputTokens: promptTokens.intValue,
            preservedBoundaryMarkers: hasFirst && hasLast
        )
    }
}
