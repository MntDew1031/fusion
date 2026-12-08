import Foundation
import XCTest
@testable import FusionMac

/// Production journal constructor with synthetic HTTP and an injected in-memory Keychain backend.
final class NativeChatGPTSessionPersistenceTests: XCTestCase {
    func testPreExchangeTimeoutProofRequiresNewAttemptAndRetirementAndIsOneUse() async throws {
        let fixture = try JournalFixture(), session = try fixture.open(.newRegistration)
        _ = try await session.begin(fixture.source.attempt())
        await session.markAuthorizationTimedOut()
        let premature = await session.takeRetiredPreExchangeRetryAttempt()
        XCTAssertNil(premature)
        try await session.retire()
        let proof = await session.takeRetiredPreExchangeRetryAttempt()
        let duplicate = await session.takeRetiredPreExchangeRetryAttempt()
        XCTAssertNotNil(proof); XCTAssertNil(duplicate)
        do { _ = try await session.complete(callback: fixture.source.callback()); XCTFail("Retired callback admitted") } catch {}
        XCTAssertNil(try fixture.record())
        let requests = await fixture.source.transport.requests
        XCTAssertTrue(requests.isEmpty)

        for opening: NativeChatGPTAccountSession.Opening in [.newRegistration, .restore] {
            let untouched = try fixture.open(opening)
            await untouched.markAuthorizationTimedOut()
            try await untouched.retire()
            let missingAttempt = await untouched.takeRetiredPreExchangeRetryAttempt()
            XCTAssertNil(missingAttempt)
        }
        let cancelled = try fixture.open(.newRegistration)
        _ = try await cancelled.begin(fixture.source.attempt())
        try await cancelled.retire()
        await cancelled.markAuthorizationTimedOut()
        let noTimeout = await cancelled.takeRetiredPreExchangeRetryAttempt()
        XCTAssertNil(noTimeout)
    }

    func testJournalAttemptAndUnknownExchangeCannotProduceTimeoutRetryProof() async throws {
        for mode in 0..<3 {
            let fixture = try JournalFixture(), session = try fixture.open(.newRegistration)
            _ = try await session.begin(fixture.source.attempt())
            await session.markAuthorizationTimedOut()
            if mode == 0 { fixture.backend.failPhase = .authorizationPending }
            if mode == 1 { await fixture.source.transport.failNextDiscovery() }
            if mode == 2 { await fixture.source.transport.failTokenRequest() }
            do { _ = try await session.complete(callback: fixture.source.callback()); XCTFail("Fixture failure accepted") } catch {}
            fixture.backend.failPhase = nil
            try await session.retire()
            let proof = await session.takeRetiredPreExchangeRetryAttempt()
            XCTAssertNil(proof)
        }
    }

    func testCallbackExchangeRaceAndCancelledSuccessCannotProduceRetryProof() async throws {
        for cancelled in [false, true] {
            let fixture = try JournalFixture(), session = try fixture.open(.newRegistration)
            _ = try await session.begin(fixture.source.attempt())
            await session.markAuthorizationTimedOut()
            await fixture.source.transport.holdNext(path: "/api/accounts/oauth/token")
            let completing = Task { try await session.complete(callback: fixture.source.callback()) }
            await fixture.source.transport.waitUntilHeld()
            let pendingProof = await session.takeRetiredPreExchangeRetryAttempt()
            XCTAssertNil(pendingProof)
            if cancelled { completing.cancel() }
            let retirement = Task { try await session.retire() }
            try await fixture.waitForState(.retiring, session: session)
            let unjoinedProof = await session.takeRetiredPreExchangeRetryAttempt()
            XCTAssertNil(unjoinedProof)
            await fixture.source.transport.release()
            _ = await completing.result
            try await retirement.value
            let proof = await session.takeRetiredPreExchangeRetryAttempt()
            XCTAssertNil(proof)
            XCTAssertNotNil(try fixture.record())
        }
    }

    func testInitialMarkerWriteAndReadbackFailuresPreventAllNetwork() async throws {
        for corruptReadback in [false, true] {
            let fixture = try JournalFixture()
            let session = try fixture.open(.newRegistration)
            if corruptReadback { fixture.backend.corruptReadback = true }
            else { fixture.backend.failPhase = .authorizationPending }
            do { _ = try await fixture.signIn(session); XCTFail("Unconfirmed journal admitted exchange") } catch {}
            let requests = await fixture.source.transport.requests, state = await session.state
            XCTAssertTrue(requests.isEmpty)
            XCTAssertEqual(state, .cleanupIncomplete)
            do { _ = try await session.models(); XCTFail("Unpersisted account admitted") } catch {}
        }
    }

    func testAuthorizationPendingPrecedesDiscoveryAndRestoresBlockedWithoutReplay() async throws {
        let fixture = try JournalFixture(), session = try fixture.open(.newRegistration)
        await fixture.source.transport.holdNext(path: "/keys")
        let signIn = Task { try await fixture.signIn(session) }
        await fixture.source.transport.waitUntilHeld()
        XCTAssertEqual(try fixture.record()?.phase, .authorizationPending)
        let restored = try fixture.open(.restore)
        let state = await restored.state
        XCTAssertEqual(state, .cleanupIncomplete)
        let count = await fixture.source.transport.requests.count
        do { try await restored.refresh(); XCTFail("Pending sign-in replayed") } catch {}
        do { _ = try await restored.begin(fixture.source.attempt()); XCTFail("Pending registration retargeted") } catch {}
        do { try await restored.disconnect(); XCTFail("Unknown exchange called revoked") } catch {}
        let after = await fixture.source.transport.requests.count
        XCTAssertEqual(after, count)
        await fixture.source.transport.release()
        _ = try await signIn.value
        XCTAssertEqual(try fixture.record()?.phase, .ready)
        XCTAssertThrowsError(try fixture.open(.newRegistration))
    }

    func testOwnershipLossAfterDiscoveryPreventsPOSTAndLeavesPending() async throws {
        let fixture = try JournalFixture(), session = try fixture.open(.newRegistration)
        await fixture.source.transport.holdNext(path: "/keys")
        let signIn = Task { try await fixture.signIn(session) }
        await fixture.source.transport.waitUntilHeld()
        fixture.ownership.current = false
        await fixture.source.transport.release()
        do { _ = try await signIn.value; XCTFail("Lost owner exchanged a token") }
        catch { XCTAssertEqual(error as? NativeChatGPTSessionError, .unavailable) }
        let requests = await fixture.source.transport.requests
        XCTAssertFalse(requests.contains { $0.httpMethod == "POST" })
        XCTAssertEqual(try fixture.record()?.phase, .authorizationPending)
        XCTAssertThrowsError(try fixture.open(.restore))
    }

    func testReadyPersistenceFailureBlocksAdmissionAndRetirementCanRetainKnownReplacement() async throws {
        let fixture = try JournalFixture(), session = try fixture.open(.newRegistration)
        fixture.backend.failPhase = .ready
        do { _ = try await fixture.signIn(session); XCTFail("Unpersisted ready admitted") } catch {}
        XCTAssertEqual(try fixture.record()?.phase, .authorizationPending)
        let state = await session.state
        XCTAssertEqual(state, .cleanupIncomplete)
        do { _ = try await session.models(); XCTFail("Failed ready publication used") } catch {}
        fixture.backend.failPhase = nil
        try await session.retire()
        let retired = await session.state
        XCTAssertEqual(retired, .retired)
        XCTAssertEqual(try fixture.record()?.phase, .ready)
        let restored = try fixture.open(.restore), restoredState = await restored.state
        XCTAssertEqual(restoredState, .ready)
        let requests = await fixture.source.transport.requests
        XCTAssertFalse(requests.contains { $0.url?.path == "/revoke" })
    }

    func testRotationMarkerSurvivesFailedReadySaveAndNeverRetriesOldTokenAfterRestart() async throws {
        let fixture = try JournalFixture(), session = try fixture.open(.newRegistration)
        _ = try await fixture.signIn(session)
        fixture.source.clock.advance(61)
        await fixture.source.transport.refreshResponse()
        fixture.backend.failPhase = .ready
        do { try await session.refresh(); XCTFail("Unpersisted rotation admitted") } catch {}
        XCTAssertEqual(try fixture.record()?.phase, .rotationPending)
        let restored = try fixture.open(.restore), state = await restored.state
        XCTAssertEqual(state, .refreshUncertain)
        let count = await fixture.source.transport.requests.count
        do { try await restored.refresh(); XCTFail("Pending rotation retried") } catch {}
        do { _ = try await restored.models(); XCTFail("Pending rotation admitted") } catch {}
        do { try await restored.disconnect(); XCTFail("Unknown successor revoked") } catch {}
        let after = await fixture.source.transport.requests.count
        XCTAssertEqual(after, count)
    }

    func testRetirementJoinsRotationAndRetainsOmittedIDTokenProofWithoutPublishing() async throws {
        let fixture = try JournalFixture(), session = try fixture.open(.newRegistration)
        _ = try await fixture.signIn(session)
        fixture.source.clock.advance(61)
        await fixture.source.transport.refreshResponse()
        await fixture.source.transport.holdNext(path: "/api/accounts/oauth/token")
        let refresh = Task { try await session.refresh() }
        await fixture.source.transport.waitUntilHeld()
        XCTAssertEqual(try fixture.record()?.phase, .rotationPending)
        let retirement = Task { try await session.retire() }
        try await fixture.waitForState(.retiring, session: session)
        await fixture.source.transport.release()
        do { try await refresh.value; XCTFail("Retiring runtime published rotation") }
        catch { XCTAssertEqual(error as? NativeChatGPTSessionError, .staleOperation) }
        try await retirement.value
        let state = await session.state
        XCTAssertEqual(state, .retired)
        do { _ = try await session.models(); XCTFail("Retired runtime admitted catalog") } catch {}
        let record = try XCTUnwrap(fixture.record())
        XCTAssertEqual(record.phase, .ready)
        XCTAssertEqual(try record.restoreReadyCredentials().accessToken, "rotated-access")
        let restored = try fixture.open(.restore)
        _ = try await restored.models()
        let requests = await fixture.source.transport.requests
        XCTAssertFalse(requests.contains { $0.url?.path == "/revoke" })
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer rotated-access")
    }

    func testRetirementPreservesCancelledSignInAndUncertainRotationMarkers() async throws {
        let cancelled = try JournalFixture(), signInSession = try cancelled.open(.newRegistration)
        await cancelled.source.transport.holdNext(path: "/api/accounts/oauth/token")
        let signIn = Task { try await cancelled.signIn(signInSession) }
        await cancelled.source.transport.waitUntilHeld()
        signIn.cancel()
        cancelled.backend.failPhase = .revocationPending
        await cancelled.source.transport.release()
        do { _ = try await signIn.value; XCTFail("Cancelled sign-in admitted") } catch {}
        XCTAssertEqual(try cancelled.record()?.phase, .authorizationPending)
        cancelled.backend.failPhase = nil
        try await signInSession.retire()
        XCTAssertEqual(try cancelled.record()?.phase, .revocationPending)
        let restoredSignIn = try cancelled.open(.restore), signInState = await restoredSignIn.state
        XCTAssertEqual(signInState, .cleanupIncomplete)

        let rotated = try JournalFixture(), rotationSession = try rotated.open(.newRegistration)
        _ = try await rotated.signIn(rotationSession)
        rotated.source.clock.advance(61)
        await rotated.source.transport.failTokenRequest()
        do { try await rotationSession.refresh(); XCTFail("Unknown rotation admitted") } catch {}
        try await rotationSession.retire()
        XCTAssertEqual(try rotated.record()?.phase, .rotationPending)
        let restoredRotation = try rotated.open(.restore), rotationState = await restoredRotation.state
        XCTAssertEqual(rotationState, .refreshUncertain)
        let firstRequests = await cancelled.source.transport.requests
        let secondRequests = await rotated.source.transport.requests
        XCTAssertFalse((firstRequests + secondRequests).contains { $0.url?.path == "/revoke" })
    }

    func testRetirementJoiningCancelledSignInNeverRestoresReady() async throws {
        let fixture = try JournalFixture(), session = try fixture.open(.newRegistration)
        await fixture.source.transport.holdNext(path: "/api/accounts/oauth/token")
        let signIn = Task { try await fixture.signIn(session) }
        await fixture.source.transport.waitUntilHeld()
        signIn.cancel()
        let retirement = Task { try await session.retire() }
        try await fixture.waitForState(.retiring, session: session)
        await fixture.source.transport.release()
        do { _ = try await signIn.value; XCTFail("Cancelled sign-in admitted") } catch {}
        try await retirement.value
        XCTAssertEqual(try fixture.record()?.phase, .revocationPending)
        let retired = await session.state
        XCTAssertEqual(retired, .retired)
        let restored = try fixture.open(.restore), state = await restored.state
        XCTAssertEqual(state, .cleanupIncomplete)
        do { _ = try await restored.models(); XCTFail("Cancelled identity restored ready") } catch {}
        let requests = await fixture.source.transport.requests
        XCTAssertFalse(requests.contains { $0.url?.path == "/revoke" })
    }

    func testRetirementCannotFinishUntilRunningSettlementAndNeverRevokes() async throws {
        let fixture = try JournalFixture(), session = try fixture.open(.newRegistration)
        _ = try await fixture.signIn(session)
        let admission = try await session.prepareRun(modelID: "new-model", minimumValidity: 10)
        let credential = try await session.consumeLaunchCredential(admission)
        do { try await session.retire(); XCTFail("Retired without child settlement") } catch {}
        XCTAssertThrowsError(try credential.takeAccessTokenForSpawn())
        await session.settle(admission.id, confirmed: true)
        try await session.retire()
        let state = await session.state, requests = await fixture.source.transport.requests
        XCTAssertEqual(state, .retired)
        XCTAssertEqual(try fixture.record()?.phase, .ready)
        XCTAssertFalse(requests.contains { $0.url?.path == "/revoke" })
    }

    func testSignOutWaitsSettlementAndRequiresRevocationMarkerReadback() async throws {
        let fixture = try JournalFixture(), session = try fixture.open(.newRegistration)
        _ = try await fixture.signIn(session)
        let admission = try await session.prepareRun(modelID: "new-model", minimumValidity: 10)
        _ = try await session.consumeLaunchCredential(admission)
        do { try await session.disconnect(); XCTFail("Revoked a running account") } catch {}
        var requests = await fixture.source.transport.requests
        XCTAssertFalse(requests.contains { $0.url?.path == "/revoke" })
        await session.settle(admission.id, confirmed: true)
        fixture.backend.failPhase = .revocationPending
        do { try await session.disconnect(); XCTFail("Unjournaled revocation proceeded") } catch {}
        requests = await fixture.source.transport.requests
        XCTAssertFalse(requests.contains { $0.url?.path == "/revoke" })
        fixture.backend.failPhase = nil
        await fixture.source.transport.holdNext(path: "/revoke")
        let disconnect = Task { try await session.disconnect() }
        await fixture.source.transport.waitUntilHeld()
        XCTAssertEqual(try fixture.record()?.phase, .revocationPending)
        let restored = try fixture.open(.restore), pendingState = await restored.state
        XCTAssertEqual(pendingState, .cleanupIncomplete)
        do { _ = try await restored.models(); XCTFail("Revocation pending admitted") } catch {}
        await fixture.source.transport.release()
        try await disconnect.value
        XCTAssertNil(try fixture.record())
        let state = await session.state
        XCTAssertEqual(state, .signedOut)
        do { _ = try await session.begin(fixture.source.attempt()); XCTFail("Registration reused after sign-out") } catch {}
        let missing = try fixture.open(.restore), missingState = await missing.state
        XCTAssertEqual(missingState, .authorizationRequired)
    }

    func testExpiredRestoreDoesNotUseBearerUntilExplicitRenewal() async throws {
        let fixture = try JournalFixture(), session = try fixture.open(.newRegistration)
        _ = try await fixture.signIn(session)
        try await session.retire()
        fixture.source.clock.advance(61)
        let restored = try fixture.open(.restore)
        let count = await fixture.source.transport.requests.count
        do { _ = try await restored.models(); XCTFail("Expired restored bearer used") } catch {}
        let after = await fixture.source.transport.requests.count
        XCTAssertEqual(after, count)
        await fixture.source.transport.refreshResponse()
        try await restored.refresh()
        XCTAssertEqual(try fixture.record()?.restoreReadyCredentials().accessToken, "rotated-access")
    }

    func testLegacyRefreshTimingFlagRestoresWithoutRewritingAndRenewsOnceAtExpiry() async throws {
        let fixture = try JournalFixture(), saved = try await fixture.seedLegacyReadyRecord()
        let legacy = try saved.restoreReadyCredentials(), original = try saved.encoded()
        let writes = fixture.backend.writtenPhases
        let before = await fixture.source.transport.requests.count
        let preExpiry = try fixture.open(.restore)
        fixture.source.clock.advance(59)
        try await preExpiry.refresh()
        do { _ = try await fixture.source.client.refresh(legacy); XCTFail("Legacy flag allowed early renewal") }
        catch { XCTAssertEqual(error as? NativeChatGPTSessionError, .unavailable) }
        XCTAssertEqual(try fixture.record()?.encoded(), original)
        XCTAssertEqual(fixture.backend.writtenPhases, writes)
        let beforeExpiry = await fixture.source.transport.requests.count
        XCTAssertEqual(beforeExpiry, before)
        try await preExpiry.retire()
        XCTAssertEqual(try fixture.record()?.encoded(), original)
        XCTAssertEqual(fixture.backend.writtenPhases, writes)

        let restored = try fixture.open(.restore)
        fixture.source.clock.advance(1)
        do { _ = try await restored.models(); XCTFail("Expired bearer admitted") }
        catch { XCTAssertEqual(error as? NativeChatGPTSessionError, .unavailable) }
        await fixture.source.transport.refreshResponse()
        await fixture.source.transport.holdNext(path: "/api/accounts/oauth/token")
        let first = Task { try await restored.refresh() }
        await fixture.source.transport.waitUntilHeld()
        XCTAssertEqual(try fixture.record()?.phase, .rotationPending)
        let checks = fixture.ownership.checkCount
        let second = Task { try await restored.refresh() }
        try await fixture.waitForOwnershipChecks(checks + 1)
        await fixture.source.transport.release()
        try await first.value; try await second.value
        XCTAssertEqual(Array(fixture.backend.writtenPhases.dropFirst(writes.count)), ["rotationPending", "ready"])
        let renewed = try XCTUnwrap(fixture.record()), replacement = try renewed.restoreReadyCredentials()
        XCTAssertEqual(renewed.identity, saved.identity)
        XCTAssertNotEqual(renewed.epoch, saved.epoch)
        XCTAssertEqual(replacement.accessToken, "rotated-access")
        XCTAssertFalse(replacement.hasUnqualifiedRefreshTiming)
        let afterRenewal = await fixture.source.transport.requests.count
        XCTAssertEqual(afterRenewal, before + 3)
        try await restored.retire()
        let renewedBytes = try renewed.encoded(), reopened = try fixture.open(.restore)
        try await reopened.refresh()
        XCTAssertEqual(try fixture.record()?.encoded(), renewedBytes)
        let afterRestart = await fixture.source.transport.requests.count
        XCTAssertEqual(afterRestart, afterRenewal, "Fresh restored credentials must not rotate again")
        _ = try await reopened.models()
        let requests = await fixture.source.transport.requests
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer rotated-access")
        try await reopened.retire()
    }

    func testLegacyRefreshTimingFlagCannotReplayUnknownRotationAfterRestart() async throws {
        let fixture = try JournalFixture()
        _ = try await fixture.seedLegacyReadyRecord()
        fixture.source.clock.advance(60)
        let restored = try fixture.open(.restore)
        await fixture.source.transport.failTokenRequest()
        do { try await restored.refresh(); XCTFail("Unknown rotation admitted") }
        catch { XCTAssertEqual(error as? NativeChatGPTSessionError, .tokenOutcomeUnknown) }
        let pending = try XCTUnwrap(fixture.record())
        XCTAssertEqual(pending.phase, .rotationPending)
        let bytes = try pending.encoded(), writes = fixture.backend.writtenPhases
        let requests = await fixture.source.transport.requests.count
        try await restored.retire()
        let reopened = try fixture.open(.restore), state = await reopened.state
        XCTAssertEqual(state, .refreshUncertain)
        do { try await reopened.refresh(); XCTFail("Unknown legacy rotation replayed") }
        catch { XCTAssertEqual(error as? NativeChatGPTSessionError, .unavailable) }
        do { _ = try await reopened.models(); XCTFail("Uncertain token admitted") }
        catch { XCTAssertEqual(error as? NativeChatGPTSessionError, .unavailable) }
        try await reopened.retire()
        XCTAssertEqual(try fixture.record()?.encoded(), bytes)
        XCTAssertEqual(fixture.backend.writtenPhases, writes)
        let after = await fixture.source.transport.requests.count
        XCTAssertEqual(after, requests)
    }

    func testExpiredRestorePreflightFailurePreservesReadyRecordForExplicitRenewal() async throws {
        for failJWKS in [false, true] {
            let fixture = try JournalFixture(), session = try fixture.open(.newRegistration)
            _ = try await fixture.signIn(session)
            try await session.retire()
            fixture.source.clock.advance(61)
            let original = try XCTUnwrap(fixture.record()).encoded()
            let before = await fixture.source.transport.requests
            let restored = try fixture.open(.restore)
            let afterRestore = await fixture.source.transport.requests
            XCTAssertEqual(afterRestore.count, before.count, "Restoration must not make implicit requests")
            if failJWKS { await fixture.source.transport.failNextJWKS() }
            else { await fixture.source.transport.failNextDiscovery() }
            do { try await restored.refresh(); XCTFail("Failed preflight accepted") }
            catch { XCTAssertEqual(error as? NativeChatGPTSessionError, .requestFailed) }
            let requests = await fixture.source.transport.requests, state = await restored.state
            XCTAssertEqual(requests.count, before.count + (failJWKS ? 2 : 1))
            XCTAssertTrue(requests.dropFirst(before.count).allSatisfy { $0.httpMethod == "GET" })
            XCTAssertEqual(state, .ready)
            XCTAssertEqual(try fixture.record()?.encoded(), original)
            do { _ = try await restored.models(); XCTFail("Expired bearer admitted after preflight failure") }
            catch { XCTAssertEqual(error as? NativeChatGPTSessionError, .unavailable) }
            try await restored.retire()
            let reopened = try fixture.open(.restore), reopenedState = await reopened.state
            let afterReopen = await fixture.source.transport.requests
            XCTAssertEqual(reopenedState, .ready)
            XCTAssertEqual(afterReopen.count, requests.count, "Retirement and reopening must not make implicit requests")
            XCTAssertEqual(try fixture.record()?.encoded(), original)
            await fixture.source.transport.refreshResponse()
            try await reopened.refresh()
            XCTAssertEqual(try fixture.record()?.restoreReadyCredentials().accessToken, "rotated-access")
            let afterRenewal = await fixture.source.transport.requests
            XCTAssertEqual(afterRenewal.filter { $0.httpMethod == "POST" }.count,
                           before.filter { $0.httpMethod == "POST" }.count + 1)
            try await reopened.retire()
        }
    }

    func testConcurrentRefreshDuringPreflightPublishesOneRotationMarker() async throws {
        for path in ["/.well-known/openid-configuration", "/keys"] {
            let fixture = try JournalFixture(), session = try fixture.open(.newRegistration)
            _ = try await fixture.signIn(session)
            fixture.source.clock.advance(61)
            let original = try XCTUnwrap(fixture.record()).encoded()
            let writes = fixture.backend.writtenPhases.count
            let before = await fixture.source.transport.requests.count
            await fixture.source.transport.refreshResponse()
            await fixture.source.transport.holdNext(path: path)
            let first = Task { try await session.refresh() }
            await fixture.source.transport.waitUntilHeld()
            XCTAssertEqual(try fixture.record()?.encoded(), original)
            XCTAssertEqual(fixture.backend.writtenPhases.count, writes)
            let checks = fixture.ownership.checkCount
            let second = Task { try await session.refresh() }
            try await fixture.waitForOwnershipChecks(checks + 1)
            await fixture.source.transport.release()
            try await first.value; try await second.value
            XCTAssertEqual(Array(fixture.backend.writtenPhases.dropFirst(writes)), ["rotationPending", "ready"])
            let requests = await fixture.source.transport.requests
            XCTAssertEqual(requests.count, before + 3)
            XCTAssertEqual(requests.dropFirst(before).filter { $0.httpMethod == "POST" }.count, 1)
            XCTAssertEqual(try fixture.record()?.restoreReadyCredentials().accessToken, "rotated-access")
            try await session.retire()
        }
    }

    func testRetirementDuringRefreshPreflightPreventsMarkerAndTokenPOST() async throws {
        for path in ["/.well-known/openid-configuration", "/keys"] {
            let fixture = try JournalFixture(), session = try fixture.open(.newRegistration)
            _ = try await fixture.signIn(session)
            fixture.source.clock.advance(61)
            let original = try XCTUnwrap(fixture.record()).encoded()
            let before = await fixture.source.transport.requests.count
            await fixture.source.transport.holdNext(path: path)
            let refresh = Task { try await session.refresh() }
            await fixture.source.transport.waitUntilHeld()
            let retirement = Task { try await session.retire() }
            try await fixture.waitForState(.retiring, session: session)
            XCTAssertEqual(try fixture.record()?.encoded(), original)
            await fixture.source.transport.release()
            do { try await refresh.value; XCTFail("Retired preflight admitted rotation") } catch {}
            try await retirement.value
            let state = await session.state, requests = await fixture.source.transport.requests
            XCTAssertEqual(state, .retired)
            XCTAssertTrue(requests.dropFirst(before).allSatisfy { $0.httpMethod == "GET" })
            XCTAssertEqual(try fixture.record()?.encoded(), original)
            let reopened = try fixture.open(.restore), reopenedState = await reopened.state
            let afterReopen = await fixture.source.transport.requests.count
            XCTAssertEqual(reopenedState, .ready)
            XCTAssertEqual(afterReopen, requests.count)
            try await reopened.retire()
        }
    }

    func testCancelledCoalescedWaiterPreservesSharedRefresh() async throws {
        let fixture = try JournalFixture(), session = try fixture.open(.newRegistration)
        _ = try await fixture.signIn(session)
        fixture.source.clock.advance(61)
        let before = await fixture.source.transport.requests.count
        await fixture.source.transport.refreshResponse()
        await fixture.source.transport.holdNext(path: "/keys")
        let first = Task { try await session.refresh() }
        await fixture.source.transport.waitUntilHeld()
        let checks = fixture.ownership.checkCount
        let second = Task { try await session.refresh() }
        try await fixture.waitForOwnershipChecks(checks + 1)
        second.cancel()
        await fixture.source.transport.release()
        try await first.value
        do { try await second.value; XCTFail("Cancelled waiter returned success") }
        catch { XCTAssertTrue(error is CancellationError) }
        let state = await session.state, requests = await fixture.source.transport.requests
        XCTAssertEqual(state, .ready)
        XCTAssertEqual(requests.dropFirst(before).filter { $0.httpMethod == "POST" }.count, 1)
        XCTAssertEqual(try fixture.record()?.restoreReadyCredentials().accessToken, "rotated-access")
        try await session.retire()
    }

    func testOwnershipLossDuringRefreshPreflightRefusesPublicationAndPOST() async throws {
        let fixture = try JournalFixture(), session = try fixture.open(.newRegistration)
        _ = try await fixture.signIn(session)
        fixture.source.clock.advance(61)
        let original = try XCTUnwrap(fixture.record()).encoded()
        let before = await fixture.source.transport.requests.count
        await fixture.source.transport.holdNext(path: "/keys")
        let refresh = Task { try await session.refresh() }
        await fixture.source.transport.waitUntilHeld()
        fixture.ownership.current = false
        await fixture.source.transport.release()
        do { try await refresh.value; XCTFail("Lost owner renewed") }
        catch { XCTAssertEqual(error as? NativeChatGPTSessionError, .unavailable) }
        let state = await session.state, requests = await fixture.source.transport.requests
        XCTAssertEqual(state, .cleanupIncomplete)
        XCTAssertTrue(requests.dropFirst(before).allSatisfy { $0.httpMethod == "GET" })
        XCTAssertEqual(try fixture.record()?.encoded(), original)
        do { try await session.refresh(); XCTFail("Lost owner retried") } catch {}
        try await session.retire()
        fixture.ownership.current = true
        let reopened = try fixture.open(.restore), reopenedState = await reopened.state
        let afterReopen = await fixture.source.transport.requests.count
        XCTAssertEqual(reopenedState, .ready)
        XCTAssertEqual(afterReopen, requests.count)
        XCTAssertEqual(try fixture.record()?.encoded(), original)
        try await reopened.retire()
    }

    func testRefreshMarkerWriteAndReadbackFailuresDoNotRestoreReadyInMemory() async throws {
        for corruptReadback in [false, true] {
            let fixture = try JournalFixture(), session = try fixture.open(.newRegistration)
            _ = try await fixture.signIn(session)
            fixture.source.clock.advance(61)
            let before = await fixture.source.transport.requests.count
            if corruptReadback { fixture.backend.corruptReadback = true }
            else { fixture.backend.failPhase = .rotationPending }
            do { try await session.refresh(); XCTFail("Unconfirmed marker admitted rotation") } catch {}
            let state = await session.state, requests = await fixture.source.transport.requests
            XCTAssertEqual(state, .cleanupIncomplete)
            XCTAssertEqual(requests.count, before + 2)
            XCTAssertTrue(requests.dropFirst(before).allSatisfy { $0.httpMethod == "GET" })
            fixture.backend.corruptReadback = false; fixture.backend.failPhase = nil
            XCTAssertEqual(try fixture.record()?.phase, corruptReadback ? .rotationPending : .ready)
            do { try await session.refresh(); XCTFail("Failed marker publication retried in memory") } catch {}
            let afterRetry = await fixture.source.transport.requests.count
            XCTAssertEqual(afterRetry, requests.count)
            try await session.retire()
            let reopened = try fixture.open(.restore), reopenedState = await reopened.state
            XCTAssertEqual(reopenedState, corruptReadback ? .refreshUncertain : .ready)
            if corruptReadback {
                do { try await reopened.refresh(); XCTFail("Uncertain persisted marker retried") } catch {}
            }
            let afterReopen = await fixture.source.transport.requests.count
            XCTAssertEqual(afterReopen, requests.count)
            try await reopened.retire()
        }
    }

    func testSettleBeforeConsumeInvalidatesOnlyThatAdmission() async throws {
        let fixture = try JournalFixture(), session = try fixture.open(.newRegistration)
        _ = try await fixture.signIn(session)
        let abandoned = try await session.prepareRun(modelID: "new-model", minimumValidity: 10)
        let surviving = try await session.prepareRun(modelID: "new-model", minimumValidity: 10)
        await session.settle(abandoned.id, confirmed: true)
        do { _ = try await session.consumeLaunchCredential(abandoned); XCTFail("Cancelled admission remained usable") } catch {}
        let credential = try await session.consumeLaunchCredential(surviving)
        XCTAssertEqual(try credential.takeAccessTokenForSpawn(), "synthetic-access")
        await session.settle(surviving.id, confirmed: true)
        try await session.retire()
    }

    func testOwnershipLossFencesCapturedCredentialBeforeSpawn() async throws {
        let fixture = try JournalFixture(), session = try fixture.open(.newRegistration)
        _ = try await fixture.signIn(session)
        let admission = try await session.prepareRun(modelID: "new-model", minimumValidity: 10)
        let credential = try await session.consumeLaunchCredential(admission)
        fixture.ownership.current = false
        XCTAssertThrowsError(try credential.takeAccessTokenForSpawn())
        fixture.ownership.current = true
        XCTAssertThrowsError(try credential.takeAccessTokenForSpawn())
        await session.settle(admission.id, confirmed: true)
        try await session.retire()
    }

    func testProtocolOwnershipHookRefusalIsBeforePOSTAndNotUnknownOutcome() async throws {
        let fixture = try NativeChatGPTSessionFixture()
        let refuse: @Sendable () throws -> Void = { throw NativeChatGPTSessionError.unavailable }
        do { _ = try await fixture.client.exchange(fixture.code(), beforeTokenOperation: refuse); XCTFail("Hook ignored") }
        catch { XCTAssertEqual(error as? NativeChatGPTSessionError, .unavailable) }
        var requests = await fixture.transport.requests
        XCTAssertFalse(requests.contains { $0.httpMethod == "POST" })
        let credentials = try await fixture.client.exchange(fixture.code())
        let posts = await fixture.transport.requests.filter { $0.httpMethod == "POST" }.count
        fixture.clock.advance(61)
        do { _ = try await fixture.client.refresh(credentials, beforeTokenOperation: refuse); XCTFail("Refresh hook ignored") }
        catch { XCTAssertEqual(error as? NativeChatGPTSessionError, .unavailable) }
        do { try await fixture.client.revoke(credentials, beforeTokenOperation: refuse); XCTFail("Revoke hook ignored") }
        catch { XCTAssertEqual(error as? NativeChatGPTSessionError, .unavailable) }
        requests = await fixture.transport.requests
        XCTAssertEqual(requests.filter { $0.httpMethod == "POST" }.count, posts)
    }
}

private struct JournalFixture {
    let source: NativeChatGPTSessionFixture
    let backend = JournalBackend()
    let ownership = JournalOwnership()
    let registrationID = UUID()
    let hostID = "urn:uuid:45D47790-8C43-4C3D-A09D-749FD314DBA2"
    let vault: NativeChatGPTCredentialVault
    init() throws {
        source = try NativeChatGPTSessionFixture()
        let clock = source.clock
        vault = NativeChatGPTCredentialVault(backend: backend, now: { clock.now() })
    }
    func open(_ opening: NativeChatGPTAccountSession.Opening) throws -> NativeChatGPTAccountSession {
        let clock = source.clock, ownership = ownership
        return try NativeChatGPTAccountSession(client: source.client,
            catalog: NativeChatGPTCatalogClient(transport: source.transport), registrationID: registrationID,
            hostID: hostID, vault: vault, opening: opening, checkOwnership: { try ownership.check() }, now: { clock.now() })
    }
    func record() throws -> NativeChatGPTCredentialRecord? {
        try vault.load(registrationID: registrationID, expectedHostID: hostID)
    }
    func signIn(_ session: NativeChatGPTAccountSession) async throws -> NativeChatGPTAccountIdentity {
        _ = try await session.begin(source.attempt())
        return try await session.complete(callback: source.callback())
    }
    func seedLegacyReadyRecord() async throws -> NativeChatGPTCredentialRecord {
        let session = try open(.newRegistration)
        _ = try await signIn(session)
        try await session.retire()
        let saved = try XCTUnwrap(record()), credentials = try saved.restoreReadyCredentials()
        let legacy = try NativeChatGPTCredentials.restoring(accessToken: credentials.accessToken,
            refreshToken: credentials.refreshToken, scopes: credentials.scopes, receivedAt: credentials.receivedAt,
            expiresAt: credentials.expiresAt, hasUnqualifiedRefreshTiming: true,
            identityEvidence: credentials.identityEvidence, expectedIdentity: credentials.identity)
        let legacyRecord = try NativeChatGPTCredentialRecord(registrationID: registrationID,
            hostID: hostID, credentials: legacy, epoch: saved.epoch)
        try vault.save(legacyRecord)
        return legacyRecord
    }
    func waitForState(_ state: NativeChatGPTAccountSession.State, session: NativeChatGPTAccountSession) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await session.state != state {
            guard ContinuousClock.now < deadline else { throw NativeChatGPTSessionError.unavailable }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
    func waitForOwnershipChecks(_ count: Int) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ownership.checkCount < count {
            guard ContinuousClock.now < deadline else { throw NativeChatGPTSessionError.unavailable }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

private final class JournalOwnership: @unchecked Sendable {
    private let lock = NSLock()
    private var value = true
    private var checks = 0
    var checkCount: Int { lock.withLock { checks } }
    var current: Bool { get { lock.withLock { value } } set { lock.withLock { value = newValue } } }
    func check() throws {
        try lock.withLock {
            checks += 1
            guard value else { throw NativeChatGPTSessionError.unavailable }
        }
    }
}

private final class JournalBackend: NativeKeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    private var failedPhase: NativeChatGPTCredentialRecord.Phase?
    private var badReadback = false
    private var phases: [String] = []
    var writtenPhases: [String] { lock.withLock { phases } }
    var failPhase: NativeChatGPTCredentialRecord.Phase? {
        get { lock.withLock { failedPhase } }
        set { lock.withLock { failedPhase = newValue } }
    }
    var corruptReadback: Bool {
        get { lock.withLock { badReadback } }
        set { lock.withLock { badReadback = newValue } }
    }
    func read(account: String) throws -> Data? {
        lock.withLock { guard let value = values[account] else { return nil }; return badReadback ? Data("bad".utf8) : value }
    }
    func write(_ data: Data, account: String) throws {
        try lock.withLock {
            let phase = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["phase"] as? String
            if let failedPhase, phase == failedPhase.rawValue { throw NativeChatGPTCredentialRecordError.storageUnavailable }
            values[account] = data
            if let phase { phases.append(phase) }
        }
    }
    func remove(account: String) throws { _ = lock.withLock { values.removeValue(forKey: account) } }
}
