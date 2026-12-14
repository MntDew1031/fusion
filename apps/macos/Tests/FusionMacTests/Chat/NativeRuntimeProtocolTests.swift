import CryptoKit
import Foundation
import XCTest
@testable import FusionMac

final class NativeRuntimeProtocolTests: XCTestCase {
    func testInvalidToolCallDiagnosticRequiresExactSafeShape() throws {
        let safe = Data(#"{"type":"invalid-tool-call","requestId":"fixture","reason":"invalid-json","preview":"{\"x\":x}"}"#.utf8)
        let envelope = try JSONDecoder().decode(NativeRuntimeOutputEnvelope.self, from: safe)
        XCTAssertEqual(envelope.invalidToolCall?.reason, .invalidJSON)
        XCTAssertEqual(envelope.invalidToolCall?.preview, #"{"x":x}"#)
        for json in [
            #"{"type":"invalid-tool-call","requestId":"fixture","reason":"unknown-tool","preview":"{\"secret\":x}"}"#,
            #"{"type":"invalid-tool-call","requestId":"fixture","reason":"invalid-arguments","preview":"token"}"#,
            #"{"type":"invalid-tool-call","requestId":"fixture","reason":"other","preview":"{}"}"#,
            #"{"type":"invalid-tool-call","requestId":"fixture","reason":"invalid-json","preview":"{}","raw":"private"}"#,
        ] {
            XCTAssertThrowsError(try JSONDecoder().decode(NativeRuntimeOutputEnvelope.self, from: Data(json.utf8)))
        }
    }

    func testModelProgressRequiresExactEnvelopeAndCarriesNoContent() throws {
        let data = Data(#"{"type":"model-progress","requestId":"fixture"}"#.utf8)
        let envelope = try JSONDecoder().decode(NativeRuntimeOutputEnvelope.self, from: data)
        XCTAssertEqual(envelope.type, "model-progress")
        XCTAssertNil(envelope.text)
        for json in [#"{"type":"model-progress"}"#, #"{"type":"model-progress","requestId":"fixture","text":"keepalive"}"#, #"{"type":"model-progress","requestId":"fixture","tokens":1}"#] {
            XCTAssertThrowsError(try JSONDecoder().decode(NativeRuntimeOutputEnvelope.self, from: Data(json.utf8)))
        }
    }

    func testContextualConversationAllows32KAndLegacyStillRejectsIt() throws {
        let policy = try JSONDecoder().decode(NativeRuntimeContextPolicy.self, from: Data(#"{"version":1,"capacityTokens":131072,"capacityProvenance":"manual","outputReserveTokens":32768,"accountingPolicy":"estimated-openai-compatible-body-v1"}"#.utf8))
        let request = try NativeRuntimeGenerateRequest(prompt: "Synthetic", provider: .developerDefault,
            maximumOutputTokens: 32_768, contextPolicy: policy)
        XCTAssertNoThrow(try NativeRuntimeWireCodec.preflight(request))
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "Synthetic", provider: .developerDefault, maximumOutputTokens: 32_768))
        let workspace = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "Synthetic", provider: .developerDefault,
            maximumOutputTokens: 32_768, inferenceProfile: .localWorker, contextPolicy: policy, workspace: workspace))
        let repartitioned = try JSONDecoder().decode(NativeRuntimeContextPolicy.self, from: Data(#"{"version":1,"capacityTokens":130541,"capacityProvenance":"manual","outputReserveTokens":32768,"accountingPolicy":"estimated-openai-compatible-body-v1"}"#.utf8))
        let repartitionedRequest = try NativeRuntimeGenerateRequest(prompt: "Synthetic", provider: .developerDefault,
            maximumOutputTokens: 32_768, contextPolicy: repartitioned)
        XCTAssertNoThrow(try NativeRuntimeWireCodec.preflight(repartitionedRequest))
        let tooSmall = try JSONDecoder().decode(NativeRuntimeContextPolicy.self, from: Data(#"{"version":1,"capacityTokens":34000,"capacityProvenance":"manual","outputReserveTokens":32768,"accountingPolicy":"estimated-openai-compatible-body-v1"}"#.utf8))
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "Synthetic", provider: .developerDefault,
            maximumOutputTokens: 32_768, contextPolicy: tooSmall))
    }

    func testReasoningOverrideIsSubscriptionOnlyAndNeverEntersLocalRuntime() throws {
        let codex = NativeLocalModelProvider(kind: .codex, providerId: "codex", modelId: "fixture", baseUrl: "")
        let connection = UUID().uuidString
        let request = try NativeRuntimeGenerateRequest(prompt: "Synthetic", provider: codex,
            subscriptionConnectionID: connection, reasoningEffort: "future-effort")
        XCTAssertEqual(request.reasoningEffort, "future-effort")
        XCTAssertNoThrow(try NativeRuntimeWireCodec.preflight(request))
        XCTAssertThrowsError(try NativeRuntimeWireCodec.generate(request))
        XCTAssertNil(try NativeRuntimeGenerateRequest(prompt: "Default", provider: codex,
            subscriptionConnectionID: connection).reasoningEffort)
        for invalid in ["", "bad\nlevel", "hidden\u{200B}level", String(repeating: "x", count: 129)] {
            XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "Invalid", provider: codex,
                subscriptionConnectionID: connection, reasoningEffort: invalid))
        }
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "Local", provider: .developerDefault,
            reasoningEffort: "high"))
        let claude = NativeLocalModelProvider(kind: .claude, providerId: "claude", modelId: "fixture", baseUrl: "")
        let claudeRequest = try NativeRuntimeGenerateRequest(prompt: "Claude", provider: claude,
            subscriptionConnectionID: connection, reasoningEffort: "high")
        XCTAssertEqual(claudeRequest.reasoningEffort, "high")
        XCTAssertThrowsError(try NativeRuntimeWireCodec.generate(claudeRequest))
    }

    func testContextSummaryProfileEncodesExactlyAndOrdinaryRequestsOmitIt() throws {
        let ordinary = try NativeRuntimeGenerateRequest(prompt: "Code", provider: .developerDefault)
        let ordinaryPayload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: NativeRuntimeWireCodec.generate(ordinary)) as? [String: Any]
        )
        XCTAssertNil(ordinary.inferenceProfile)
        XCTAssertNil(ordinaryPayload["inferenceProfile"])

        let summary = try NativeRuntimeGenerateRequest(
            prompt: "Summarize", provider: .developerDefault,
            maximumOutputTokens: 768, inferenceProfile: .contextSummary
        )
        let summaryPayload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: NativeRuntimeWireCodec.generate(summary)) as? [String: Any]
        )
        XCTAssertEqual(summary.inferenceProfile, .contextSummary)
        XCTAssertEqual(summaryPayload["inferenceProfile"] as? String, "context-summary")
        XCTAssertEqual(summaryPayload["maxOutputTokens"] as? Int, 768)
    }

    func testLocalWorkerProfileEncodesAndRequiresANewWorkspaceTurn() throws {
        let workspace = try NativeWorkspaceConfiguration(
            grantID: UUID().uuidString.lowercased(), tools: ["readFile", "readFileRange"]
        )
        let resolution = try NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 32_768, provenance: .advertised), purpose: .conversation
        )
        let policy = try NativeRuntimeContextPolicy(resolution: resolution)
        let worker = try NativeRuntimeGenerateRequest(
            prompt: "Inspect the task-private checkout.", provider: .developerDefault,
            maximumOutputTokens: resolution.maximumOutputTokens,
            inferenceProfile: .localWorker, contextPolicy: policy, workspace: workspace
        )
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: NativeRuntimeWireCodec.generate(worker)) as? [String: Any]
        )
        XCTAssertEqual(worker.inferenceProfile, .localWorker)
        XCTAssertEqual(payload["inferenceProfile"] as? String, "local-worker")
        XCTAssertEqual((payload["workspace"] as? [String: Any])?["version"] as? Int, 1,
                       "A commandless Local Worker must retain its explicit worker identity outside workspace version.")

        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(
            prompt: "Missing workspace", provider: .developerDefault, inferenceProfile: .localWorker
        ))
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(
            prompt: "Missing policy", provider: .developerDefault,
            inferenceProfile: .localWorker, workspace: workspace
        ))
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(
            prompt: "With history", history: [.init(role: .user, content: "old")],
            provider: .developerDefault, maximumOutputTokens: resolution.maximumOutputTokens,
            inferenceProfile: .localWorker, contextPolicy: policy, workspace: workspace
        ))
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(
            prompt: "With file", provider: .developerDefault,
            maximumOutputTokens: resolution.maximumOutputTokens,
            inferenceProfile: .localWorker, contextPolicy: policy,
            fileAssistance: .init(contextID: UUID().uuidString.lowercased(), mode: .replace,
                                  displayName: "test.txt", text: "before"), workspace: workspace
        ))
    }

    func testContextSummaryProfileRejectsCapabilitiesAndOversizedOutput() throws {
        let workspace = try NativeWorkspaceConfiguration(
            grantID: UUID().uuidString.lowercased(), tools: ["readFile"]
        )
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(
            prompt: "Summary with tools", provider: .developerDefault,
            maximumOutputTokens: 768, inferenceProfile: .contextSummary,
            workspace: workspace
        ))
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(
            prompt: "Oversized summary", provider: .developerDefault,
            maximumOutputTokens: 2_049, inferenceProfile: .contextSummary
        ))
    }

    func testLocalOutputBudgetAllowsEightKButRejectsOverLimit() throws {
        let request = try NativeRuntimeGenerateRequest(prompt: "Code", provider: .developerDefault, maximumOutputTokens: 8192)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: NativeRuntimeWireCodec.generate(request)) as? [String: Any])
        XCTAssertEqual(payload["maxOutputTokens"] as? Int, 8192)
        XCTAssertNil(payload["contextPolicy"])
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "Code", provider: .developerDefault, maximumOutputTokens: 8193))
    }

    func testTurnOutputBudgetIsSeparateFromPerCallLimitAndLocalOnly() throws {
        let legacy = try NativeRuntimeGenerateRequest(prompt: "Legacy", provider: .developerDefault)
        let legacyPayload = try XCTUnwrap(JSONSerialization.jsonObject(with: NativeRuntimeWireCodec.generate(legacy)) as? [String: Any])
        XCTAssertNil(legacy.maximumTurnOutputTokens)
        XCTAssertNil(legacyPayload["maxTurnOutputTokens"])

        for amount in [64, NativeRuntimeGenerateRequest.defaultMaximumTurnOutputTokens, 65_536] {
            let request = try NativeRuntimeGenerateRequest(prompt: "Code", provider: .developerDefault,
                maximumOutputTokens: 2_048, maximumTurnOutputTokens: amount)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: NativeRuntimeWireCodec.generate(request)) as? [String: Any])
            XCTAssertEqual(payload["maxOutputTokens"] as? Int, 2_048)
            XCTAssertEqual(payload["maxTurnOutputTokens"] as? Int, amount)
            XCTAssertNoThrow(try NativeRuntimeWireCodec.preflight(request))
        }
        for amount in [0, 63, 65_537] {
            XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "Invalid", provider: .developerDefault,
                maximumTurnOutputTokens: amount))
        }
        let codex = NativeLocalModelProvider(kind: .codex, providerId: "codex", modelId: "fixture", baseUrl: "")
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "Subscription", provider: codex,
            maximumTurnOutputTokens: 64, subscriptionConnectionID: UUID().uuidString))
    }

    func testAttachmentEnvelopeRetainsOnlyApprovedBytesAndNeverExpandsOrdinaryPrompt() throws {
        let resolution = try NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 131_072, provenance: .manual), purpose: .conversation)
        let policy = try NativeRuntimeContextPolicy(resolution: resolution)
        let attachment = NativeRuntimeComposerAttachment(name: "fixture.txt", mediaType: "text/plain",
            bytes: Data(repeating: 97, count: 120_000))
        let gate = try NativeComposerMemoryPublication()
        let request = try NativeRuntimeGenerateRequest(prompt: "Review fixture", provider: .developerDefault,
            maximumOutputTokens: resolution.maximumOutputTokens, contextPolicy: policy,
            attachments: [attachment], attachmentPublication: gate)
        XCTAssertNoThrow(try NativeRuntimeWireCodec.preflight(request))
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: NativeRuntimeWireCodec.generate(request)) as? [String: Any])
        XCTAssertNil(encoded["attachmentPublication"])
        let item = try XCTUnwrap((encoded["attachments"] as? [[String: String]])?.first)
        XCTAssertEqual(Set(item.keys), ["name", "mediaType", "bytes"])
        XCTAssertEqual(Data(base64Encoded: item["bytes"] ?? ""), attachment.bytes)

        gate.revoke()
        XCTAssertFalse(gate.isCurrent)
        XCTAssertFalse(gate.result.authorize(grantID: gate.result.grantID))

        let largePrompt = try NativeRuntimeGenerateRequest(prompt: String(repeating: "x", count: 80_000),
            provider: .developerDefault, maximumOutputTokens: resolution.maximumOutputTokens,
            contextPolicy: policy, attachments: [attachment])
        XCTAssertThrowsError(try NativeRuntimeWireCodec.preflight(largePrompt)) {
            XCTAssertEqual($0 as? NativeRuntimeError, .frameTooLarge)
        }
    }

    func testContextPolicyIsDerivedFromOneResolutionAndEncodedExactly() throws {
        let resolution = try NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 32_768, provenance: .advertised),
            purpose: .conversation
        )
        let policy = try NativeRuntimeContextPolicy(resolution: resolution)
        let request = try NativeRuntimeGenerateRequest(
            prompt: "Continue coding",
            provider: .developerDefault,
            maximumOutputTokens: resolution.maximumOutputTokens,
            contextPolicy: policy
        )
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: NativeRuntimeWireCodec.generate(request)) as? [String: Any]
        )
        let encoded = try XCTUnwrap(payload["contextPolicy"] as? [String: Any])
        XCTAssertEqual(Set(encoded.keys), [
            "version", "capacityTokens", "capacityProvenance", "outputReserveTokens", "accountingPolicy",
        ])
        XCTAssertEqual(encoded["version"] as? Int, 1)
        XCTAssertEqual(encoded["capacityTokens"] as? Int, 32_768)
        XCTAssertEqual(encoded["capacityProvenance"] as? String, "advertised")
        XCTAssertEqual(encoded["outputReserveTokens"] as? Int, 8_192)
        XCTAssertEqual(encoded["accountingPolicy"] as? String, "estimated-openai-compatible-body-v1")
        XCTAssertEqual(try JSONDecoder().decode(NativeRuntimeContextPolicy.self,
            from: JSONEncoder().encode(policy)), policy)
    }

    func testOnlyLiveProvenAuthorizationExpandsWireEnvelopeWithoutExpandingOrdinaryRequests() throws {
        let manualResolution = try NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 131_072, provenance: .manual),
            purpose: .conversation)
        let expandedPrompt = String(repeating: "x", count: 80_000)
        let manualRequest = try NativeRuntimeGenerateRequest(
            prompt: expandedPrompt,
            provider: .developerDefault,
            maximumOutputTokens: manualResolution.maximumOutputTokens,
            contextPolicy: NativeRuntimeContextPolicy(resolution: manualResolution)
        )
        XCTAssertThrowsError(try NativeRuntimeWireCodec.preflight(manualRequest)) {
            XCTAssertEqual($0 as? NativeRuntimeError, .frameTooLarge)
        }
        let workspace = try NativeWorkspaceConfiguration(
            grantID: UUID().uuidString.lowercased(), tools: ["readFile"]
        )
        let manualWorkspaceRequest = try NativeRuntimeGenerateRequest(
            prompt: expandedPrompt,
            provider: .developerDefault,
            maximumOutputTokens: manualResolution.maximumOutputTokens,
            contextPolicy: NativeRuntimeContextPolicy(resolution: manualResolution),
            workspace: workspace
        )
        XCTAssertThrowsError(try NativeRuntimeWireCodec.preflight(manualWorkspaceRequest)) {
            XCTAssertEqual($0 as? NativeRuntimeError, .frameTooLarge)
        }

        let proof = try NativeModelContextLiveProof(
            kind: .ollama,
            baseURL: NativeLocalModelProvider.developerDefault.baseUrl,
            modelID: NativeLocalModelProvider.developerDefault.modelId,
            serverObservedInputTokens: 98_304,
            requestedOutputTokens: 32_768,
            preservedBoundaryMarkers: true)
        let provenCapacity = NativeModelContextCapacity(
            limit: 131_072, provenance: .manual).applying(
                liveProof: proof,
                kind: .ollama,
                baseURL: NativeLocalModelProvider.developerDefault.baseUrl,
                modelID: NativeLocalModelProvider.developerDefault.modelId)
        let provenResolution = try NativeChatContextBudgetPolicy.resolve(
            provenCapacity, purpose: .conversation)
        let request = try NativeRuntimeGenerateRequest(
            prompt: expandedPrompt,
            provider: .developerDefault,
            maximumOutputTokens: provenResolution.maximumOutputTokens,
            contextPolicy: NativeRuntimeContextPolicy(resolution: provenResolution),
            expandedFrameAuthorization: try NativeRuntimeExpandedFrameAuthorization.liveProven(
                resolution: provenResolution,
                provider: .developerDefault))
        XCTAssertNoThrow(try NativeRuntimeWireCodec.preflight(request))
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: NativeRuntimeWireCodec.generate(request)) as? [String: Any]
        )
        XCTAssertNil(payload["expandedFrameAuthorization"],
                     "Host-only frame authorization must never enter the runtime envelope.")
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(
            prompt: expandedPrompt,
            provider: .developerDefault
        ))
    }

    func testExpandedFrameAuthorizationIsBoundToExactProviderRouteModelAndCredential() throws {
        let provider = NativeLocalModelProvider.developerDefault
        let proof = try NativeModelContextLiveProof(
            kind: provider.kind,
            baseURL: provider.baseUrl,
            modelID: provider.modelId,
            serverObservedInputTokens: 98_304,
            requestedOutputTokens: 32_768,
            preservedBoundaryMarkers: true
        )
        let capacity = NativeModelContextCapacity(limit: 131_072, provenance: .manual).applying(
            liveProof: proof,
            kind: provider.kind,
            baseURL: provider.baseUrl,
            modelID: provider.modelId
        )
        let resolution = try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation)
        let policy = try NativeRuntimeContextPolicy(resolution: resolution)
        let authorization = try XCTUnwrap(
            NativeRuntimeExpandedFrameAuthorization.liveProven(
                resolution: resolution,
                provider: provider,
                apiKey: "credential-one"
            )
        )

        let mismatchedProviders = [
            NativeLocalModelProvider(
                kind: provider.kind, providerId: "other-provider",
                modelId: provider.modelId, baseUrl: provider.baseUrl),
            NativeLocalModelProvider(
                kind: provider.kind, providerId: provider.providerId,
                modelId: "other-model", baseUrl: provider.baseUrl),
            NativeLocalModelProvider(
                kind: provider.kind, providerId: provider.providerId,
                modelId: provider.modelId, baseUrl: "http://127.0.0.1:11435"),
        ]
        for mismatchedProvider in mismatchedProviders {
            XCTAssertThrowsError(try NativeRuntimeGenerateRequest(
                prompt: "Continue",
                provider: mismatchedProvider,
                maximumOutputTokens: resolution.maximumOutputTokens,
                contextPolicy: policy,
                expandedFrameAuthorization: authorization,
                apiKey: "credential-one"
            )) { error in
                XCTAssertEqual(error as? NativeRuntimeError, .unsafeCapabilities)
            }
        }
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(
            prompt: "Continue",
            provider: provider,
            maximumOutputTokens: resolution.maximumOutputTokens,
            contextPolicy: policy,
            expandedFrameAuthorization: authorization,
            apiKey: "credential-two"
        )) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .unsafeCapabilities)
        }
        XCTAssertNoThrow(try NativeRuntimeGenerateRequest(
            prompt: "Continue",
            provider: provider,
            maximumOutputTokens: resolution.maximumOutputTokens,
            contextPolicy: policy,
            expandedFrameAuthorization: authorization,
            apiKey: "credential-one"
        ))
    }

    func testContextPolicyTextEnvelopeRejectsPromptAndConversationOverflow() throws {
        let resolution = try NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 131_072, provenance: .manual),
            purpose: .conversation
        )
        let policy = try NativeRuntimeContextPolicy(resolution: resolution)
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(
            prompt: String(repeating: "x", count: NativeRuntimeProtocolV1.maximumContextPromptCharacters + 1),
            provider: .developerDefault,
            maximumOutputTokens: resolution.maximumOutputTokens,
            contextPolicy: policy
        ))
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(
            prompt: String(repeating: "p", count: 300_000),
            history: [.init(role: .user, content: String(repeating: "h", count: 224_289))],
            provider: .developerDefault,
            maximumOutputTokens: resolution.maximumOutputTokens,
            contextPolicy: policy
        ))
    }

    func testContextPolicyCannotBypassFixedAuthenticatedFrameLimitThroughJSONEscaping() throws {
        let proof = try NativeModelContextLiveProof(
            kind: .ollama,
            baseURL: NativeLocalModelProvider.developerDefault.baseUrl,
            modelID: NativeLocalModelProvider.developerDefault.modelId,
            serverObservedInputTokens: 98_304,
            requestedOutputTokens: 32_768,
            preservedBoundaryMarkers: true)
        let capacity = NativeModelContextCapacity(
            limit: 131_072, provenance: .manual).applying(
                liveProof: proof,
                kind: .ollama,
                baseURL: NativeLocalModelProvider.developerDefault.baseUrl,
                modelID: NativeLocalModelProvider.developerDefault.modelId)
        let resolution = try NativeChatContextBudgetPolicy.resolve(
            capacity, purpose: .conversation)
        let request = try NativeRuntimeGenerateRequest(
            prompt: String(repeating: "\u{1}", count: NativeRuntimeProtocolV1.maximumContextPromptCharacters),
            provider: .developerDefault,
            maximumOutputTokens: resolution.maximumOutputTokens,
            contextPolicy: NativeRuntimeContextPolicy(resolution: resolution),
            expandedFrameAuthorization: try NativeRuntimeExpandedFrameAuthorization.liveProven(
                resolution: resolution,
                provider: .developerDefault)
        )

        XCTAssertThrowsError(try NativeRuntimeWireCodec.preflight(request)) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .frameTooLarge)
        }
    }

    func testContextPolicyRejectsMalformedValuesOutputMismatchAndSubscriptions() throws {
        let invalidPolicies = [
            #"{"version":2,"capacityTokens":32768,"capacityProvenance":"manual","outputReserveTokens":2048,"accountingPolicy":"estimated-openai-compatible-body-v1"}"#,
            #"{"version":1,"capacityTokens":999,"capacityProvenance":"manual","outputReserveTokens":64,"accountingPolicy":"estimated-openai-compatible-body-v1"}"#,
            #"{"version":1,"capacityTokens":2000001,"capacityProvenance":"manual","outputReserveTokens":64,"accountingPolicy":"estimated-openai-compatible-body-v1"}"#,
            #"{"version":1,"capacityTokens":32768,"capacityProvenance":"manual","outputReserveTokens":63,"accountingPolicy":"estimated-openai-compatible-body-v1"}"#,
            #"{"version":1,"capacityTokens":32768,"capacityProvenance":"manual","outputReserveTokens":32769,"accountingPolicy":"estimated-openai-compatible-body-v1"}"#,
            #"{"version":1,"capacityTokens":1000,"capacityProvenance":"manual","outputReserveTokens":1000,"accountingPolicy":"estimated-openai-compatible-body-v1"}"#,
            #"{"version":1,"capacityTokens":32768,"capacityProvenance":"guessed","outputReserveTokens":2048,"accountingPolicy":"estimated-openai-compatible-body-v1"}"#,
            #"{"version":1,"capacityTokens":32768,"capacityProvenance":"fallback","outputReserveTokens":2048,"accountingPolicy":"other"}"#,
            #"{"version":1,"capacityTokens":32768,"capacityProvenance":"fallback","outputReserveTokens":2048,"accountingPolicy":"estimated-openai-compatible-body-v1","extra":true}"#,
        ]
        for json in invalidPolicies {
            XCTAssertThrowsError(
                try JSONDecoder().decode(NativeRuntimeContextPolicy.self, from: Data(json.utf8)),
                "Accepted invalid context policy: \(json)"
            )
        }

        let policy = try NativeRuntimeContextPolicy(resolution: NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 32_768, provenance: .manual), purpose: .summary
        ))
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(
            prompt: "Mismatch", provider: .developerDefault,
            maximumOutputTokens: 1_024, contextPolicy: policy
        )) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .invalidRequest(
                "The local context policy output reserve must match the generation output limit."
            ))
        }

        let subscription = NativeLocalModelProvider(
            kind: .codex, providerId: "codex", modelId: "subscription", baseUrl: ""
        )
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(
            prompt: "Subscription", provider: subscription,
            maximumOutputTokens: 2_048, contextPolicy: policy,
            subscriptionConnectionID: UUID().uuidString.lowercased()
        )) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .invalidRequest(
                "Subscription requests cannot carry a local context policy."
            ))
        }
    }

    func testReadyContextPolicySupportMarkerIsExactAndOutsideCapabilities() throws {
        let envelope = try JSONDecoder().decode(NativeRuntimeOutputEnvelope.self, from: Data(
            #"{"type":"ready","limits":{"maxFrameBytes":4194304,"contextPolicy":{"version":1,"accountingPolicy":"estimated-openai-compatible-body-v1"}}}"#.utf8
        ))
        let marker = try XCTUnwrap(envelope.limits?.contextPolicy)
        let policy = try NativeRuntimeContextPolicy(resolution: NativeChatContextBudgetPolicy.resolve(
            NativeModelContextCapacity(limit: 32_768, provenance: .fallback), purpose: .summary
        ))
        XCTAssertTrue(marker.supports(policy))
        let future = try JSONDecoder().decode(NativeRuntimeOutputEnvelope.self, from: Data(
            #"{"type":"ready","limits":{"contextPolicy":{"version":2,"accountingPolicy":"estimated-openai-compatible-body-v1"}}}"#.utf8
        ))
        XCTAssertFalse(try XCTUnwrap(future.limits?.contextPolicy).supports(policy))
        let otherAccounting = try JSONDecoder().decode(NativeRuntimeOutputEnvelope.self, from: Data(
            #"{"type":"ready","limits":{"contextPolicy":{"version":1,"accountingPolicy":"other"}}}"#.utf8
        ))
        XCTAssertFalse(try XCTUnwrap(otherAccounting.limits?.contextPolicy).supports(policy))
        XCTAssertThrowsError(try JSONDecoder().decode(NativeRuntimeOutputEnvelope.self, from: Data(
            #"{"type":"ready","limits":{"contextPolicy":{"version":1,"accountingPolicy":"estimated-openai-compatible-body-v1","capability":true}}}"#.utf8
        ))) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .unsafeCapabilities)
        }
    }

    func testDefaultGenerationDeadlineUsesSupportedTwoMinutesAndExplicitOverrideRemainsExact() throws {
        let normal = try NativeRuntimeGenerateRequest(prompt: "Long reply", provider: .developerDefault)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: NativeRuntimeWireCodec.generate(normal)) as? [String: Any])
        XCTAssertEqual(normal.timeout, .seconds(120))
        XCTAssertEqual(payload["timeoutMs"] as? Int, 120_000)
        let short = try NativeRuntimeGenerateRequest(prompt: "Short deadline", provider: .developerDefault, timeout: .seconds(7))
        XCTAssertEqual(short.timeout, .seconds(7))
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "Too long", provider: .developerDefault, timeout: .seconds(121)))
    }
    func testWorkspaceUsesTenMinuteBudgetAndPreservesExplicitDeadlines() throws {
        let workspace = try NativeWorkspaceConfiguration(grantID: UUID().uuidString.lowercased(), tools: ["readFile"])
        let request = try NativeRuntimeGenerateRequest(prompt: "Work across files", provider: .developerDefault, workspace: workspace)
        XCTAssertEqual(request.timeout, .seconds(600))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: NativeRuntimeWireCodec.generate(request)) as? [String: Any])
        XCTAssertEqual(payload["timeoutMs"] as? Int, 600_000)
        XCTAssertEqual(try NativeRuntimeGenerateRequest(prompt: "Short", provider: .developerDefault,
            timeout: .seconds(7), workspace: workspace).timeout, .seconds(7))
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(prompt: "Too long", provider: .developerDefault,
            timeout: .seconds(601), workspace: workspace))
    }
    func testAuthenticationAndSignedGenerateFrameMatchBoundedProtocol() throws {
        let request = try NativeRuntimeGenerateRequest(
            requestID: "request_1",
            prompt: "Hello",
            history: [.init(role: .assistant, content: "Welcome")],
            provider: .developerDefault,
            timeout: .seconds(12),
            maximumOutputTokens: 512
        )
        let bootstrap = Data(0..<32)
        let childNonce = NativeRuntimeWireCodec.base64URL(Data((32..<64).map(UInt8.init)))
        let material = try NativeRuntimeWireCodec.authentication(
            bootstrapSecret: bootstrap, requestID: "auth_1", childNonce: childNonce
        )
        XCTAssertEqual(material.clientNonce.count, 43)
        XCTAssertEqual(material.proof.count, 43)
        XCTAssertEqual(material.sessionKey.count, 32)
        XCTAssertEqual(material.sessionID.count, 43)

        let authentication = try NativeRuntimeWireCodec.authenticate(requestID: "auth_1", material: material)
        XCTAssertEqual(authentication.last, 0x0A)
        let authenticationObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: authentication.dropLast()) as? [String: Any]
        )
        XCTAssertEqual(authenticationObject["protocol"] as? String, "fusion.native-runtime")
        XCTAssertEqual(authenticationObject["version"] as? Int, 3)
        XCTAssertEqual(authenticationObject["type"] as? String, "authenticate")
        XCTAssertEqual(authenticationObject["requestId"] as? String, "auth_1")

        let payload = try NativeRuntimeWireCodec.generate(request)
        let payloadObject = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        XCTAssertNil(payloadObject["protocol"])
        XCTAssertNil(payloadObject["version"])
        XCTAssertEqual(payloadObject["type"] as? String, "generate")
        XCTAssertEqual(payloadObject["requestId"] as? String, "request_1")
        XCTAssertEqual(payloadObject["timeoutMs"] as? Int, 12_000)
        XCTAssertEqual(payloadObject["maxOutputTokens"] as? Int, 512)
        let provider = try XCTUnwrap(payloadObject["provider"] as? [String: Any])
        XCTAssertNil(provider["apiKey"])

        let frame = try NativeRuntimeWireCodec.authenticatedRequest(
            payload: payload, sessionKey: material.sessionKey,
            sessionID: material.sessionID, sequence: 1
        )
        XCTAssertEqual(frame.last, 0x0A)
        XCTAssertLessThanOrEqual(frame.count - 1, NativeRuntimeProtocolV1.maximumRequestFrameBytes)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: frame.dropLast()) as? [String: Any])
        XCTAssertEqual(object["protocol"] as? String, "fusion.native-runtime")
        XCTAssertEqual(object["version"] as? Int, 3)
        XCTAssertEqual(object["type"] as? String, "request")
        XCTAssertEqual(object["sessionId"] as? String, material.sessionID)
        XCTAssertEqual(object["sequence"] as? Int, 1)
        let mac = try XCTUnwrap(object["mac"] as? String)
        XCTAssertEqual(mac.count, 43)
        XCTAssertEqual(NativeRuntimeWireCodec.decodeBase64URL(mac)?.count, 32)
        let encodedPayload = try XCTUnwrap(object["payload"] as? String)
        XCTAssertEqual(NativeRuntimeWireCodec.decodeBase64URL(encodedPayload), payload)
        XCTAssertFalse(String(decoding: frame, as: UTF8.self).contains("secret"))
    }

    func testRequestRejectsInvalidIdentityLimitsAndCredentialBearingURL() throws {
        XCTAssertThrowsError(try request(id: "bad id", prompt: "hello"))
        XCTAssertThrowsError(try request(id: "ok", prompt: String(repeating: "x", count: 32_769)))
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(
            prompt: "hello", provider: .init(kind: .custom, providerId: "local", modelId: "m",
                                              baseUrl: "http://user:password@127.0.0.1:8000")
        ))
        XCTAssertThrowsError(try NativeRuntimeGenerateRequest(
            prompt: "hello", provider: .developerDefault, timeout: .milliseconds(999)
        ))
    }

    func testGenerateRejectsUTF8FrameThatExceedsWireLimitEvenWithinCharacterLimit() throws {
        XCTAssertThrowsError(try NativeRuntimeWireCodec.preflight(self.request(id: "large", prompt: String(repeating: "🪐", count: 16_000)))) { error in
            XCTAssertEqual(error as? NativeRuntimeError, .frameTooLarge)
        }
    }

    func testIncrementalDecoderHandlesSplitFramesCRLFAndEOF() {
        var decoder = NativeBoundedJSONLineDecoder(maximumBytes: 16)
        XCTAssertEqual(decoder.feed(Data("one\r".utf8)), [])
        XCTAssertEqual(decoder.feed(Data("\ntwo\npar".utf8)), [
            .line(Data("one".utf8)), .line(Data("two".utf8)),
        ])
        XCTAssertEqual(decoder.feed(Data("tial".utf8)), [])
        XCTAssertEqual(decoder.finish(), [.line(Data("partial".utf8))])
        XCTAssertEqual(decoder.finish(), [])
    }

    func testIncrementalDecoderDiscardsOversizedFrameAndRecoversAtNewline() {
        var decoder = NativeBoundedJSONLineDecoder(maximumBytes: 4)
        XCTAssertEqual(decoder.feed(Data("12345".utf8)), [.oversizedFrame])
        XCTAssertEqual(decoder.feed(Data("678\nok\n".utf8)), [.line(Data("ok".utf8))])
    }

    func testOutputEnvelopePreservesReportedUsageIncludingZeroPartialAndIndependentTotal() throws {
        let complete = try envelope([
            "usage": ["inputTokens": 12, "outputTokens": 7, "totalTokens": 19],
        ])
        XCTAssertEqual(complete.usage, try NativeRuntimeTokenUsage(
            inputTokens: 12, outputTokens: 7, totalTokens: 19
        ))

        let zero = try envelope([
            "usage": ["inputTokens": 0, "outputTokens": 0, "totalTokens": 0],
        ])
        XCTAssertEqual(zero.usage, try NativeRuntimeTokenUsage(
            inputTokens: 0, outputTokens: 0, totalTokens: 0
        ))

        let partial = try envelope(["usage": ["outputTokens": 7]])
        XCTAssertEqual(partial.usage, try NativeRuntimeTokenUsage(outputTokens: 7))

        let independentTotal = try envelope([
            "usage": ["inputTokens": 12, "outputTokens": 7, "totalTokens": 42],
        ])
        XCTAssertEqual(independentTotal.usage, try NativeRuntimeTokenUsage(
            inputTokens: 12, outputTokens: 7, totalTokens: 42
        ))
        let maximum = try envelope([
            "usage": ["totalTokens": NativeRuntimeProtocolV1.maximumTokenCount],
        ])
        XCTAssertEqual(maximum.usage, try NativeRuntimeTokenUsage(
            totalTokens: NativeRuntimeProtocolV1.maximumTokenCount
        ))
        XCTAssertNil(try envelope([:]).usage)
    }

    func testAutomaticAnswerAndCreditMetadataAreStrictAndIndependentOfText() throws {
        let decoder = JSONDecoder()
        let valid = Data(#"{"type":"result","requestId":"fixture","text":"Done","reportedModelID":"vendor/model","usage":{"reportedCostMicros":0}}"#.utf8)
        let output = try decoder.decode(NativeRuntimeOutputEnvelope.self, from: valid)
        XCTAssertEqual(output.text, "Done")
        XCTAssertEqual(output.reportedModelID, "vendor/model")
        XCTAssertEqual(output.usage?.reportedCostMicros, 0)
        XCTAssertNil(output.usage?.inputTokens)
        for invalid in [
            #"{"type":"result","requestId":"fixture","text":"Done","reportedModelID":"openrouter/auto"}"#,
            #"{"type":"result","requestId":"fixture","text":"Done","reportedModelID":"vendor/model\nunknown"}"#,
            #"{"type":"result","requestId":"fixture","text":"Done","usage":{"reportedCostMicros":1000000000001}}"#,
            #"{"type":"delta","requestId":"fixture","text":"Done","reportedModelID":"vendor/model"}"#,
        ] {
            XCTAssertThrowsError(try decoder.decode(NativeRuntimeOutputEnvelope.self, from: Data(invalid.utf8)))
        }
    }

    func testOutputEnvelopeRejectsNullMalformedAndOutOfRangeUsage() throws {
        let invalid: [[String: Any]] = [
            ["usage": NSNull()],
            ["usage": [:]],
            ["usage": ["inputTokens": 1, "cachedTokens": 1]],
            ["usage": ["inputTokens": NSNull()]],
            ["usage": ["inputTokens": -1]],
            ["usage": ["outputTokens": 1.5]],
            ["usage": ["totalTokens": 1_000_000_001]],
        ]
        for fields in invalid {
            XCTAssertThrowsError(try envelope(fields), "Accepted malformed usage: \(fields)")
        }

        let nonFinite = Data(#"{"type":"result","usage":{"totalTokens":1e999}}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(NativeRuntimeOutputEnvelope.self, from: nonFinite))
    }

    func testOutputEnvelopeNormalizesAndBoundsFinishReason() throws {
        XCTAssertEqual(try envelope(["finishReason": "  stop  "]).finishReason, "stop")
        XCTAssertEqual(
            try envelope(["finishReason": String(repeating: "x", count: 80)]).finishReason,
            String(repeating: "x", count: 80)
        )
        XCTAssertNil(try envelope([:]).finishReason)

        let invalid: [[String: Any]] = [
            ["finishReason": NSNull()],
            ["finishReason": "   "],
            ["finishReason": String(repeating: "x", count: 81)],
            ["finishReason": String(repeating: "🙂", count: 21)],
            ["finishReason": "stop\nnow"],
            ["finishReason": "stop\u{200D}now"],
        ]
        for fields in invalid {
            XCTAssertThrowsError(try envelope(fields), "Accepted unsafe finish reason: \(fields)")
        }
    }

    private func request(id: String, prompt: String) throws -> NativeRuntimeGenerateRequest {
        try NativeRuntimeGenerateRequest(requestID: id, prompt: prompt, provider: .developerDefault)
    }

    private func envelope(_ fields: [String: Any]) throws -> NativeRuntimeOutputEnvelope {
        var object = fields
        object["type"] = "result"
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(NativeRuntimeOutputEnvelope.self, from: data)
    }
}
