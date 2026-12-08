import Foundation
import XCTest
@testable import FusionMac

@MainActor private final class QwenPreflightPreferences: NativeModelPreferences {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ value: Data) throws { data = value }
}

private actor QwenPreflightVault: NativeModelCredentialVault {
    private var value: String?
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? { value }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {
        self.value = value
    }
}

private struct QwenPreflightCatalog: NativeModelCatalog {
    var modelID: String = NativeQwenContextNegotiation.modelID
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] {
        [modelID]
    }
    func discoveredModels(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [NativeDiscoveredModel] {
        [.init(id: modelID, contextAdvertisement: .advertised(32_768))]
    }
}

private actor QwenPreflightTransport: NativeHTTPTransport {
    private(set) var requests: [URLRequest] = []
    private let response: @Sendable (URLRequest) throws -> NativeHTTPResult

    init(response: @escaping @Sendable (URLRequest) throws -> NativeHTTPResult) {
        self.response = response
    }

    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> NativeHTTPResult {
        requests.append(request)
        return try response(request)
    }
}

@MainActor
final class NativeQwenContextPreflightTests: XCTestCase {
    private let endpoint = "http://127.0.0.1:31031/v1"

    func testMeasuredMarkerVerifiedPreflightIsBoundToOneStoreRevisionAndRaisesWorkerBudget() async throws {
        let transport = QwenPreflightTransport { request in
            guard let body = request.httpBody,
                  let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let messages = object["messages"] as? [[String: Any]],
                  let prompt = messages.first?["content"] as? String,
                  let first = Self.marker(named: "FIRST:", in: prompt),
                  let last = Self.marker(named: "LAST:", in: prompt) else {
                throw NativeModelContextProbeError.malformedResponse
            }
            let promptTokens = prompt.contains("context-fill-200") ? 24_500 : 1_000
            return try Self.response(
                for: request,
                promptTokens: promptTokens,
                content: "\(first) \(last)"
            )
        }
        let store = try await makeStore(contextProbe: NativeModelContextProbe(transport: transport))

        let initial = try store.runConfigurationSnapshot(for: .litellm)
        XCTAssertNil(initial.liveContextProof)
        XCTAssertEqual(try store.chatConfiguration(for: .litellm).contextCapacity?.source, .serverAdvertised)

        let proof = try await store.measureQwenWorkerContext()
        XCTAssertEqual(proof.provenContextLimit, 32_692)
        let snapshot = try store.runConfigurationSnapshot(for: .litellm)
        XCTAssertEqual(snapshot.liveContextProof, proof)
        XCTAssertEqual(try store.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
        let budget = try NativeQwenContextNegotiation.workerBudget(
            for: snapshot.connection,
            liveProof: snapshot.liveContextProof
        )
        XCTAssertEqual(budget.evidence, .liveConfirmed)
        XCTAssertEqual(budget.confirmedContextLimit, 32_692)
        XCTAssertEqual(budget.effectiveContextLimit, 32_692)
        XCTAssertEqual(budget.effectiveInputTokens, 16_384)
        XCTAssertEqual(try store.qwenWorkerBudget().evidence, .liveConfirmed)
        XCTAssertEqual(try store.qwenWorkerBudget().effectiveInputTokens, 16_384)

        let requests = await transport.requests
        XCTAssertEqual(requests.count, 3)
        XCTAssertNotEqual(requests[0].httpBody, requests[1].httpBody)
        let firstRequestBody = try XCTUnwrap(requests.first?.httpBody)
        let firstRequest = try XCTUnwrap(JSONSerialization.jsonObject(with: firstRequestBody) as? [String: Any])
        XCTAssertEqual(Set(firstRequest.keys),
                       ["model", "messages", "max_tokens", "temperature", "stream", "chat_template_kwargs"])
        XCTAssertEqual(firstRequest["model"] as? String, NativeQwenContextNegotiation.modelID)
        XCTAssertEqual(firstRequest["max_tokens"] as? Int, 1_024)
        XCTAssertEqual(firstRequest["stream"] as? Bool, false)
        XCTAssertNil(firstRequest["tools"])
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer test-qwen-key")
        XCTAssertEqual(requests[0].timeoutInterval, 300)
        let messages = try XCTUnwrap(firstRequest["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 1)
        let finalRequestBody = try XCTUnwrap(requests.last?.httpBody)
        let finalRequest = try XCTUnwrap(JSONSerialization.jsonObject(with: finalRequestBody) as? [String: Any])
        XCTAssertEqual(finalRequest["max_tokens"] as? Int, 8_192)
        XCTAssertEqual(Set(finalRequest.keys), Set(firstRequest.keys))
        try await Self.assertNoThinkingProfile(transport.requests)
    }

    func test74NQwen4ProbePreservesHistoricalTotalWindowProofContract() async throws {
        let transport = QwenPreflightTransport { request in
            let prompt = try Self.prompt(in: request)
            guard let first = Self.marker(named: "FIRST:", in: prompt),
                  let last = Self.marker(named: "LAST:", in: prompt) else {
                throw NativeModelContextProbeError.malformedResponse
            }
            return try Self.response(for: request,
                promptTokens: prompt.contains("context-fill-200") ? 24_500 : 1_000,
                content: "\(first) \(last)")
        }
        let store = try await makeStore(contextProbe: NativeModelContextProbe(transport: transport),
            modelID: "SP-qwen4:35b")
        let proof = try await store.measureQwenWorkerContext()
        XCTAssertEqual(proof.modelID, "SP-qwen4:35b")
        XCTAssertEqual(proof.provenContextLimit, 32_692)
        XCTAssertEqual(proof.requestedOutputTokens, 8_192)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 3)
        for request in requests {
            let body = try XCTUnwrap(request.httpBody)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(object["model"] as? String, "SP-qwen4:35b")
            XCTAssertEqual(request.url?.host, "127.0.0.1")
        }
        try Self.assertNoThinkingProfile(requests)
    }

    func testManual131KProbeUsesLowOutputSizingBeforeExactFinalProof() async throws {
        let transport = QwenPreflightTransport { request in
            guard let body = request.httpBody,
                  let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let messages = object["messages"] as? [[String: Any]],
                  let prompt = messages.first?["content"] as? String,
                  let first = Self.marker(named: "FIRST:", in: prompt),
                  let last = Self.marker(named: "LAST:", in: prompt) else {
                throw NativeModelContextProbeError.malformedResponse
            }
            let repeats = Self.fillRepeats(in: prompt)
            let promptTokens: Int
            switch repeats {
            case 512:
                promptTokens = 3_338
            case 18_769...:
                promptTokens = 126_899
            default:
                promptTokens = 122_200
            }
            return try Self.response(
                for: request,
                promptTokens: promptTokens,
                content: "\(first) \(last)"
            )
        }
        let store = try await makeStore(
            contextProbe: NativeModelContextProbe(transport: transport),
            customContextLimit: 131_072,
            advertisedContextLimit: nil
        )

        let proof = try await store.measureQwenWorkerContext()
        XCTAssertEqual(proof.serverObservedInputTokens, 122_200)
        XCTAssertEqual(proof.requestedOutputTokens, 8_192)
        XCTAssertEqual(proof.provenContextLimit, 130_392)

        let requests = await transport.requests
        XCTAssertGreaterThanOrEqual(requests.count, 4)
        let reserves = try requests.map { request -> Int in
            let body = try XCTUnwrap(request.httpBody)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            return try XCTUnwrap(object["max_tokens"] as? Int)
        }
        XCTAssertTrue(reserves.dropLast().allSatisfy { $0 == 1_024 })
        XCTAssertEqual(reserves.last, 8_192)
        let finalPrompt = try Self.prompt(in: XCTUnwrap(requests.last))
        let sizingPrompt = try Self.prompt(in: XCTUnwrap(requests.dropLast().last))
        XCTAssertEqual(finalPrompt, sizingPrompt)
        try await Self.assertNoThinkingProfile(transport.requests)
    }

    func testManual131KProbeContinuesAfterAnAcceptedSizingUndershoot() async throws {
        let transport = QwenPreflightTransport { request in
            guard let body = request.httpBody,
                  let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let messages = object["messages"] as? [[String: Any]],
                  let prompt = messages.first?["content"] as? String,
                  let first = Self.marker(named: "FIRST:", in: prompt),
                  let last = Self.marker(named: "LAST:", in: prompt) else {
                throw NativeModelContextProbeError.malformedResponse
            }
            let promptTokens: Int
            switch Self.fillRepeats(in: prompt) {
            case 512:
                promptTokens = 3_338
            case 18_769:
                // The first scaled sizing request is valid but still well
                // below the accepted 131K proof band.
                promptTokens = 115_000
            default:
                promptTokens = 122_200
            }
            return try Self.response(for: request, promptTokens: promptTokens, content: "\(first) \(last)")
        }
        let store = try await makeStore(
            contextProbe: NativeModelContextProbe(transport: transport),
            customContextLimit: 131_072,
            advertisedContextLimit: nil
        )

        let proof = try await store.measureQwenWorkerContext()
        XCTAssertEqual(proof.serverObservedInputTokens, 122_200)
        let requests = await transport.requests
        XCTAssertGreaterThanOrEqual(requests.count, 4)
        XCTAssertEqual(try Self.fillRepeats(in: Self.prompt(in: requests[1])), 18_769)
        XCTAssertGreaterThan(try Self.fillRepeats(in: Self.prompt(in: requests[2])), 18_769)
        XCTAssertEqual(try Self.outputReserve(in: requests.last!), 8_192)
        try await Self.assertNoThinkingProfile(transport.requests)
    }

    func testManual131KProbeDoesNotPromoteAfterFinalEightKRequestIsRejected() async throws {
        let transport = QwenPreflightTransport { request in
            guard let body = request.httpBody,
                  let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let messages = object["messages"] as? [[String: Any]],
                  let prompt = messages.first?["content"] as? String,
                  let first = Self.marker(named: "FIRST:", in: prompt),
                  let last = Self.marker(named: "LAST:", in: prompt) else {
                throw NativeModelContextProbeError.malformedResponse
            }
            if try Self.outputReserve(in: request) == 8_192 {
                return try Self.response(for: request, statusCode: 400, promptTokens: 0, content: "")
            }
            let promptTokens = Self.fillRepeats(in: prompt) == 512 ? 3_338 : 122_200
            return try Self.response(for: request, promptTokens: promptTokens, content: "\(first) \(last)")
        }
        let store = try await makeStore(
            contextProbe: NativeModelContextProbe(transport: transport),
            customContextLimit: 131_072,
            advertisedContextLimit: nil
        )

        do {
            _ = try await store.measureQwenWorkerContext()
            XCTFail("A rejected final 8K request must not create a live proof")
        } catch {
            XCTAssertEqual(error as? NativeModelContextProbeError, .finalProofRejected)
        }
        XCTAssertNil(try store.runConfigurationSnapshot(for: .litellm).liveContextProof)
        try await Self.assertNoThinkingProfile(transport.requests)
    }

    func testManual131KProbeReportsMissingMarkersFromFinalEightKRequest() async throws {
        let transport = QwenPreflightTransport { request in
            guard let body = request.httpBody,
                  let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let messages = object["messages"] as? [[String: Any]],
                  let prompt = messages.first?["content"] as? String,
                  let first = Self.marker(named: "FIRST:", in: prompt),
                  let last = Self.marker(named: "LAST:", in: prompt) else {
                throw NativeModelContextProbeError.malformedResponse
            }
            let promptTokens = Self.fillRepeats(in: prompt) == 512 ? 3_338 : 122_200
            let content = try Self.outputReserve(in: request) == 8_192 ? first : "\(first) \(last)"
            return try Self.response(for: request, promptTokens: promptTokens, content: content)
        }
        let store = try await makeStore(
            contextProbe: NativeModelContextProbe(transport: transport),
            customContextLimit: 131_072,
            advertisedContextLimit: nil
        )

        do {
            _ = try await store.measureQwenWorkerContext()
            XCTFail("A final response without the end marker must not create a live proof")
        } catch {
            XCTAssertEqual(error as? NativeModelContextProbeError, .finalProofMissingBoundaryMarkers)
        }
        XCTAssertNil(try store.runConfigurationSnapshot(for: .litellm).liveContextProof)
        try await Self.assertNoThinkingProfile(transport.requests)
    }

    func testManual131KProbeReportsFinalInputOutsideProofBand() async throws {
        let transport = QwenPreflightTransport { request in
            guard let body = request.httpBody,
                  let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let messages = object["messages"] as? [[String: Any]],
                  let prompt = messages.first?["content"] as? String,
                  let first = Self.marker(named: "FIRST:", in: prompt),
                  let last = Self.marker(named: "LAST:", in: prompt) else {
                throw NativeModelContextProbeError.malformedResponse
            }
            let promptTokens: Int
            if Self.fillRepeats(in: prompt) == 512 {
                promptTokens = 3_338
            } else if try Self.outputReserve(in: request) == 8_192 {
                promptTokens = 121_000
            } else {
                promptTokens = 122_200
            }
            return try Self.response(for: request, promptTokens: promptTokens, content: "\(first) \(last)")
        }
        let store = try await makeStore(
            contextProbe: NativeModelContextProbe(transport: transport),
            customContextLimit: 131_072,
            advertisedContextLimit: nil
        )

        do {
            _ = try await store.measureQwenWorkerContext()
            XCTFail("A final response outside the proof band must not create a live proof")
        } catch {
            XCTAssertEqual(error as? NativeModelContextProbeError, .finalProofInputOutsideCoverage)
        }
        XCTAssertNil(try store.runConfigurationSnapshot(for: .litellm).liveContextProof)
        try await Self.assertNoThinkingProfile(transport.requests)
    }

    func testManual131KProbeBisectionsOpaqueSizingRejectionWithoutReadingItsBody() async throws {
        let transport = QwenPreflightTransport { request in
            guard let body = request.httpBody,
                  let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let messages = object["messages"] as? [[String: Any]],
                  let prompt = messages.first?["content"] as? String,
                  let first = Self.marker(named: "FIRST:", in: prompt),
                  let last = Self.marker(named: "LAST:", in: prompt) else {
                throw NativeModelContextProbeError.malformedResponse
            }
            let repeats = Self.fillRepeats(in: prompt)
            if repeats >= 18_769 {
                return try Self.response(for: request, statusCode: 400, promptTokens: 0, content: "")
            }
            let promptTokens: Int
            switch repeats {
            case 512: promptTokens = 3_338
            case 9_640: promptTokens = 65_000
            case 14_204: promptTokens = 96_000
            case 16_486: promptTokens = 111_000
            case 17_627: promptTokens = 119_000
            default: promptTokens = 122_200
            }
            return try Self.response(for: request, promptTokens: promptTokens, content: "\(first) \(last)")
        }
        let store = try await makeStore(
            contextProbe: NativeModelContextProbe(transport: transport),
            customContextLimit: 131_072,
            advertisedContextLimit: nil
        )

        let proof = try await store.measureQwenWorkerContext()
        XCTAssertEqual(proof.serverObservedInputTokens, 122_200)
        let requests = await transport.requests
        XCTAssertGreaterThanOrEqual(requests.count, 8)
        XCTAssertEqual(try Self.outputReserve(in: requests[1]), 1_024)
        XCTAssertEqual(try Self.fillRepeats(in: Self.prompt(in: requests[1])), 18_769)
        XCTAssertEqual(try Self.outputReserve(in: requests.last!), 8_192)
        try await Self.assertNoThinkingProfile(transport.requests)
    }

    func testManual131KProbeContinuesPastEightSizingAttemptsAfterTightRejection() async throws {
        let transport = QwenPreflightTransport { request in
            guard let body = request.httpBody,
                  let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let messages = object["messages"] as? [[String: Any]],
                  let prompt = messages.first?["content"] as? String,
                  let first = Self.marker(named: "FIRST:", in: prompt),
                  let last = Self.marker(named: "LAST:", in: prompt) else {
                throw NativeModelContextProbeError.malformedResponse
            }
            let repeats = Self.fillRepeats(in: prompt)
            if repeats == 18_099 {
                return try Self.response(for: request, statusCode: 400, promptTokens: 0, content: "")
            }
            let promptTokens: Int
            switch repeats {
            case 512: promptTokens = 3_338
            case 18_769: promptTokens = 126_899
            case 17_549: promptTokens = 121_000
            case 17_824: promptTokens = 121_500
            case 17_961: promptTokens = 122_200
            default: promptTokens = 3_338 + ((repeats - 512) * 6_866 / 1_000)
            }
            return try Self.response(for: request, promptTokens: promptTokens, content: "\(first) \(last)")
        }
        let store = try await makeStore(
            contextProbe: NativeModelContextProbe(transport: transport),
            customContextLimit: 131_072,
            advertisedContextLimit: nil
        )

        let proof = try await store.measureQwenWorkerContext()
        XCTAssertEqual(proof.serverObservedInputTokens, 122_200)
        let requests = await transport.requests
        XCTAssertGreaterThan(requests.count, 9,
                             "The proof needs calibration, eight sizing requests, and its final 8K request.")
        XCTAssertEqual(try Self.fillRepeats(in: Self.prompt(in: requests[9])), 17_961)
        XCTAssertEqual(try Self.outputReserve(in: requests.last!), 8_192)
        try await Self.assertNoThinkingProfile(transport.requests)
    }

    func testManual131KProbeReportsBoundedSizingEvidenceOnAttemptLimit() async throws {
        let transport = QwenPreflightTransport { request in
            guard let body = request.httpBody,
                  let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let messages = object["messages"] as? [[String: Any]],
                  let prompt = messages.first?["content"] as? String,
                  let first = Self.marker(named: "FIRST:", in: prompt),
                  let last = Self.marker(named: "LAST:", in: prompt) else {
                throw NativeModelContextProbeError.malformedResponse
            }
            let promptTokens = Self.fillRepeats(in: prompt) == 512 ? 3_338 : 121_700
            return try Self.response(for: request, promptTokens: promptTokens, content: "\(first) \(last)")
        }
        let store = try await makeStore(
            contextProbe: NativeModelContextProbe(transport: transport),
            customContextLimit: 131_072,
            advertisedContextLimit: nil
        )

        do {
            _ = try await store.measureQwenWorkerContext()
            XCTFail("A sizing loop below the proof band must not promote capacity")
        } catch let NativeModelContextProbeError.sizingDidNotConverge(diagnostics) {
            XCTAssertEqual(diagnostics.termination, .attemptLimit)
            XCTAssertEqual(diagnostics.minimumRequiredInputTokens, 121_856)
            XCTAssertEqual(diagnostics.maximumRequiredInputTokens, 122_880)
            XCTAssertEqual(diagnostics.sizingAttempts, 12)
            XCTAssertEqual(diagnostics.closestAcceptedInputTokens, 121_700)
            XCTAssertEqual(diagnostics.acceptedSizingAttempts, 12)
            XCTAssertEqual(diagnostics.rejectedSizingAttempts, 0)
            XCTAssertEqual(NativeModelContextProbeError.sizingDidNotConverge(diagnostics).errorDescription,
                           "Qwen context verification reached its safe sizing limit: required 121856–122880 input tokens; after 12 attempts the closest accepted measurement was 121700; 0 sizing request(s) were rejected. Fusion kept the conservative context budget.")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertNil(try store.runConfigurationSnapshot(for: .litellm).liveContextProof)
        try await Self.assertNoThinkingProfile(transport.requests)
    }

    func testManual131KProbeUsesTighterRejectedBoundAfterAnAcceptedOvershoot() async throws {
        let transport = QwenPreflightTransport { request in
            guard let body = request.httpBody,
                  let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let messages = object["messages"] as? [[String: Any]],
                  let prompt = messages.first?["content"] as? String,
                  let first = Self.marker(named: "FIRST:", in: prompt),
                  let last = Self.marker(named: "LAST:", in: prompt) else {
                throw NativeModelContextProbeError.malformedResponse
            }
            let repeats = Self.fillRepeats(in: prompt)
            if repeats == 18_099 {
                return try Self.response(for: request, statusCode: 400, promptTokens: 0, content: "")
            }
            let promptTokens: Int
            switch repeats {
            case 512:
                promptTokens = 3_338
            case 18_769:
                promptTokens = 126_899
            case 17_824:
                promptTokens = 122_200
            default:
                promptTokens = 3_338 + ((repeats - 512) * 6_866 / 1_000)
            }
            return try Self.response(for: request, promptTokens: promptTokens, content: "\(first) \(last)")
        }
        let store = try await makeStore(
            contextProbe: NativeModelContextProbe(transport: transport),
            customContextLimit: 131_072,
            advertisedContextLimit: nil
        )

        let proof = try await store.measureQwenWorkerContext()
        XCTAssertEqual(proof.serverObservedInputTokens, 122_200)
        let requests = await transport.requests
        let repeats = try requests.map { try Self.fillRepeats(in: Self.prompt(in: $0)) }
        XCTAssertEqual(repeats.prefix(3), [512, 18_769, 18_099])
        XCTAssertTrue(repeats.dropFirst(3).contains(where: { $0 < 18_099 }),
                      "A tighter rejected upper bound must prevent a repeated rejected request.")
        let finalRequest = try XCTUnwrap(requests.last)
        XCTAssertEqual(try Self.outputReserve(in: finalRequest), 8_192)
        try await Self.assertNoThinkingProfile(transport.requests)
    }

    func testManualContextTargetStaysConservativeUntilTheMarkerProbeVerifiesIt() async throws {
        let transport = QwenPreflightTransport { request in
            guard let body = request.httpBody,
                  let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let messages = object["messages"] as? [[String: Any]],
                  let prompt = messages.first?["content"] as? String,
                  let first = Self.marker(named: "FIRST:", in: prompt),
                  let last = Self.marker(named: "LAST:", in: prompt) else {
                throw NativeModelContextProbeError.malformedResponse
            }
            let promptTokens = prompt.contains("context-fill-200") ? 24_500 : 1_000
            return try Self.response(
                for: request,
                promptTokens: promptTokens,
                content: "\(first) \(last)"
            )
        }
        let store = try await makeStore(
            contextProbe: NativeModelContextProbe(transport: transport),
            customContextLimit: 32_768,
            advertisedContextLimit: nil
        )

        XCTAssertEqual(try store.qwenWorkerBudget().evidence, .conservativeFallback)
        XCTAssertEqual(try store.qwenWorkerBudget().effectiveInputTokens, 6_144)

        _ = try await store.measureQwenWorkerContext()
        let budget = try store.qwenWorkerBudget()
        XCTAssertEqual(budget.evidence, .liveConfirmed)
        XCTAssertNil(budget.advertisedContextLimit)
        XCTAssertEqual(budget.confirmedContextLimit, 32_692)
        XCTAssertEqual(budget.effectiveInputTokens, 16_384)
        try await Self.assertNoThinkingProfile(transport.requests)
    }

    func testMissingBoundaryMarkersCannotPromoteWorkerBudget() async throws {
        let transport = QwenPreflightTransport { request in
            try Self.response(for: request, promptTokens: 1_000, content: "not the requested markers")
        }
        let store = try await makeStore(contextProbe: NativeModelContextProbe(transport: transport))

        do {
            _ = try await store.measureQwenWorkerContext()
            XCTFail("Missing markers must not create a live proof")
        } catch {
            XCTAssertEqual(error as? NativeModelContextProbeError, .missingBoundaryMarkers)
        }
        let snapshot = try store.runConfigurationSnapshot(for: .litellm)
        XCTAssertNil(snapshot.liveContextProof)
        XCTAssertEqual(
            try NativeQwenContextNegotiation.workerBudget(
                for: snapshot.connection,
                liveProof: snapshot.liveContextProof
            ).effectiveInputTokens,
            6_144
        )
        try await Self.assertNoThinkingProfile(transport.requests)
    }

    func testAReopenedStoreCannotReuseThePriorProcessContextProof() async throws {
        let proof = try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: endpoint,
            modelID: NativeQwenContextNegotiation.modelID,
            serverObservedInputTokens: 24_500,
            requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: true
        )
        let preferences = QwenPreflightPreferences()
        let first = try await makeStore(preferences: preferences, contextProbe: QwenPreflightFixedProbe(proof: proof))
        _ = try await first.measureQwenWorkerContext()
        XCTAssertNotNil(try first.runConfigurationSnapshot(for: .litellm).liveContextProof)

        let reopened = NativeModelConnectionStore(
            preferences: preferences,
            vault: QwenPreflightVault(),
            catalog: QwenPreflightCatalog(),
            contextProbe: QwenPreflightFixedProbe(proof: proof)
        )
        await reopened.load()
        XCTAssertNil(try reopened.runConfigurationSnapshot(for: .litellm).liveContextProof)
        XCTAssertNotEqual(try reopened.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
    }

    func testConfigurationChangeWhileProbeIsInFlightCannotPublishItsProof() async throws {
        let proof = try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: endpoint,
            modelID: NativeQwenContextNegotiation.modelID,
            serverObservedInputTokens: 24_500,
            requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: true
        )
        let gate = QwenPreflightProbeGate(proof: proof)
        let store = try await makeStore(contextProbe: QwenPreflightGatedProbe(gate: gate))

        let measurement = Task { @MainActor in
            try await store.measureQwenWorkerContext()
        }
        await gate.waitUntilEntered()
        try await store.save(
            kind: .litellm,
            baseURL: endpoint,
            modelID: NativeQwenContextNegotiation.modelID,
            customContextLimit: 32_768,
            advertisedContextLimit: 32_768,
            apiKeyUpdate: .unchanged
        )
        await gate.release()

        do {
            _ = try await measurement.value
            XCTFail("A proof from an obsolete configuration revision must not be retained")
        } catch {
            XCTAssertEqual(error as? NativeModelConnectionError, .busy)
        }
        XCTAssertNil(try store.runConfigurationSnapshot(for: .litellm).liveContextProof)
    }

    func testFailedRecheckWithdrawsAnEarlierSameRevisionProof() async throws {
        let proof = try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: endpoint,
            modelID: NativeQwenContextNegotiation.modelID,
            serverObservedInputTokens: 24_500,
            requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: true
        )
        let probe = QwenPreflightSequenceProbe(results: [.proof(proof), .missingMarkers])
        let store = try await makeStore(contextProbe: probe)
        _ = try await store.measureQwenWorkerContext()
        XCTAssertNotNil(try store.runConfigurationSnapshot(for: .litellm).liveContextProof)

        do {
            _ = try await store.measureQwenWorkerContext()
            XCTFail("A rejected recheck must withdraw the prior proof")
        } catch {
            XCTAssertEqual(error as? NativeModelContextProbeError, .missingBoundaryMarkers)
        }
        XCTAssertNil(try store.runConfigurationSnapshot(for: .litellm).liveContextProof)
    }

    func testOlderSuccessCannotRestoreAuthorityAfterNewerProbeFails() async throws {
        let proof = try NativeModelContextLiveProof(
            kind: .litellm,
            baseURL: endpoint,
            modelID: NativeQwenContextNegotiation.modelID,
            serverObservedInputTokens: 24_500,
            requestedOutputTokens: 8_192,
            preservedBoundaryMarkers: true
        )
        let probe = QwenPreflightOverlappingProbe(proof: proof)
        let store = try await makeStore(contextProbe: probe)

        let older = Task { @MainActor in try await store.measureQwenWorkerContext() }
        await probe.waitUntilEntered(1)
        let newer = Task { @MainActor in try await store.measureQwenWorkerContext() }
        await probe.waitUntilEntered(2)
        do {
            _ = try await newer.value
            XCTFail("The newer probe is intentionally rejected")
        } catch {
            XCTAssertEqual(error as? NativeModelContextProbeError, .missingBoundaryMarkers)
        }
        await probe.releaseOlderSuccess()
        do {
            _ = try await older.value
            XCTFail("An older success must not publish after a newer probe supersedes it")
        } catch {
            XCTAssertEqual(error as? NativeModelConnectionError, .busy)
        }
        XCTAssertNil(try store.runConfigurationSnapshot(for: .litellm).liveContextProof)
    }

    private func makeStore(
        preferences: QwenPreflightPreferences? = nil,
        contextProbe: any NativeModelContextProbing,
        customContextLimit: Int? = nil,
        advertisedContextLimit: Int? = 32_768,
        modelID: String = NativeQwenContextNegotiation.modelID
    ) async throws -> NativeModelConnectionStore {
        let preferences = preferences ?? QwenPreflightPreferences()
        let store = NativeModelConnectionStore(
            preferences: preferences,
            vault: QwenPreflightVault(),
            catalog: QwenPreflightCatalog(modelID: modelID),
            contextProbe: contextProbe
        )
        await store.load()
        _ = try await store.discoveredModels(
            kind: .litellm,
            baseURL: endpoint,
            apiKeyUpdate: .replace("test-qwen-key")
        )
        try await store.save(
            kind: .litellm,
            baseURL: endpoint,
            modelID: modelID,
            customContextLimit: customContextLimit,
            advertisedContextLimit: advertisedContextLimit,
            apiKeyUpdate: .replace("test-qwen-key")
        )
        return store
    }

    nonisolated private static func marker(named label: String, in prompt: String) -> String? {
        guard let range = prompt.range(of: label) else { return nil }
        return prompt[range.upperBound...].split(whereSeparator: { $0 == " " || $0 == "\n" }).first.map(String.init)
    }

    nonisolated private static func fillRepeats(in prompt: String) -> Int {
        prompt.split(separator: "\n").count { $0.hasPrefix("context-fill-") }
    }

    nonisolated private static func prompt(in request: URLRequest) throws -> String {
        let body = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try XCTUnwrap(object["messages"] as? [[String: Any]])
        return try XCTUnwrap(messages.first?["content"] as? String)
    }

    /// Every synthetic calibration, sizing and final request uses the same
    /// exact no-thinking profile as ordinary and worker Qwen requests, and
    /// stays tool-free. A numeric 0 is not accepted in place of JSON false.
    nonisolated private static func assertNoThinkingProfile(
        _ requests: [URLRequest], file: StaticString = #filePath, line: UInt = #line
    ) throws {
        XCTAssertFalse(requests.isEmpty, "the probe sent no requests", file: file, line: line)
        for (index, request) in requests.enumerated() {
            let label = "probe request \(index + 1) of \(requests.count)"
            let body = try XCTUnwrap(request.httpBody, label, file: file, line: line)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any], label,
                                       file: file, line: line)
            let kwargs = try XCTUnwrap(object["chat_template_kwargs"] as? [String: Any], label,
                                       file: file, line: line)
            XCTAssertEqual(Set(kwargs.keys), ["enable_thinking"], label, file: file, line: line)
            let flag = try XCTUnwrap(kwargs["enable_thinking"] as? NSNumber, label, file: file, line: line)
            XCTAssertEqual(CFGetTypeID(flag), CFBooleanGetTypeID(), label, file: file, line: line)
            XCTAssertFalse(flag.boolValue, label, file: file, line: line)
            XCTAssertNil(object["tools"], label, file: file, line: line)
            XCTAssertNil(object["tool_choice"], label, file: file, line: line)
        }
    }

    nonisolated private static func outputReserve(in request: URLRequest) throws -> Int {
        let body = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        return try XCTUnwrap(object["max_tokens"] as? Int)
    }

    nonisolated private static func response(
        for request: URLRequest,
        statusCode: Int = 200,
        promptTokens: Int,
        content: String
    ) throws -> NativeHTTPResult {
        guard let url = request.url else { throw NativeModelContextProbeError.malformedResponse }
        let body = try JSONSerialization.data(withJSONObject: [
            "usage": ["prompt_tokens": promptTokens],
            "choices": [["message": ["content": content]]],
        ])
        return .init(statusCode: statusCode, url: url, mimeType: "application/json", data: body)
    }
}

private struct QwenPreflightFixedProbe: NativeModelContextProbing {
    let proof: NativeModelContextLiveProof
    func prove(_ snapshot: NativeModelRunConfigurationSnapshot) async throws -> NativeModelContextLiveProof { proof }
}

private struct QwenPreflightGatedProbe: NativeModelContextProbing {
    let gate: QwenPreflightProbeGate
    func prove(_ snapshot: NativeModelRunConfigurationSnapshot) async throws -> NativeModelContextLiveProof {
        await gate.waitForRelease()
    }
}

private actor QwenPreflightProbeGate {
    private let proof: NativeModelContextLiveProof
    private var entered = false
    private var released = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    init(proof: NativeModelContextLiveProof) {
        self.proof = proof
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { continuation in
            entryWaiters.append(continuation)
        }
    }

    func waitForRelease() async -> NativeModelContextLiveProof {
        entered = true
        let waiters = entryWaiters
        entryWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if !released {
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }
        return proof
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private actor QwenPreflightSequenceProbe: NativeModelContextProbing {
    enum Result: Sendable {
        case proof(NativeModelContextLiveProof)
        case missingMarkers
    }

    private var results: [Result]

    init(results: [Result]) {
        self.results = results
    }

    func prove(_ snapshot: NativeModelRunConfigurationSnapshot) throws -> NativeModelContextLiveProof {
        guard !results.isEmpty else { throw NativeModelContextProbeError.unavailable }
        switch results.removeFirst() {
        case .proof(let proof): return proof
        case .missingMarkers: throw NativeModelContextProbeError.missingBoundaryMarkers
        }
    }
}

private actor QwenPreflightOverlappingProbe: NativeModelContextProbing {
    private let proof: NativeModelContextLiveProof
    private var enteredCount = 0
    private var entryWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var olderRelease: CheckedContinuation<Void, Never>?

    init(proof: NativeModelContextLiveProof) {
        self.proof = proof
    }

    func prove(_ snapshot: NativeModelRunConfigurationSnapshot) async throws -> NativeModelContextLiveProof {
        enteredCount += 1
        let ready = entryWaiters.filter { $0.0 <= enteredCount }
        entryWaiters.removeAll { $0.0 <= enteredCount }
        ready.forEach { $0.1.resume() }
        if enteredCount == 1 {
            await withCheckedContinuation { olderRelease = $0 }
            return proof
        }
        throw NativeModelContextProbeError.missingBoundaryMarkers
    }

    func waitUntilEntered(_ expectedCount: Int) async {
        guard enteredCount < expectedCount else { return }
        await withCheckedContinuation { entryWaiters.append((expectedCount, $0)) }
    }

    func releaseOlderSuccess() {
        olderRelease?.resume()
        olderRelease = nil
    }
}
