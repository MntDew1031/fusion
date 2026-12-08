import CryptoKit
import Foundation
import FusionCore
import Observation
import XCTest
@testable import FusionMac

@MainActor
final class NativePersistedContextProofTests: XCTestCase {
    private let endpoint = "http://127.0.0.1:31031/v1"
    private let model = NativeQwenContextNegotiation.modelID
    private let target = 131_072
    private let key = "fixture-context-proof-key"

    func testProofSurvivesStoreReloadWithoutAnotherProbe() async throws {
        let fixture = try await makeFixture()
        let original = try await fixture.store.measureQwenWorkerContext()
        let reopened = await reopen(fixture)

        XCTAssertEqual(try reopened.runConfigurationSnapshot(for: .litellm).liveContextProof, original)
        XCTAssertEqual(try reopened.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
        let calls = await fixture.probe.calls
        XCTAssertEqual(calls, 1)
    }

    func testAwayRoutingMigrationPreservesHomeRouteAndProofBytes() async throws {
        let home = "http://10.253.21.10:31031/v1"
        let tail = "http://100.64.0.21:31031/v1"
        let fixture = try await makeFixture(at: home)
        let originalProof = try await fixture.store.measureQwenWorkerContext()
        let routeBytes = try XCTUnwrap(fixture.preferences.data)
        let proofBytes = try XCTUnwrap(fixture.proofPreferences.data)
        var gateway = NativeGatewayMAC(rawValue: "02:00:00:00:00:01")
        let name = "FusionAwayRoutingTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let state = NativeAwayRouteState(defaults: defaults, readGateway: { gateway }, readTailscale: { true })
        let store = NativeModelConnectionStore(preferences: fixture.preferences, vault: fixture.vault,
            contextProbe: fixture.probe, proofPreferences: fixture.proofPreferences,
            proofBindings: fixture.bindings, away: state)
        await store.load()
        XCTAssertEqual(store.awaySettings(for: .litellm), .init())
        XCTAssertEqual(try store.chatConfiguration(for: .litellm).provider.baseUrl, home)
        try store.saveCurrentHome(label: "Fixture")
        try store.saveAwaySettings(for: .litellm, address: tail, mode: .ask)
        XCTAssertEqual(try store.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
        gateway = NativeGatewayMAC(rawValue: "02:00:00:00:00:02")
        XCTAssertThrowsError(try store.chatConfiguration(for: .litellm))
        XCTAssertEqual(store.awayDecision(for: .litellm).route, .ask)
        store.answerAwayPrompt(for: .litellm, consent: .notNow)
        XCTAssertThrowsError(try store.chatConfiguration(for: .litellm))
        state.refresh(networkChanged: true)
        store.answerAwayPrompt(for: .litellm, consent: .useTailscale)
        let alternate = try store.chatConfiguration(for: .litellm)
        XCTAssertEqual(alternate.provider.baseUrl, tail)
        XCTAssertNil(alternate.contextCapacity)
        XCTAssertNil(alternate.contextProofScope)
        XCTAssertEqual(fixture.preferences.data, routeBytes)
        XCTAssertEqual(fixture.proofPreferences.data, proofBytes)
        XCTAssertEqual(try store.runConfigurationSnapshot(for: .litellm).liveContextProof, originalProof)
        let metadata = try JSONEncoder().encode(alternate.provider)
        XCTAssertFalse(String(decoding: metadata, as: UTF8.self).contains(key))
        XCTAssertFalse(String(decoding: metadata, as: UTF8.self).contains("networkRoute"))
    }

    func testProofSurvivesSelectingAnotherRouteAndBack() async throws {
        let fixture = try await makeFixture()
        let original = try await fixture.store.measureQwenWorkerContext()
        try fixture.store.select(.ollama)
        XCTAssertEqual(try fixture.store.runConfigurationSnapshot(for: .litellm).liveContextProof, original)
        try fixture.store.select(.litellm)
        XCTAssertEqual(try fixture.store.runConfigurationSnapshot(for: .litellm).liveContextProof, original)
        let reopened = await reopen(fixture)
        XCTAssertEqual(try reopened.runConfigurationSnapshot(for: .litellm).liveContextProof, original)
    }

    func testAuthenticatedAutomaticProbeTargetSurvivesReload() async throws {
        let fixture = try await makeFixture(manualTarget: nil)
        _ = try await fixture.store.measureQwenWorkerContext()
        let reopened = await reopen(fixture)
        let choice = NativeChatModelChoice(provider: .litellm, endpoint: endpoint, modelID: model)
        XCTAssertEqual(try reopened.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
        XCTAssertEqual(try reopened.chatConfiguration(choice: choice).contextCapacity?.source, .liveProven)
        XCTAssertNil(reopened.connections.first { $0.kind == .litellm }?.customContextLimit)
        try await reopened.save(kind: .litellm, baseURL: endpoint, modelID: model, apiKeyUpdate: .unchanged)
        XCTAssertEqual(try reopened.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
        try await reopened.save(kind: .litellm, baseURL: endpoint, modelID: model,
                                 advertisedContextLimit: 65_536, apiKeyUpdate: .unchanged)
        let changed = await reopen(fixture)
        XCTAssertNil(try changed.runConfigurationSnapshot(for: .litellm).liveContextProof)
    }

    func testRouteModelKeyAndManualChangesPermanentlyClearProof() async throws {
        for mutation in ["endpoint", "model", "key", "manual", "removeKey"] {
            let fixture = try await makeFixture()
            _ = try await fixture.store.measureQwenWorkerContext()
            XCTAssertNotNil(try fixture.store.runConfigurationSnapshot(for: .litellm).liveContextProof)
            try await fixture.store.save(
                kind: .litellm,
                baseURL: mutation == "endpoint" ? "http://127.0.0.1:31032/v1" : endpoint,
                modelID: mutation == "model" ? "different-model" : model,
                customContextLimit: mutation == "manual" ? 65_536 : target,
                apiKeyUpdate: mutation == "key" ? .replace("replacement-fixture-key")
                    : mutation == "removeKey" ? .remove : .unchanged
            )
            XCTAssertNil(try fixture.store.runConfigurationSnapshot(for: .litellm).liveContextProof, mutation)
            let reopened = await reopen(fixture)
            XCTAssertNil(try reopened.runConfigurationSnapshot(for: .litellm).liveContextProof, mutation)
            try await reopened.save(kind: .litellm, baseURL: endpoint, modelID: model,
                                    customContextLimit: target, apiKeyUpdate: .replace(key))
            XCTAssertNil(try reopened.runConfigurationSnapshot(for: .litellm).liveContextProof,
                         "Restoring the old fields must not resurrect revoked proof: \(mutation)")
        }
    }

    func testSelectingDifferentModelClearsDurableProof() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.store.measureQwenWorkerContext()
        try await fixture.store.selectModel("different-model", for: .litellm)
        XCTAssertNil(try fixture.store.runConfigurationSnapshot(for: .litellm).liveContextProof)
        let reopened = await reopen(fixture)
        XCTAssertNil(try reopened.runConfigurationSnapshot(for: .litellm).liveContextProof)
    }

    func testPersistedRecordContainsEvidenceButNoCredentialOrCredentialHash() async throws {
        let fixture = try await makeFixture()
        let before = fixture.preferences.data
        _ = try await fixture.store.measureQwenWorkerContext()
        XCTAssertEqual(fixture.preferences.data, before, "Proof-only updates must preserve original connection bytes")
        let data = try XCTUnwrap(fixture.proofPreferences.data)
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        let digest = Data(SHA256.hash(data: Data(key.utf8)))
        XCTAssertFalse(text.contains(key))
        XCTAssertFalse(text.contains(digest.base64EncodedString()))
        XCTAssertFalse(text.contains(digest.map { String(format: "%02x", $0) }.joined()))
        XCTAssertFalse(text.contains("credentialFingerprint"))
        XCTAssertTrue(text.contains("122880"), "Persist the server-observed input count")
        XCTAssertTrue(text.contains("8192"), "Bind the proof's requested output reservation")
        let reopened = await reopen(fixture)
        XCTAssertEqual(try reopened.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
    }

    func testReloadedProofAuthorizesExpandedFrameAndRejectsAnotherRoute() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.store.measureQwenWorkerContext()
        let reopened = await reopen(fixture)
        let configuration = try reopened.chatConfiguration(for: .litellm)
        let resolution = try NativeChatContextBudgetPolicy.resolve(configuration.contextCapacity, purpose: .conversation)
        XCTAssertEqual(resolution.maximumOutputTokens, 32_768)
        XCTAssertEqual(resolution.budget.maximumEstimatedInputTokens, 55_050)
        XCTAssertEqual(resolution.budget.maximumUTF8Bytes, 220_200)
        let authorization = try XCTUnwrap(NativeRuntimeExpandedFrameAuthorization.liveProven(
            resolution: resolution, provider: configuration.provider, apiKey: configuration.apiKey
        ))
        let request = try NativeRuntimeGenerateRequest(
            prompt: String(repeating: "x", count: 160_000),
            provider: configuration.provider,
            maximumOutputTokens: resolution.maximumOutputTokens,
            contextPolicy: NativeRuntimeContextPolicy(resolution: resolution),
            expandedFrameAuthorization: authorization,
            apiKey: configuration.apiKey
        )
        XCTAssertNoThrow(try NativeRuntimeWireCodec.preflight(request))
        let other = NativeLocalModelProvider(kind: .litellm, providerId: "litellm", modelId: model,
                                            baseUrl: "http://127.0.0.1:31032/v1")
        XCTAssertThrowsError(try NativeRuntimeExpandedFrameAuthorization.liveProven(
            resolution: resolution, provider: other, apiKey: configuration.apiKey
        ))
    }

    func testReloadRejectsProofWhenSavedManualTargetNoLongerMatches() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.store.measureQwenWorkerContext()
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(fixture.preferences.data)) as? [String: Any])
        var connections = try XCTUnwrap(saved["connections"] as? [[String: Any]])
        let index = try XCTUnwrap(connections.firstIndex { ($0["kind"] as? String) == "litellm" })
        connections[index]["customContextLimit"] = 65_536
        saved["connections"] = connections
        fixture.preferences.data = try JSONSerialization.data(withJSONObject: saved)
        let reopened = await reopen(fixture)
        XCTAssertNil(try reopened.runConfigurationSnapshot(for: .litellm).liveContextProof)
        let configuration = try reopened.chatConfiguration(for: .litellm)
        let resolution = try NativeChatContextBudgetPolicy.resolve(configuration.contextCapacity, purpose: .conversation)
        XCTAssertEqual(resolution.budget.maximumEstimatedInputTokens, 16_384)
        XCTAssertNil(try NativeRuntimeExpandedFrameAuthorization.liveProven(
            resolution: resolution, provider: configuration.provider, apiKey: configuration.apiKey
        ))
    }

    func testDifferentRequestedOutputCannotAcquireExpandedAuthority() async throws {
        let fixture = try await makeFixture(outputTokens: 4_096)
        _ = try await fixture.store.measureQwenWorkerContext()
        for store in [fixture.store, await reopen(fixture)] {
            let configuration = try store.chatConfiguration(for: .litellm)
            let resolution = try NativeChatContextBudgetPolicy.resolve(configuration.contextCapacity, purpose: .conversation)
            XCTAssertNotEqual(configuration.contextCapacity?.source, .liveProven)
            XCTAssertNil(try NativeRuntimeExpandedFrameAuthorization.liveProven(
                resolution: resolution, provider: configuration.provider, apiKey: configuration.apiKey
            ))
        }
    }

    func testPerChatManualOverrideDeniesProofWithoutRevokingSavedRoute() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.store.measureQwenWorkerContext()
        var choice = NativeChatModelChoice(provider: .litellm, endpoint: endpoint, modelID: model,
                                           manualContextLimit: target)
        XCTAssertEqual(try fixture.store.chatConfiguration(choice: choice).contextCapacity?.source, .liveProven)
        choice.manualContextLimit = 65_536
        XCTAssertNotEqual(try fixture.store.chatConfiguration(choice: choice).contextCapacity?.source, .liveProven)
        XCTAssertEqual(try fixture.store.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
        choice.manualContextLimit = target
        XCTAssertEqual(try fixture.store.chatConfiguration(choice: choice).contextCapacity?.source, .liveProven)
    }

    func testProofObservationOnlyInvalidatesTheMatchingRouteAndManualTarget() async throws {
        let fixture = try await makeFixture()
        var matchingChanges = 0
        var unrelatedChanges = 0
        var overrideChanges = 0
        let overriddenChoice = NativeChatModelChoice(provider: .litellm, endpoint: endpoint, modelID: model,
                                            manualContextLimit: 65_536)
        func observe() {
            withObservationTracking {
                _ = try? fixture.store.chatConfiguration(for: .litellm)
            } onChange: { MainActor.assumeIsolated { matchingChanges += 1 } }
            withObservationTracking {
                _ = try? fixture.store.chatConfiguration(for: .ollama)
            } onChange: { MainActor.assumeIsolated { unrelatedChanges += 1 } }
            withObservationTracking {
                _ = try? fixture.store.chatConfiguration(choice: overriddenChoice)
            } onChange: { MainActor.assumeIsolated { overrideChanges += 1 } }
        }
        observe()
        _ = try await fixture.store.measureQwenWorkerContext()
        XCTAssertEqual(matchingChanges, 1, "First verification must refresh the matching chooser")
        XCTAssertEqual(unrelatedChanges, 0)
        XCTAssertEqual(overrideChanges, 0)
        observe()
        let captured = try fixture.store.chatConfiguration(for: .litellm)
        _ = try await fixture.store.invalidateContextProof(for: captured)
        XCTAssertEqual(matchingChanges, 2)
        XCTAssertEqual(unrelatedChanges, 0, "A Qwen rejection must not cancel an unrelated route's observed summary")
        XCTAssertEqual(overrideChanges, 0, "An unmatched per-chat override cannot use or lose this proof")
    }

    func testContextRejectionUsesCapturedRouteAfterSelectionChangedAndSurvivesReload() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.store.measureQwenWorkerContext()
        let captured = try fixture.store.chatConfiguration(for: .litellm)
        try fixture.store.select(.ollama)
        let revoked = try await fixture.store.invalidateContextProof(for: captured)
        XCTAssertTrue(revoked)
        XCTAssertEqual(fixture.store.selectedKind, .ollama)
        XCTAssertTrue(fixture.store.errorMessage?.contains("request hit a context limit") == true)
        XCTAssertFalse(fixture.store.errorMessage?.localizedCaseInsensitiveContains("server") == true)
        for store in [fixture.store, await reopen(fixture)] {
            let capacity = try store.chatConfiguration(for: .litellm).contextCapacity
            XCTAssertNotEqual(capacity?.source, .liveProven)
            XCTAssertEqual(try NativeChatContextBudgetPolicy.resolve(capacity, purpose: .conversation)
                .budget.maximumEstimatedInputTokens, 16_384)
        }
    }

    func testUnrelatedRouteEditAndRejectionDoNotRevokeQwen() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.store.measureQwenWorkerContext()
        try await fixture.store.save(kind: .custom, baseURL: "http://127.0.0.1:31033/v1",
                                     modelID: "other-model", apiKeyUpdate: .unchanged)
        let unrelated = try fixture.store.chatConfiguration(for: .custom)
        let revoked = try await fixture.store.invalidateContextProof(for: unrelated)
        XCTAssertFalse(revoked)
        XCTAssertEqual(try fixture.store.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
        let reopened = await reopen(fixture)
        XCTAssertEqual(try reopened.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
    }

    func testOldRequestCannotRevokeNewManualScopeWithSameEffectiveCapacity() async throws {
        let fixture = try await makeFixture(inputTokens: 122_708)
        _ = try await fixture.store.measureQwenWorkerContext()
        let original = try fixture.store.chatConfiguration(for: .litellm)
        try await fixture.store.save(kind: .litellm, baseURL: endpoint, modelID: model,
                                     customContextLimit: 130_900, apiKeyUpdate: .unchanged)
        _ = try await fixture.store.measureQwenWorkerContext()
        XCTAssertEqual(original.contextCapacity?.limit,
                       try fixture.store.chatConfiguration(for: .litellm).contextCapacity?.limit)
        let revoked = try await fixture.store.invalidateContextProof(for: original)
        XCTAssertFalse(revoked)
        XCTAssertEqual(try fixture.store.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
    }

    func testCapturedContextRejectionCancelsMatchingInFlightReverification() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.store.measureQwenWorkerContext()
        let original = try fixture.store.chatConfiguration(for: .litellm)
        await fixture.probe.pauseNext()
        let recheck = Task { @MainActor in try await fixture.store.measureQwenWorkerContext() }
        await fixture.probe.waitUntilPaused()
        let revoked = try await fixture.store.invalidateContextProof(for: original)
        XCTAssertTrue(revoked)
        await fixture.probe.resume()
        do { _ = try await recheck.value; XCTFail("An invalidated probe must not publish") }
        catch { XCTAssertEqual(error as? NativeModelConnectionError, .busy) }
        XCTAssertNotEqual(try fixture.store.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
        let reopened = await reopen(fixture)
        XCTAssertNotEqual(try reopened.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
    }

    func testExternalCredentialReplacementCannotReusePersistedProof() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.store.measureQwenWorkerContext()
        try await fixture.vault.save("externally-replaced-fixture-key", kind: .litellm, endpoint: endpoint)
        let reopened = await reopen(fixture)
        XCTAssertNil(try reopened.runConfigurationSnapshot(for: .litellm).liveContextProof)
        XCTAssertNotEqual(try reopened.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
    }

    func testExternalCredentialRemovalAdditionAndReadFailureDenyReloadedProof() async throws {
        for initiallyPresent in [true, false] {
            let fixture = try await makeFixture(credential: initiallyPresent ? key : nil)
            _ = try await fixture.store.measureQwenWorkerContext()
            try await fixture.vault.save(initiallyPresent ? nil : key, kind: .litellm, endpoint: endpoint)
            let reopened = await reopen(fixture)
            XCTAssertNil(try reopened.runConfigurationSnapshot(for: .litellm).liveContextProof)
        }
        let fixture = try await makeFixture()
        _ = try await fixture.store.measureQwenWorkerContext()
        await fixture.vault.setFailReads(true)
        let failed = await reopen(fixture)
        XCTAssertThrowsError(try failed.chatConfiguration(for: .litellm)) {
            XCTAssertEqual($0 as? NativeModelConnectionError, .keychainUnavailable)
        }
    }

    func testMissingBindingCannotRestoreProof() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.store.measureQwenWorkerContext()
        let record = try XCTUnwrap(JSONDecoder().decode(NativeSavedContextProof.self,
                                                       from: XCTUnwrap(fixture.proofPreferences.data)).proof)
        try await fixture.bindings.remove(id: record.id)
        let reopened = await reopen(fixture)
        XCTAssertNil(try reopened.runConfigurationSnapshot(for: .litellm).liveContextProof)
    }

    func testDelayedConservativeRequestRejectionWithdrawsMatchingProbe() async throws {
        let fixture = try await makeFixture()
        let captured = try fixture.store.chatConfiguration(for: .litellm)
        XCTAssertNotEqual(captured.contextCapacity?.source, .liveProven)
        XCTAssertNotNil(captured.contextProofScope, "Revocation scope is not expanded-frame authority")
        await fixture.probe.pauseNext()
        let measurement = Task { @MainActor in try await fixture.store.measureQwenWorkerContext() }
        await fixture.probe.waitUntilPaused()
        let revoked = try await fixture.store.invalidateContextProof(for: captured)
        XCTAssertTrue(revoked)
        await fixture.probe.resume()
        do { _ = try await measurement.value; XCTFail("Rejected route must not publish a later proof") }
        catch { XCTAssertEqual(error as? NativeModelConnectionError, .busy) }
        XCTAssertNil(try fixture.store.runConfigurationSnapshot(for: .litellm).liveContextProof)
    }

    func testBindingPublicationRechecksCancellationSelectionRejectionAndSuccessor() async throws {
        for action in ["cancel", "selection", "rejection", "successor"] {
            let fixture = try await makeFixture()
            let captured = try fixture.store.chatConfiguration(for: .litellm)
            await fixture.bindings.pauseNextSave()
            let older = Task { @MainActor in try await fixture.store.measureQwenWorkerContext() }
            await fixture.bindings.waitUntilPaused()
            var successorID: UUID?
            switch action {
            case "cancel": older.cancel()
            case "selection": try fixture.store.select(.ollama)
            case "rejection":
                let revoked = try await fixture.store.invalidateContextProof(for: captured)
                XCTAssertTrue(revoked)
            default:
                _ = try await fixture.store.measureQwenWorkerContext()
                successorID = try JSONDecoder().decode(NativeSavedContextProof.self,
                    from: XCTUnwrap(fixture.proofPreferences.data)).proof?.id
            }
            await fixture.bindings.resumeSave()
            do { _ = try await older.value; XCTFail("Obsolete binding publication succeeded: \(action)") }
            catch {
                if action == "cancel" { XCTAssertTrue(error is CancellationError) }
                else { XCTAssertEqual(error as? NativeModelConnectionError, .busy, action) }
            }
            let savedIDs = await fixture.bindings.savedIDs
            if let successorID {
                XCTAssertEqual(savedIDs, [successorID])
                XCTAssertEqual(try fixture.store.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
            } else {
                XCTAssertTrue(savedIDs.isEmpty, action)
                let reopened = await reopen(fixture)
                XCTAssertNil(try reopened.runConfigurationSnapshot(for: .litellm).liveContextProof, action)
            }
        }
    }

    func testContextRejectionWithdrawsReservedAdmissionBeforeClaimWithoutStoredProof() async throws {
        let fixture = try await makeFixture()
        XCTAssertNil(try fixture.store.runConfigurationSnapshot(for: .litellm).localWorkerAdmission)
        let captured = try fixture.store.chatConfiguration(for: .litellm)
        let reservation = try fixture.store.reserveLocalWorkerRunConfiguration()
        let token = try XCTUnwrap(reservation.snapshot.localWorkerAdmission)
        let revoked = try await fixture.store.invalidateContextProof(for: captured)
        XCTAssertTrue(revoked)
        XCTAssertFalse(token.claim())
        fixture.store.releaseLocalWorkerRunConfiguration(reservation)
        let fresh = try fixture.store.reserveLocalWorkerRunConfiguration()
        XCTAssertTrue(try XCTUnwrap(fresh.snapshot.localWorkerAdmission).claim())
        fixture.store.releaseLocalWorkerRunConfiguration(fresh)
    }

    func testReleasingUnusedReservationWithdrawsOnlyItsOwnAdmission() async throws {
        let fixture = try await makeFixture()
        let old = try fixture.store.reserveLocalWorkerRunConfiguration()
        fixture.store.releaseLocalWorkerRunConfiguration(old)
        XCTAssertFalse(try XCTUnwrap(old.snapshot.localWorkerAdmission).claim())
        let fresh = try fixture.store.reserveLocalWorkerRunConfiguration()
        fixture.store.releaseLocalWorkerRunConfiguration(old)
        XCTAssertTrue(try XCTUnwrap(fresh.snapshot.localWorkerAdmission).claim())
        XCTAssertFalse(try XCTUnwrap(fresh.snapshot.localWorkerAdmission).claim(), "Admission is one-shot")
        fixture.store.releaseLocalWorkerRunConfiguration(fresh)
    }

    func testAlteredProofRecordCannotReuseValidBinding() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.store.measureQwenWorkerContext()
        let original = try XCTUnwrap(fixture.proofPreferences.data)
        for field in ["serverObservedInputTokens", "requestedOutputTokens", "markerEvidenceVersion", "targetLimit"] {
            var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
            var proof = try XCTUnwrap(saved["proof"] as? [String: Any])
            proof[field] = (try XCTUnwrap(proof[field] as? Int)) + 1
            saved["proof"] = proof
            fixture.proofPreferences.data = try JSONSerialization.data(withJSONObject: saved)
            let reopened = await reopen(fixture)
            XCTAssertNil(try reopened.runConfigurationSnapshot(for: .litellm).liveContextProof, field)
        }
        fixture.proofPreferences.data = Data("malformed".utf8)
        let malformed = await reopen(fixture)
        XCTAssertNotEqual(try malformed.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
        XCTAssertFalse(malformed.hasUnavailablePreferences, "Bad proof data must not disable the saved route")
    }

    func testBindingRetirementFailureBlocksCredentialMutation() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.store.measureQwenWorkerContext()
        await fixture.bindings.setFailRemovals(true)
        do {
            try await fixture.store.save(kind: .litellm, baseURL: endpoint, modelID: model,
                                         customContextLimit: target, apiKeyUpdate: .replace("new-fixture-key"))
            XCTFail("Credential mutation must wait for successful binding retirement")
        } catch { XCTAssertEqual(error as? NativeModelConnectionError, .keychainUnavailable) }
        let storedKey = try await fixture.vault.load(kind: .litellm, endpoint: endpoint)
        XCTAssertEqual(storedKey, key)
        XCTAssertNil(try fixture.store.runConfigurationSnapshot(for: .litellm).liveContextProof)
        let reopened = await reopen(fixture)
        XCTAssertNil(try reopened.runConfigurationSnapshot(for: .litellm).liveContextProof,
                     "Successful preference clearing must prevent restart revival even if binding deletion failed")
    }

    func testPreferenceFailureCannotPublishProofAndCleansItsBinding() async throws {
        let fixture = try await makeFixture()
        fixture.proofPreferences.failWrites = true
        do { _ = try await fixture.store.measureQwenWorkerContext(); XCTFail("Failed persistence cannot publish") }
        catch { XCTAssertEqual(error as? NativeModelConnectionError, .preferencesUnavailable) }
        XCTAssertNil(try fixture.store.runConfigurationSnapshot(for: .litellm).liveContextProof)
        let savedIDs = await fixture.bindings.savedIDs
        XCTAssertTrue(savedIDs.isEmpty)
    }

    func testRetiredBindingPreventsStalePreferenceFromRestoringAfterWriteFailure() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.store.measureQwenWorkerContext()
        let captured = try fixture.store.chatConfiguration(for: .litellm)
        fixture.proofPreferences.failWrites = true
        do { _ = try await fixture.store.invalidateContextProof(for: captured); XCTFail("Failure must be reported") }
        catch { XCTAssertEqual(error as? NativeModelConnectionError, .preferencesUnavailable) }
        let reopened = await reopen(fixture)
        XCTAssertNil(try reopened.runConfigurationSnapshot(for: .litellm).liveContextProof)
    }

    func testWorkspaceProviderContextFailureRevokesPersistedProofThroughRealChatComposition() async throws {
        try await exerciseWorkspaceRejection(action: "none")
    }

    func testWorkspaceContextFailureAfterRouteSelectionStillRevokesCapturedRoute() async throws {
        try await exerciseWorkspaceRejection(action: "selection")
    }

    func testWorkspaceContextFailureRacingStopStillRevokesCapturedRoute() async throws {
        try await exerciseWorkspaceRejection(action: "stop")
    }

    func testWorkspaceStopBeforeUndeliveredContextFailureDoesNotInventRejectionEvidence() async throws {
        try await exerciseWorkspaceRejection(action: "stop-before-rejection")
    }

    private func exerciseWorkspaceRejection(action: String) async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.store.measureQwenWorkerContext()
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner, profile: ChatCleanupTestProfile(owner),
            storage: NativeChatThreadMemoryStorage())
        await library.load()
        let thread = try await library.createThread()
        let runtime = PersistedContextRejectedRuntime(hold: action == "selection" || action == "stop-before-rejection")
        if action == "stop" { await fixture.bindings.pauseNextRemoval() }
        let workspace = WorkspaceStore(makeChatRuntime: { runtime }, agentApprovalSettings: NativeAgentApprovalSettings())
        workspace.nativeCloseIsProtected = { true }
        workspace.nativeCompositionIsClear = { true }
        workspace.bindModelConnections(fixture.store)
        workspace.bindChatLibrary(library)
        addTeardownBlock { @MainActor in
            if let drain = workspace.finishNativeClose() { _ = await drain.value }
        }
        let paneID = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .chat }?.id)
        let chat = try XCTUnwrap(workspace.chatStore(for: paneID))
        chat.select(threadID: thread.id)
        workspace.focus(paneID)
        XCTAssertNotNil(try workspace.currentChatConfiguration().contextProofScope,
                        "Production composition must carry the authenticated send-time scope")
        chat.draft = "Synthetic provider rejection fixture"
        XCTAssertTrue(chat.send(), chat.errorMessage ?? "Chat did not start")
        if action == "stop" {
            await fixture.bindings.waitUntilRemovalPaused()
            chat.cancel()
            await fixture.bindings.resumeRemoval()
        } else if action != "none" {
            try await runtime.waitUntilEntered()
            if action == "selection" { try fixture.store.select(.ollama) }
            else { chat.cancel(); try await runtime.waitUntilCancelled() }
            await runtime.releaseRejection()
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while chat.isRunning || !library.canStartRun(threadID: thread.id) {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
        let requestCount = await runtime.requestCount
        XCTAssertEqual(requestCount, 1, "The real pane must have reached the fixture runtime")
        if action == "none" {
            XCTAssertTrue(chat.errorMessage?.contains("context") == true)
            XCTAssertFalse(chat.errorMessage?.localizedCaseInsensitiveContains("server") == true,
                           "The runtime code also covers Fusion's local context guards")
            XCTAssertFalse(fixture.store.errorMessage?.localizedCaseInsensitiveContains("server") == true)
        }
        if action == "stop-before-rejection" {
            XCTAssertEqual(try fixture.store.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
            let reopened = await reopen(fixture)
            XCTAssertNotNil(try reopened.runConfigurationSnapshot(for: .litellm).liveContextProof)
            return
        }
        XCTAssertNotEqual(try fixture.store.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
        XCTAssertEqual(try NativeChatContextBudgetPolicy.resolve(
            fixture.store.chatConfiguration(for: .litellm).contextCapacity, purpose: .conversation
        ).budget.maximumEstimatedInputTokens, 16_384)
        let reopened = await reopen(fixture)
        XCTAssertNil(try reopened.runConfigurationSnapshot(for: .litellm).liveContextProof)
    }

    func testKeychainBindingCodecAuthenticatesCredentialAndEntireRecord() async throws {
        let fixture = try await makeFixture()
        let proof = try await fixture.store.measureQwenWorkerContext()
        let connection = try XCTUnwrap(fixture.store.connections.first { $0.kind == .litellm })
        let record = try NativePersistedContextProof(connection: connection, proof: proof)
        let backend = PersistedContextKeychainBackend()
        let vault = KeychainNativeContextProofBindingVault(backend: backend)
        let fingerprint = Data(SHA256.hash(data: Data(key.utf8)))
        try await vault.save(record, credentialFingerprint: fingerprint)
        let valid = try await vault.contains(record, credentialFingerprint: fingerprint)
        XCTAssertTrue(valid)
        let wrongKey = try await vault.contains(record, credentialFingerprint: Data([0]))
        XCTAssertFalse(wrongKey)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        object["serverObservedInputTokens"] = 122_881
        let altered = try JSONDecoder().decode(NativePersistedContextProof.self,
                                               from: JSONSerialization.data(withJSONObject: object))
        let wrongRecord = try await vault.contains(altered, credentialFingerprint: fingerprint)
        XCTAssertFalse(wrongRecord)
        try await vault.remove(id: record.id)
        let removed = try await vault.contains(record, credentialFingerprint: fingerprint)
        XCTAssertFalse(removed)
    }

    func testRED5HomeRouteContextRejectionWithdrawsSavedProofAndPendingAdmission() async throws {
        let home = "http://10.253.21.10:31031/v1"
        let fixture = try await makeFixture(at: home)
        let name = "FusionAwayWithdrawalTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let state = NativeAwayRouteState(defaults: defaults, readGateway: { NativeGatewayMAC(rawValue: "02:00:00:00:00:01") })
        let store = NativeModelConnectionStore(preferences: fixture.preferences, vault: fixture.vault,
            contextProbe: fixture.probe, proofPreferences: fixture.proofPreferences,
            proofBindings: fixture.bindings, away: state)
        await store.load()
        try store.saveCurrentHome(label: "Fixture")
        _ = try await store.measureQwenWorkerContext()
        let savedProof = try XCTUnwrap(fixture.proofPreferences.data)
        let captured = try store.chatConfiguration(for: .litellm)
        XCTAssertEqual(captured.provider.networkRoute?.path, .home)
        XCTAssertEqual(captured.contextCapacity?.source, .liveProven)
        let reservation = try store.reserveLocalWorkerRunConfiguration()
        let token = try XCTUnwrap(reservation.snapshot.localWorkerAdmission)

        let revoked = try await store.invalidateContextProof(for: captured)

        XCTAssertTrue(revoked, "A context rejection on the managed home route must withdraw the proof")
        XCTAssertFalse(token.claim(), "The pending Local Worker admission must be withdrawn")
        XCTAssertNil(try store.runConfigurationSnapshot(for: .litellm).liveContextProof)
        XCTAssertNotEqual(fixture.proofPreferences.data, savedProof, "The saved proof must be retired")
        XCTAssertNotEqual(try store.chatConfiguration(for: .litellm).contextCapacity?.source, .liveProven)
        store.releaseLocalWorkerRunConfiguration(reservation)
    }

    private struct Fixture {
        let store: NativeModelConnectionStore
        let preferences: PersistedContextPreferences
        let proofPreferences: PersistedContextPreferences
        let bindings: PersistedContextBindings
        let vault: PersistedContextVault
        let probe: PersistedContextProbe
    }

    private func makeFixture(outputTokens: Int = 8_192, inputTokens: Int? = nil,
                             manualTarget: Int? = 131_072,
                             credential: String? = "fixture-context-proof-key", at fixtureEndpoint: String? = nil) async throws -> Fixture {
        let endpoint = fixtureEndpoint ?? self.endpoint
        let preferences = PersistedContextPreferences()
        let proofPreferences = PersistedContextPreferences()
        let bindings = PersistedContextBindings()
        let vault = PersistedContextVault()
        let proof = try NativeModelContextLiveProof(kind: .litellm, baseURL: endpoint, modelID: model,
                                                   serverObservedInputTokens: inputTokens ?? target - outputTokens,
                                                   requestedOutputTokens: outputTokens,
                                                   preservedBoundaryMarkers: true)
        let probe = PersistedContextProbe(proof: proof)
        let store = NativeModelConnectionStore(preferences: preferences, vault: vault,
                                               catalog: PersistedContextCatalog(), contextProbe: probe,
                                               proofPreferences: proofPreferences, proofBindings: bindings)
        await store.load()
        if manualTarget == nil {
            _ = try await store.discoveredModels(kind: .litellm, baseURL: endpoint, apiKeyUpdate: .replace(key))
        }
        try await store.save(kind: .litellm, baseURL: endpoint, modelID: model,
                             customContextLimit: manualTarget,
                             advertisedContextLimit: manualTarget == nil ? target : nil,
                             apiKeyUpdate: credential.map(NativeModelAPIKeyUpdate.replace) ?? .remove)
        return Fixture(store: store, preferences: preferences, proofPreferences: proofPreferences,
                       bindings: bindings, vault: vault, probe: probe)
    }

    private func reopen(_ fixture: Fixture) async -> NativeModelConnectionStore {
        let store = NativeModelConnectionStore(preferences: fixture.preferences, vault: fixture.vault,
            contextProbe: fixture.probe, proofPreferences: fixture.proofPreferences, proofBindings: fixture.bindings)
        await store.load()
        return store
    }
}

private struct PersistedContextCatalog: NativeModelCatalog {
    func models(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [String] {
        [NativeQwenContextNegotiation.modelID]
    }
    func discoveredModels(kind: NativeLocalProviderKind, baseURL: String, apiKey: String?) async throws -> [NativeDiscoveredModel] {
        [.init(id: NativeQwenContextNegotiation.modelID, contextAdvertisement: .advertised(131_072))]
    }
}

@MainActor private final class PersistedContextPreferences: NativeModelPreferences {
    var data: Data?
    var failWrites = false
    func read() throws -> Data? { data }
    func write(_ value: Data) throws {
        if failWrites { throw NativeModelConnectionError.preferencesUnavailable }
        data = value
    }
}

private actor PersistedContextVault: NativeModelCredentialVault {
    private var keys: [String: String] = [:]
    private var failReads = false
    func setFailReads(_ value: Bool) { failReads = value }
    func load(kind: NativeLocalProviderKind, endpoint: String) async throws -> String? {
        if failReads { throw NativeModelConnectionError.keychainUnavailable }
        return keys[kind.rawValue + endpoint]
    }
    func save(_ value: String?, kind: NativeLocalProviderKind, endpoint: String) async throws {
        keys[kind.rawValue + endpoint] = value
    }
}

private actor PersistedContextProbe: NativeModelContextProbing {
    let proof: NativeModelContextLiveProof
    private(set) var calls = 0
    private var shouldPause = false
    private var paused: CheckedContinuation<Void, Never>?
    private var entered: [CheckedContinuation<Void, Never>] = []
    init(proof: NativeModelContextLiveProof) { self.proof = proof }
    func pauseNext() { shouldPause = true }
    func waitUntilPaused() async {
        if paused != nil { return }
        await withCheckedContinuation { entered.append($0) }
    }
    func resume() { paused?.resume(); paused = nil }
    func prove(_ snapshot: NativeModelRunConfigurationSnapshot) async throws -> NativeModelContextLiveProof {
        calls += 1
        if shouldPause {
            shouldPause = false
            await withCheckedContinuation { continuation in
                paused = continuation
                let waiters = entered; entered.removeAll()
                waiters.forEach { $0.resume() }
            }
        }
        return proof
    }
}

private actor PersistedContextBindings: NativeContextProofBindingVault {
    private let vault = EphemeralNativeContextProofBindingVault()
    private var failRemovals = false
    private var shouldPause = false
    private var paused: CheckedContinuation<Void, Never>?
    private var entered: [CheckedContinuation<Void, Never>] = []
    private var shouldPauseRemoval = false
    private var pausedRemoval: CheckedContinuation<Void, Never>?
    private var removalWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var savedIDs: Set<UUID> = []
    func setFailRemovals(_ value: Bool) { failRemovals = value }
    func pauseNextSave() { shouldPause = true }
    func waitUntilPaused() async {
        if paused != nil { return }
        await withCheckedContinuation { entered.append($0) }
    }
    func resumeSave() { paused?.resume(); paused = nil }
    func pauseNextRemoval() { shouldPauseRemoval = true }
    func waitUntilRemovalPaused() async {
        if pausedRemoval != nil { return }
        await withCheckedContinuation { removalWaiters.append($0) }
    }
    func resumeRemoval() { pausedRemoval?.resume(); pausedRemoval = nil }
    func contains(_ record: NativePersistedContextProof, credentialFingerprint: Data) async throws -> Bool {
        try await vault.contains(record, credentialFingerprint: credentialFingerprint)
    }
    func save(_ record: NativePersistedContextProof, credentialFingerprint: Data) async throws {
        try await vault.save(record, credentialFingerprint: credentialFingerprint)
        savedIDs.insert(record.id)
        if shouldPause {
            shouldPause = false
            await withCheckedContinuation { continuation in
                paused = continuation
                let waiters = entered; entered.removeAll()
                waiters.forEach { $0.resume() }
            }
        }
    }
    func remove(id: UUID) async throws {
        if shouldPauseRemoval {
            shouldPauseRemoval = false
            await withCheckedContinuation { continuation in
                pausedRemoval = continuation
                let waiters = removalWaiters; removalWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }
        }
        if failRemovals { throw NativeModelConnectionError.keychainUnavailable }
        await vault.remove(id: id)
        savedIDs.remove(id)
    }
}

private final class PersistedContextKeychainBackend: NativeKeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: Data] = [:]
    func write(_ data: Data, account: String) throws { lock.withLock { entries[account] = data } }
    func read(account: String) throws -> Data? { lock.withLock { entries[account] } }
    func remove(account: String) throws { _ = lock.withLock { entries.removeValue(forKey: account) } }
}

private actor PersistedContextRejectedRuntime: LegacyPreparedTestRuntime {
    private(set) var requestCount = 0
    private let hold: Bool
    private var pending: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation?
    private var cancelled = false
    init(hold: Bool = false) { self.hold = hold }
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { continuation in
            Task { await self.reject(continuation) }
        }
    }
    private func reject(_ continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        requestCount += 1
        continuation.yield(.accepted)
        if hold { pending = continuation; return }
        finish(continuation)
    }
    private func finish(_ continuation: AsyncThrowingStream<NativeRuntimeEvent, Error>.Continuation) {
        continuation.finish(throwing: NativeRuntimeError.runtimeFailure(
            code: "provider-context-exceeded", message: "Synthetic context rejection"))
    }
    func waitUntilEntered() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while requestCount == 0 {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    func releaseRejection() {
        if let pending { finish(pending); self.pending = nil }
    }
    func waitUntilCancelled() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !cancelled {
            guard ContinuousClock.now < deadline else { throw NativeRuntimeError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    func cancel(requestID: String) { cancelled = true }
}
