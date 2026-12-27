import AppKit
import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeSessionRefreshTests: XCTestCase {
    func testWakePastAccessExpiryRenewsSilentlyWithOneInFlightRefresh() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        await f.connect()
        let entered = expectation(description: "Refresh entered")
        await f.client.holdRefresh(entered)
        // Simulate a suspended timer: only wall time advances before the wake check.
        f.clock.advance(960)
        f.store.refreshIfNeeded()
        XCTAssertEqual(f.store.connected, f.initial.session, "Access expiry must not show signed out while renewing.")
        await fulfillment(of: [entered], timeout: 3)
        f.store.refreshIfNeeded() // app activation
        f.store.refreshIfNeeded() // network return
        let calls = await f.client.refreshCalls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(f.store.phase, .refreshing)
        XCTAssertEqual(f.store.connected, f.initial.session)
        await f.client.releaseRefresh()
        await f.store.waitForCurrentOperation()
        XCTAssertEqual(f.store.connected?.expiresAt, f.clock.now().addingTimeInterval(900))
    }

    func testLaunchRestoresExpiredAccessWithValidRefreshWithoutSignedOutIntermediate() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        try await f.metadata.upsert(NativeStoredAccount(session: f.initial.session))
        try await f.vault.saveCredentials(f.initial.credentials, for: f.initial.session.credentialKey)
        f.clock.advance(960)
        let entered = expectation(description: "Launch refresh entered")
        await f.client.holdRefresh(entered)
        f.store.loadAccounts()
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertEqual(f.store.connected, f.initial.session)
        XCTAssertEqual(f.store.phase, .refreshing)
        await f.client.releaseRefresh()
        await f.store.waitForCurrentOperation()
        let calls = await f.client.refreshCalls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(f.store.connected?.expiresAt, f.clock.now().addingTimeInterval(900))
    }

    func testOfflineAfterAccessExpiryRetainsSessionAndRetries() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        await f.connect()
        _ = try await scheduledDelay(f.sleeper, at: 0)
        await f.client.setFailures([NativeIdentityError.transportUnavailable])
        f.clock.advance(960)
        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()
        XCTAssertEqual(f.store.connected, f.initial.session)
        XCTAssertFalse(f.store.notice?.localizedCaseInsensitiveContains("sign in again") == true)
        let saved = try await f.vault.loadCredentials(for: f.initial.session.credentialKey)
        XCTAssertEqual(saved, f.initial.credentials)
        // Network return can drive the due retry before the timer runs.
        f.clock.advance(10)
        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()
        let calls = await f.client.refreshCalls
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(f.store.connected?.expiresAt, f.clock.now().addingTimeInterval(900))
    }

    func testForeignRenewalIdentityDisconnectsWithoutRemovingSavedSignIn() async throws {
        for field in ["issuer", "session", "owner", "organization"] {
            let f = try RefreshFixture()
            defer { f.dispose() }
            await f.connect()
            let original = f.initial.session
            let serverAddress = f.store.serverAddress
            let storedAccount = NativeStoredAccount(session: original)
            f.clock.advance(960)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let accessEnd = f.clock.now().addingTimeInterval(900)
            var account: [String: String] = [
                "ownerId": original.account.ownerId, "displayName": original.account.displayName,
                "email": original.account.email,
            ]
            if field == "owner" { account["ownerId"] = "foreign-owner" }
            if field == "organization" { account["organizationId"] = "foreign-organization" }
            let body = try JSONSerialization.data(withJSONObject: [
                "protocolVersion": 1,
                "issuer": field == "issuer" ? "https://foreign.example.test" : original.issuer.rawValue,
                "sessionId": field == "session" ? UUID().uuidString : original.sessionId.uuidString,
                "account": account, "capabilities": original.capabilities.map(\.rawValue),
                "expiresAt": formatter.string(from: accessEnd),
                "tokenType": "Bearer", "accessToken": "fna1_" + String(repeating: "b", count: 43),
                "refreshToken": "fnr1_" + String(repeating: "s", count: 43),
                "refreshExpiresAt": formatter.string(from: accessEnd.addingTimeInterval(900)),
            ])
            await f.client.useHTTPRefresh(SuccessfulRefreshTransport(body: body))
            f.store.refreshIfNeeded()
            await f.store.waitForCurrentOperation()

            XCTAssertNil(f.store.connected, "Accepted a different \(field)")
            XCTAssertNil(f.store.hostedSession)
            XCTAssertTrue(f.store.hasError)
            XCTAssertEqual(f.store.accounts, [storedAccount])
            XCTAssertEqual(f.store.serverAddress, serverAddress)
            let savedAccounts = try await f.metadata.load()
            XCTAssertEqual(savedAccounts, [storedAccount])
            let saved = try await f.vault.loadCredentials(for: original.credentialKey)
            XCTAssertTrue(saved == f.initial.credentials)
            let revoked = await f.client.revoked
            XCTAssertTrue(revoked.isEmpty)

            f.clock.advance(300)
            f.store.refreshIfNeeded()
            await f.store.waitForCurrentOperation()
            let calls = await f.client.refreshCalls
            XCTAssertEqual(calls, 1, "A foreign \(field) should stop automatic renewal")
        }
    }

    func testLostRotationReplyThenInvalidGrantKeepsSavedSignInUntilServerReplays() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        await f.connect()
        f.clock.advance(960)
        let original = f.initial.session
        let accessEnd = f.clock.now().addingTimeInterval(900)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let reply = try JSONSerialization.data(withJSONObject: [
            "protocolVersion": 1, "issuer": original.issuer.rawValue, "sessionId": original.sessionId.uuidString,
            "account": ["ownerId": original.account.ownerId, "displayName": original.account.displayName,
                        "email": original.account.email],
            "capabilities": original.capabilities.map(\.rawValue), "expiresAt": formatter.string(from: accessEnd),
            "tokenType": "Bearer", "accessToken": "fna1_" + String(repeating: "b", count: 43),
            "refreshToken": "fnr1_" + String(repeating: "s", count: 43),
            "refreshExpiresAt": formatter.string(from: accessEnd.addingTimeInterval(900))
        ])
        let oldGrantRefused = try JSONSerialization.data(withJSONObject: [
            "protocolVersion": 1, "error": ["code": "invalid_grant", "message": "Already consumed", "retryable": false]
        ])
        let transport = LostRefreshReplyTransport(refusal: oldGrantRefused, reply: reply)
        await f.client.useHTTPRefresh(transport)
        for delay in [10.0, 30.0] {
            f.store.refreshIfNeeded()
            await f.store.waitForCurrentOperation()
            let saved = try await f.vault.loadCredentials(for: original.credentialKey)
            XCTAssertEqual(saved, f.initial.credentials)
            XCTAssertEqual(f.store.connected, original)
            XCTAssertNil(f.store.serverEndedAccount)
            f.clock.advance(delay)
        }

        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()
        let calls = await f.client.refreshCalls
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(f.store.connected?.expiresAt, accessEnd)
    }

    func testRepeatedClearInvalidGrantStopsRenewalAfterTwoMinutes() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        await f.connect()
        _ = try await scheduledDelay(f.sleeper, at: 0)
        await f.client.useHTTPRefresh(try InvalidGrantTransport(retryable: false))
        f.clock.advance(960)

        for (index, delay) in [30.0, 90.0].enumerated() {
            f.store.refreshIfNeeded()
            await f.store.waitForCurrentOperation()
            XCTAssertEqual(f.store.connected, f.initial.session)
            XCTAssertNil(f.store.notice)
            let scheduled = try await scheduledDelay(f.sleeper, at: index + 1)
            XCTAssertEqual(scheduled, delay)
            f.clock.shiftWallTime(300)
            f.clock.advance(delay - 1)
            f.store.refreshIfNeeded() // Wake and network notifications must respect the pause.
            await f.store.waitForCurrentOperation()
            let calls = await f.client.refreshCalls
            XCTAssertEqual(calls, index + 1)
            f.clock.shiftWallTime(-300)
            f.clock.advance(1)
        }

        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()
        XCTAssertNil(f.store.connected)
        XCTAssertNil(f.store.hostedSession)
        XCTAssertEqual(f.store.serverEndedAccount, f.initial.session.key)
        XCTAssertEqual(f.store.notice, "Fusion couldn’t renew this session. Sign in again to reconnect.")
        let revoked = await f.client.revoked
        XCTAssertTrue(revoked.isEmpty)

        f.clock.advance(300)
        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()
        let calls = await f.client.refreshCalls
        XCTAssertEqual(calls, 3)
    }

    func testConfirmedRefusalStaysStoppedAcrossRestartWithStaleSavedData() async throws {
        let preferences = try XCTUnwrap(RefreshDefaults(suiteName: UUID().uuidString))
        let f = try RefreshFixture(serverDefaults: preferences); defer { f.dispose() }
        await f.connect()
        await f.client.useHTTPRefresh(try InvalidGrantTransport(retryable: false))
        for delay in [960.0, 30.0, 90.0] {
            f.clock.advance(delay)
            f.store.refreshIfNeeded()
            await f.store.waitForCurrentOperation()
        }

        // Simulate persisted data remaining if the credential or metadata cleanup failed.
        let account = NativeStoredAccount(session: f.initial.session)
        try await f.metadata.upsert(account)
        try await f.vault.saveCredentials(f.initial.credentials, for: f.initial.session.credentialKey)
        let alternate = try NativeSession(issuer: account.key.issuer, sessionId: UUID(),
            account: NativeAccount(ownerId: "other-owner", displayName: "Other Account", email: "other@example.test"),
            expiresAt: f.clock.now().addingTimeInterval(900), capabilities: NativeCapability.allCases)
        try await f.metadata.upsert(NativeStoredAccount(session: alternate))
        try await f.vault.saveCredentials(f.initial.credentials, for: alternate.credentialKey)
        let restarted = f.restartStore(serverDefaults: preferences)
        restarted.loadAccounts()
        await restarted.waitForCurrentOperation()
        restarted.refreshIfNeeded()
        await restarted.waitForCurrentOperation()
        let calls = await f.client.refreshCalls
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(restarted.serverEndedAccount, account.key)
        XCTAssertEqual(restarted.notice, "Fusion couldn’t renew this session. Sign in again to reconnect.")
        XCTAssertNil(restarted.connected)

        let fresh = try NativeSession(issuer: account.key.issuer, sessionId: UUID(), account: account.session.account,
                                      expiresAt: f.clock.now().addingTimeInterval(900), capabilities: NativeCapability.allCases)
        let refresh = try NativeRefreshCredential("fnr1_" + String(repeating: "t", count: 43),
                                                  expiresAt: f.clock.now().addingTimeInterval(1800))
        await f.client.setExchangeGrant(NativeSessionGrant(session: fresh, accessToken: f.initial.accessToken, refreshCredential: refresh))
        restarted.connect(to: account.session.issuer.rawValue)
        await restarted.waitForCurrentOperation()
        XCTAssertEqual(restarted.connected, fresh)
        XCTAssertNil(restarted.serverEndedAccount)
    }

    func testRetryableInvalidGrantUsesGrowingPausesWithoutAskingForSignIn() async throws {
        let f = try RefreshFixture(refreshLifetime: 7200); defer { f.dispose() }
        await f.connect()
        _ = try await scheduledDelay(f.sleeper, at: 0)
        await f.client.useHTTPRefresh(try InvalidGrantTransport(retryable: true))
        f.clock.advance(960)

        for (index, delay) in [10.0, 30.0, 90.0, 180.0, 300.0, 300.0].enumerated() {
            f.store.refreshIfNeeded()
            await f.store.waitForCurrentOperation()
            XCTAssertEqual(f.store.connected, f.initial.session)
            XCTAssertNil(f.store.serverEndedAccount)
            XCTAssertNil(f.store.notice)
            let scheduled = try await scheduledDelay(f.sleeper, at: index + 1)
            XCTAssertEqual(scheduled, delay)
            f.clock.advance(delay)
        }
        let saved = try await f.vault.loadCredentials(for: f.initial.session.credentialKey)
        XCTAssertEqual(saved, f.initial.credentials)
    }

    func testAReplacementRefreshCredentialDoesNotInheritPreviousRefusals() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        await f.connect()
        await f.client.useHTTPRefresh(try InvalidGrantTransport(retryable: false))
        f.clock.advance(960)
        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()
        f.clock.advance(30)
        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()

        let replacement = try NativeSessionCredentials(
            accessToken: NativeAccessToken("fna1_" + String(repeating: "d", count: 43)),
            refreshCredential: NativeRefreshCredential("fnr1_" + String(repeating: "e", count: 43),
                                                       expiresAt: f.clock.now().addingTimeInterval(1800))
        )
        try await f.vault.saveCredentials(replacement, for: f.initial.session.credentialKey)
        f.clock.advance(90)
        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()
        let saved = try await f.vault.loadCredentials(for: f.initial.session.credentialKey)
        XCTAssertEqual(saved, replacement)
        XCTAssertEqual(f.store.connected, f.initial.session)
        XCTAssertNil(f.store.serverEndedAccount)
        XCTAssertNil(f.store.notice)
    }

    func testWakeWithUnexpectedRenewalResponseKeepsAccountAndRetriesQuietly() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        await f.connect()
        _ = try await scheduledDelay(f.sleeper, at: 0)
        await f.client.setFailures([NativeIdentityError.invalidResponse, NativeIdentityError.redirectRejected])
        f.clock.advance(960)
        XCTAssertEqual(f.store.chatSyncReadiness, .needsHostedCheck)
        for delay in [10.0, 30.0] {
            f.store.refreshIfNeeded()
            await f.store.waitForCurrentOperation()
            let saved = try await f.vault.loadCredentials(for: f.initial.session.credentialKey)
            XCTAssertEqual(saved, f.initial.credentials)
            XCTAssertEqual(f.store.connected, f.initial.session)
            XCTAssertNil(f.store.serverEndedAccount)
            XCTAssertNil(f.store.notice)
            XCTAssertFalse(f.store.hasError)
            f.clock.advance(delay)
        }
        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()
        XCTAssertEqual(f.store.connected?.expiresAt, f.clock.now().addingTimeInterval(900))
    }

    func testRenewalRetriesAfterKeychainReadFailure() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        await f.connect()
        _ = try await scheduledDelay(f.sleeper, at: 0)
        f.backend.failNextRead()
        f.clock.advance(960)
        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()
        XCTAssertEqual(f.store.connected, f.initial.session)
        XCTAssertFalse(f.store.hasError)

        guard f.store.connected != nil else { return }
        _ = try await scheduledDelay(f.sleeper, at: 1)
        f.clock.advance(10)
        await f.sleeper.resume(at: 1)
        _ = try await scheduledDelay(f.sleeper, at: 2)
        XCTAssertEqual(f.store.connected?.expiresAt, f.clock.now().addingTimeInterval(900))
    }

    func testAccountViewDescribesSessionRenewalInsteadOfAccessExpiry() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/FusionMac/Views/NativeAccountSettingsView.swift"))
        XCTAssertTrue(source.contains("Signed in · renews automatically"))
        XCTAssertTrue(source.contains("Session ends"))
        XCTAssertFalse(source.contains("LabeledContent(\"Expires\""))
        XCTAssertFalse(source.contains("session.expiresAt.formatted"), "The access deadline is not the session end.")
        let app = try String(contentsOf: root.appendingPathComponent("Sources/FusionMac/App/FusionMacApp.swift"))
        // Renewal starts with the window, after the rule for remembered consent is in place.
        let start = try XCTUnwrap(app.range(of: "                connection.startSessionRenewal()\n            }\n"))
        let task = try XCTUnwrap(app.range(of: "            .task {\n", options: .backwards, range: app.startIndex..<start.lowerBound))
        XCTAssertTrue(app[task.upperBound..<start.lowerBound].contains("connection.rememberedConsent = {"))
    }

    func testWakeNotificationRefreshesExpiredAccessWithoutWaitingForTimer() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        await f.connect()
        let application = NotificationCenter(), workspace = NotificationCenter()
        let lifecycle = NativeSessionRenewalLifecycle(connection: f.store,
            applicationNotifications: application, workspaceNotifications: workspace, monitorNetwork: false)
        let entered = expectation(description: "Wake refresh entered")
        await f.client.holdRefresh(entered)
        f.clock.advance(960)
        workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertEqual(f.store.connected, f.initial.session)
        application.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        lifecycle.networkPathChanged(isSatisfied: true)
        let calls = await f.client.refreshCalls
        XCTAssertEqual(calls, 1)
        await f.client.releaseRefresh()
        await f.store.waitForCurrentOperation()
        XCTAssertEqual(f.store.connected?.expiresAt, f.clock.now().addingTimeInterval(900))
        withExtendedLifetime(lifecycle) {}
    }

    func testActivationAndNetworkReturnEachRenewWhenDue() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        await f.connect()
        let application = NotificationCenter(), workspace = NotificationCenter()
        let lifecycle = NativeSessionRenewalLifecycle(connection: f.store,
            applicationNotifications: application, workspaceNotifications: workspace, monitorNetwork: false)
        let entered = expectation(description: "Activation refresh entered")
        await f.client.holdRefresh(entered)
        f.clock.advance(840)
        application.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        await fulfillment(of: [entered], timeout: 3)
        await f.client.releaseRefresh()
        await f.store.waitForCurrentOperation()
        f.clock.advance(960)
        lifecycle.networkPathChanged(isSatisfied: false)
        let before = await f.client.refreshCalls
        XCTAssertEqual(before, 1)
        lifecycle.networkPathChanged(isSatisfied: true)
        await f.store.waitForCurrentOperation()
        let after = await f.client.refreshCalls
        XCTAssertEqual(after, 2)
        XCTAssertNotNil(f.store.connected)
    }

    func testDisplayedSessionEndUsesRefreshDeadlineAndTracksRotation() async throws {
        let f = try RefreshFixture(refreshLifetime: 86_400); defer { f.dispose() }
        await f.connect()
        XCTAssertTrue(f.store.renewsAutomatically)
        XCTAssertEqual(f.store.sessionEndsAt, f.initial.refreshCredential?.expiresAt)
        XCTAssertNotEqual(f.store.sessionEndsAt, f.initial.session.expiresAt)
        f.clock.advance(840)
        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()
        let saved = try await f.vault.loadCredentials(for: f.initial.session.credentialKey)
        XCTAssertEqual(f.store.sessionEndsAt, saved?.refreshCredential?.expiresAt)
    }

    func testActivationDoesNotChurnNonextendableWorkOSSession() async throws {
        let f = try RefreshFixture(refreshLifetime: 900); defer { f.dispose() }
        await f.connect()
        f.clock.advance(840)
        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()
        let calls = await f.client.refreshCalls
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(f.store.connected, f.initial.session)
    }

    func testEarlyTimerAfterWallClockCorrectionRearmsDeadline() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        await f.connect()
        _ = try await scheduledDelay(f.sleeper, at: 0)
        f.clock.advance(600)
        await f.sleeper.resumeNext()
        let delay = try await scheduledDelay(f.sleeper, at: 1)
        XCTAssertEqual(delay, 240, accuracy: 0.001)
        let calls = await f.client.refreshCalls
        XCTAssertEqual(calls, 0)
        f.clock.advance(240)
        await f.sleeper.resume(at: 1)
        _ = try await scheduledDelay(f.sleeper, at: 2)
        XCTAssertEqual(f.store.connected?.expiresAt, f.clock.now().addingTimeInterval(900))
    }

    func testConcurrentCredentialReplacementRenewsWithTheSavedPair() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        await f.connect()
        f.clock.advance(840)
        let replacement = try await f.client.refresh(session: f.initial.session, credential: f.initial.refreshCredential!)
        try await f.vault.saveCredentials(replacement.credentials, for: f.initial.session.credentialKey)
        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()
        let saved = try await f.vault.loadCredentials(for: f.initial.session.credentialKey)
        let metadata = try await f.metadata.load()
        XCTAssertEqual(saved, replacement.credentials)
        XCTAssertEqual(metadata, [NativeStoredAccount(session: replacement.session)])
        XCTAssertEqual(f.store.connected, replacement.session)
        let used = await f.client.lastRefreshInput
        XCTAssertEqual(used, replacement.refreshCredential)
        XCTAssertNil(f.store.serverEndedAccount)
        XCTAssertFalse(f.store.hasError)
    }

    func testCancellingRefreshKeepsTheRotatedGrantForRetry() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        await f.connect()
        let entered = expectation(description: "Cancellable refresh entered")
        await f.client.holdRefresh(entered)
        f.clock.advance(960)
        f.store.refreshIfNeeded()
        await fulfillment(of: [entered], timeout: 3)
        f.store.cancelSignIn()
        await f.client.releaseRefresh()
        await f.store.waitForCurrentOperation()
        let saved = try await f.vault.loadCredentials(for: f.initial.session.credentialKey)
        let revoked = await f.client.revoked
        XCTAssertEqual(saved, f.initial.credentials)
        XCTAssertTrue(revoked.isEmpty)
        XCTAssertEqual(f.store.connected, f.initial.session)
        let renewedAccessEnd = f.clock.now().addingTimeInterval(900)
        f.clock.advance(10)
        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()
        let calls = await f.client.refreshCalls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(f.store.connected?.expiresAt, renewedAccessEnd)
    }

    func testOfflineLaunchRetainsRenewableAccountAndRetriesOnNetworkReturn() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        try await f.metadata.upsert(NativeStoredAccount(session: f.initial.session))
        try await f.vault.saveCredentials(f.initial.credentials, for: f.initial.session.credentialKey)
        await f.client.setFailures([NativeIdentityError.transportUnavailable])
        f.clock.advance(960)
        f.store.loadAccounts()
        await f.store.waitForCurrentOperation()
        XCTAssertEqual(f.store.connected, f.initial.session)
        XCTAssertEqual(f.store.sessionEndsAt, f.initial.refreshCredential?.expiresAt)
        XCTAssertFalse(f.store.notice?.localizedCaseInsensitiveContains("sign in again") == true)
        f.clock.advance(10)
        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()
        let calls = await f.client.refreshCalls
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(f.store.connected?.expiresAt, f.clock.now().addingTimeInterval(900))
    }

    func testLaunchDoesNotChooseBetweenMultipleSavedAccounts() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        try await f.metadata.upsert(NativeStoredAccount(session: f.initial.session))
        let other = try NativeSession(issuer: f.initial.session.issuer, sessionId: UUID(),
            account: NativeAccount(ownerId: "another-owner", displayName: "Another Account", email: "other@example.test"),
            expiresAt: f.initial.session.expiresAt, capabilities: NativeCapability.allCases)
        try await f.metadata.upsert(NativeStoredAccount(session: other))
        try await f.vault.saveCredentials(f.initial.credentials, for: f.initial.session.credentialKey)
        f.store.loadAccounts()
        await f.store.waitForCurrentOperation()
        let calls = await f.client.refreshCalls
        XCTAssertEqual(calls, 0)
        XCTAssertNil(f.store.connected)
        XCTAssertEqual(f.store.accounts.count, 2)
    }

    func testRefreshIsScheduledBeforeExpiry() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        await f.connect()
        XCTAssertEqual(f.store.connected, f.initial.session)
        let delay = try await scheduledDelay(f.sleeper, at: 0)
        XCTAssertEqual(delay, 840, accuracy: 0.001, "Refresh must run one minute before the 15-minute access expiry.")
        guard abs(delay - 840) < 0.001 else { return }
        f.clock.advance(840)
        await f.sleeper.resumeNext()
        let nextDelay = try await scheduledDelay(f.sleeper, at: 1)
        XCTAssertEqual(nextDelay, 840, accuracy: 0.001)
        let calls = await f.client.refreshCalls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(f.store.connected?.sessionId, f.initial.session.sessionId)
        XCTAssertEqual(f.store.connected?.expiresAt, f.clock.now().addingTimeInterval(900))
    }

    func testWorkOSBoundDoesNotCauseImmediateRefreshChurn() async throws {
        let f = try RefreshFixture(refreshLifetime: 900); defer { f.dispose() }
        await f.connect()
        let delay = try await scheduledDelay(f.sleeper, at: 0)
        XCTAssertEqual(delay, 900, accuracy: 0.001, "A grant ending with access cannot extend that WorkOS session.")
        f.clock.advance(900)
        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()
        let calls = await f.client.refreshCalls
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(f.store.connected, f.initial.session)
        XCTAssertNil(f.store.serverEndedAccount)
        XCTAssertNil(f.store.notice)
    }

    func testRefreshCredentialIsSavedOnlyInKeychain() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        await f.connect()
        let saved = try await f.vault.loadCredentials(for: f.initial.session.credentialKey)
        XCTAssertEqual(saved?.refreshCredential, f.initial.refreshCredential, "Sign-in must persist the refresh credential with access in one Keychain item.")
        XCTAssertEqual(saved?.accessToken, f.initial.accessToken)
        XCTAssertEqual(f.backend.itemCount, 1)
        let data = try Data(contentsOf: f.root.appendingPathComponent("accounts.json"))
        let text = String(decoding: data, as: UTF8.self)
        for forbidden in ["refreshToken", "refreshCredential", "refreshExpiresAt", "fnr1_", "fna1_", f.initial.refreshCredential!.rawValue] {
            XCTAssertFalse(text.contains(forbidden), "Metadata must contain no credentials or refresh grant fields.")
        }
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(document.keys), ["schemaVersion", "accounts"])
        let accounts = try XCTUnwrap(document["accounts"] as? [[String: Any]])
        XCTAssertEqual(accounts.count, 1)
        let session = try XCTUnwrap(accounts.first?["session"] as? [String: Any])
        XCTAssertEqual(Set(session.keys), ["issuer", "sessionId", "account", "expiresAt", "capabilities"])
        XCTAssertFalse(String(reflecting: f.initial).contains(f.initial.refreshCredential!.rawValue))
    }

    func testRefreshDenialClearsOnlyTheExactAccountAndCredential() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        await f.connect()
        let otherSession = try NativeSession(issuer: f.initial.session.issuer, sessionId: UUID(),
            account: NativeAccount(ownerId: "other-owner", displayName: "Other Fixture", email: "other@example.test"),
            expiresAt: f.initial.session.expiresAt, capabilities: NativeCapability.allCases)
        let other = NativeStoredAccount(session: otherSession)
        try await f.metadata.upsert(other)
        try await f.vault.saveCredentials(f.initial.credentials, for: otherSession.credentialKey)
        await f.client.setFailures([NativeIdentityError.signedOut])
        f.clock.advance(840)
        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()
        XCTAssertNil(f.store.connected)
        XCTAssertEqual(f.store.notice, "Signed out on this Mac. Sign in again")
        let removed = try await f.vault.loadCredentials(for: f.initial.session.credentialKey)
        let preserved = try await f.vault.loadCredentials(for: otherSession.credentialKey)
        let accounts = try await f.metadata.load()
        XCTAssertNil(removed)
        XCTAssertEqual(preserved, f.initial.credentials)
        XCTAssertEqual(accounts, [other])
    }

    func testExpiredRefreshCredentialIsRetainedWithoutSendingIt() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        let account = NativeStoredAccount(session: f.initial.session)
        try await f.metadata.upsert(account)
        try await f.vault.saveCredentials(f.initial.credentials, for: f.initial.session.credentialKey)
        f.clock.advance(1801)
        f.store.reconnect(account)
        await f.store.waitForCurrentOperation()
        XCTAssertEqual(f.store.connected, f.initial.session)
        XCTAssertNil(f.store.serverEndedAccount)
        XCTAssertNil(f.store.notice)
        let calls = await f.client.refreshCalls
        let remaining = try await f.vault.loadCredentials(for: f.initial.session.credentialKey)
        XCTAssertEqual(calls, 0, "An expired local grant must be rejected before an upstream request.")
        XCTAssertEqual(remaining, f.initial.credentials)
    }

    func testReconnectRefreshesPastAccessExpiryWhileGrantRemainsValid() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        let account = NativeStoredAccount(session: f.initial.session)
        try await f.metadata.upsert(account)
        try await f.vault.saveCredentials(f.initial.credentials, for: f.initial.session.credentialKey)
        f.clock.advance(960)
        f.store.reconnect(account)
        await f.store.waitForCurrentOperation()
        let refreshCalls = await f.client.refreshCalls
        let sessionCalls = await f.client.sessionCalls
        let saved = try await f.vault.loadCredentials(for: f.initial.session.credentialKey)
        XCTAssertEqual(refreshCalls, 1)
        XCTAssertEqual(sessionCalls, 0, "Expired access must not be sent to the session endpoint.")
        XCTAssertEqual(f.store.connected?.credentialKey, f.initial.session.credentialKey)
        XCTAssertEqual(f.store.connected?.expiresAt, f.clock.now().addingTimeInterval(900))
        XCTAssertNotEqual(saved?.accessToken, f.initial.accessToken)
        XCTAssertNotEqual(saved?.refreshCredential, f.initial.refreshCredential)
    }

    func testReconnectAfterLongSleepUsesWorkOSWindowWithoutBrowserSignIn() async throws {
        let f = try RefreshFixture(refreshLifetime: 86_400); defer { f.dispose() }
        let account = NativeStoredAccount(session: f.initial.session)
        try await f.metadata.upsert(account)
        try await f.vault.saveCredentials(f.initial.credentials, for: f.initial.session.credentialKey)
        f.clock.advance(7_200)
        f.store.reconnect(account)
        await f.store.waitForCurrentOperation()
        let refreshCalls = await f.client.refreshCalls
        let sessionCalls = await f.client.sessionCalls
        XCTAssertEqual(refreshCalls, 1)
        XCTAssertEqual(sessionCalls, 0)
        XCTAssertEqual(f.store.connected?.credentialKey, account.session.credentialKey)
        XCTAssertEqual(f.store.connected?.expiresAt, f.clock.now().addingTimeInterval(900))
    }

    func testTransientRefreshFailureRetriesInTenSecondsBeforeExpiry() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        await f.connect()
        _ = try await scheduledDelay(f.sleeper, at: 0)
        await f.client.setFailures([NativeIdentityError.transportUnavailable])
        f.clock.advance(840)
        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()
        let retryDelay = try await scheduledDelay(f.sleeper, at: 1)
        XCTAssertEqual(retryDelay, 10, accuracy: 0.001)
        XCTAssertEqual(f.store.connected, f.initial.session)
        let beforeRetry = try await f.vault.loadCredentials(for: f.initial.session.credentialKey)
        XCTAssertEqual(beforeRetry, f.initial.credentials)
        f.clock.advance(10)
        await f.sleeper.resume(at: 1)
        _ = try await scheduledDelay(f.sleeper, at: 2)
        let calls = await f.client.refreshCalls
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(f.store.connected?.expiresAt, f.clock.now().addingTimeInterval(900))
    }

    func testSignOutAfterRotationRevokesTheNewAccessToken() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        await f.connect()
        f.clock.advance(840)
        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()
        let rotated = try await f.vault.loadCredentials(for: f.initial.session.credentialKey)
        let newAccess = try XCTUnwrap(rotated?.accessToken)
        XCTAssertNotEqual(newAccess, f.initial.accessToken)
        f.store.signOut()
        await f.store.waitForCurrentOperation()
        let revoked = await f.client.revoked
        let remaining = try await f.vault.loadCredentials(for: f.initial.session.credentialKey)
        let accounts = try await f.metadata.load()
        XCTAssertEqual(revoked.last, newAccess)
        XCTAssertNil(remaining)
        XCTAssertTrue(accounts.isEmpty)
        XCTAssertNil(f.store.connected)
    }

    func testConditionalRemovalOfOldPairPreservesRotatedCredentials() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        let key = f.initial.session.credentialKey
        try await f.vault.saveCredentials(f.initial.credentials, for: key)
        f.clock.advance(840)
        let rotated = try await f.client.refresh(session: f.initial.session, credential: f.initial.refreshCredential!)
        try await f.vault.saveCredentials(rotated.credentials, for: key)
        let removedOld = try await f.vault.removeCredentials(f.initial.credentials, for: key)
        let afterOldCleanup = try await f.vault.loadCredentials(for: key)
        XCTAssertFalse(removedOld)
        XCTAssertEqual(afterOldCleanup, rotated.credentials)
        XCTAssertEqual(f.backend.itemCount, 1, "Rotation must replace a single Keychain item.")
        let removedCurrent = try await f.vault.removeCredentials(rotated.credentials, for: key)
        let afterCurrentCleanup = try await f.vault.loadCredentials(for: key)
        XCTAssertTrue(removedCurrent)
        XCTAssertNil(afterCurrentCleanup)
    }

    func testFailedRotatedCredentialWriteRetriesSaveWithoutRefreshingOrRevoking() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        await f.connect()
        f.backend.failNextWrite()
        f.clock.advance(840)
        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()
        let revoked = await f.client.revoked
        let remaining = try await f.vault.loadCredentials(for: f.initial.session.credentialKey)
        XCTAssertTrue(revoked.isEmpty)
        XCTAssertEqual(remaining, f.initial.credentials)
        XCTAssertEqual(f.store.connected, f.initial.session)
        XCTAssertFalse(f.store.hasError)

        let renewedAccessEnd = f.clock.now().addingTimeInterval(900)
        f.clock.advance(10)
        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()
        let calls = await f.client.refreshCalls
        let saved = try await f.vault.loadCredentials(for: f.initial.session.credentialKey)
        XCTAssertEqual(calls, 1)
        XCTAssertNotEqual(saved?.accessToken, f.initial.accessToken)
        XCTAssertEqual(f.store.connected?.expiresAt, renewedAccessEnd)
    }

    func testExplicitSignOutDuringSaveRetryRevokesTheRotatedAccess() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        await f.connect()
        f.backend.failNextWrite()
        f.clock.advance(840)
        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()
        f.store.signOut()
        await f.store.waitForCurrentOperation()
        let revoked = await f.client.revoked
        let saved = try await f.vault.loadCredentials(for: f.initial.session.credentialKey)
        let accounts = try await f.metadata.load()
        XCTAssertEqual(revoked, [try NativeAccessToken("fna1_" + String(repeating: "b", count: 43))])
        XCTAssertNil(saved)
        XCTAssertNil(f.store.connected)
        XCTAssertTrue(accounts.isEmpty)
    }

    func testDefiniteRefusalInvalidatesHostedGrantEvenIfKeychainRemovalFails() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        await f.connect()
        XCTAssertNotNil(f.store.hostedSession)
        f.backend.failNextRemove()
        await f.client.setFailures([NativeIdentityError.signedOut])
        f.clock.advance(840)
        f.store.refreshIfNeeded()
        await f.store.waitForCurrentOperation()
        XCTAssertNil(f.store.connected)
        XCTAssertNil(f.store.hostedSession)
        XCTAssertEqual(f.store.serverEndedAccount, f.initial.session.key)
    }

    func testRateLimitedReconnectKeepsSavedAccountAndSchedulesRetry() async throws {
        let f = try RefreshFixture(); defer { f.dispose() }
        let account = NativeStoredAccount(session: f.initial.session)
        try await f.metadata.upsert(account)
        try await f.vault.saveCredentials(f.initial.credentials, for: f.initial.session.credentialKey)
        await f.client.setFailures([NativeAuthRateLimitError(serverMessage: nil)])
        f.clock.advance(960)
        f.store.reconnect(account)
        await f.store.waitForCurrentOperation()
        XCTAssertEqual(f.store.connected, f.initial.session)
        XCTAssertFalse(f.store.hasError)
        XCTAssertNil(f.store.notice)
        guard f.store.connected != nil else { return }
        let delay = try await scheduledDelay(f.sleeper, at: 0)
        XCTAssertEqual(delay, 60)
    }

    private func scheduledDelay(_ sleeper: RefreshSleeper, at index: Int) async throws -> TimeInterval {
        let scheduled = expectation(description: "Scheduled sleep \(index)")
        await sleeper.observe(index, expectation: scheduled)
        await fulfillment(of: [scheduled], timeout: 3)
        let delay = await sleeper.delay(at: index)
        return try XCTUnwrap(delay)
    }
}

@MainActor
private final class RefreshFixture {
    let clock = RefreshClock()
    let sleeper = RefreshSleeper()
    let backend = RefreshMemoryKeychain()
    let root: URL
    let vault: KeychainNativeCredentialVault
    let metadata: NativeAccountMetadataStore
    let client: RefreshClient
    let initial: NativeSessionGrant
    let store: NativeConnectionStore

    init(refreshLifetime: TimeInterval = 1800, serverDefaults: UserDefaults? = nil) throws {
        let resolved = try XCTUnwrap(realpath(NSTemporaryDirectory(), nil))
        let parent = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        free(resolved)
        root = parent.appendingPathComponent("fusion-refresh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        vault = KeychainNativeCredentialVault(backend: backend)
        metadata = NativeAccountMetadataStore(rootURL: root)
        let issuer = try NativeIssuer("https://refresh.example.test")
        let session = try NativeSession(issuer: issuer, sessionId: UUID(),
            account: NativeAccount(ownerId: "refresh-fixture-owner", displayName: "Refresh Fixture", email: "fixture@example.test"),
            expiresAt: clock.now().addingTimeInterval(900), capabilities: NativeCapability.allCases)
        initial = NativeSessionGrant(session: session, accessToken: try NativeAccessToken("fna1_" + String(repeating: "a", count: 43)),
            refreshCredential: try NativeRefreshCredential("fnr1_" + String(repeating: "r", count: 43), expiresAt: clock.now().addingTimeInterval(refreshLifetime)))
        client = RefreshClient(initial: initial, clock: clock)
        let capturedClock = self.clock, capturedSleeper = self.sleeper
        store = NativeConnectionStore(client: client, vault: vault, metadata: metadata, browser: RefreshBrowser(client: client),
            serverDefaults: serverDefaults, now: { capturedClock.now() }, renewalNow: { capturedClock.renewalNow() }, sleep: { seconds in try await capturedSleeper.sleep(seconds) })
    }

    func restartStore(serverDefaults: UserDefaults) -> NativeConnectionStore {
        NativeConnectionStore(client: client, vault: vault, metadata: metadata, browser: RefreshBrowser(client: client),
            serverDefaults: serverDefaults, now: { [clock] in clock.now() },
            renewalNow: { [clock] in clock.renewalNow() }, sleep: { [sleeper] seconds in try await sleeper.sleep(seconds) })
    }

    func connect() async {
        store.connect(to: initial.session.issuer.rawValue)
        await store.waitForCurrentOperation()
        XCTAssertNotNil(store.connected, "Synthetic sign-in failed: \(store.notice ?? "No notice")")
    }

    func dispose() {
        let sleeper = self.sleeper
        Task { await sleeper.cancelAll() }
        try? FileManager.default.removeItem(at: root)
    }
}

private final class RefreshDefaults: UserDefaults, @unchecked Sendable {
    private var selection: Data?
    override func data(forKey defaultName: String) -> Data? { selection }
    override func set(_ value: Any?, forKey defaultName: String) { selection = value as? Data }
}

private final class RefreshClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    private var renewalTime = ContinuousClock.now
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return value }
    func renewalNow() -> ContinuousClock.Instant { lock.lock(); defer { lock.unlock() }; return renewalTime }
    func advance(_ seconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        value = value.addingTimeInterval(seconds)
        renewalTime = renewalTime.advanced(by: .seconds(seconds))
    }
    func shiftWallTime(_ seconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        value = value.addingTimeInterval(seconds)
    }
}

private actor RefreshSleeper {
    private var closed = false
    private var delays: [TimeInterval] = []
    private var pending: [(id: UUID, index: Int, continuation: CheckedContinuation<Void, Error>)] = []
    private var observers: [Int: XCTestExpectation] = [:]

    func sleep(_ seconds: TimeInterval) async throws {
        guard !closed else { throw CancellationError() }
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let index = delays.count
                pending.append((id, index, continuation))
                delays.append(seconds)
                observers.removeValue(forKey: index)?.fulfill()
            }
        } onCancel: { Task { await self.cancel(id) } }
    }
    func observe(_ index: Int, expectation: XCTestExpectation) {
        if delays.indices.contains(index) { expectation.fulfill() }
        else { observers[index] = expectation }
    }
    func delay(at index: Int) -> TimeInterval? { delays.indices.contains(index) ? delays[index] : nil }
    func resumeNext() { if !pending.isEmpty { pending.removeFirst().continuation.resume() } }
    func resume(at index: Int) {
        guard let position = pending.firstIndex(where: { $0.index == index }) else { return }
        pending.remove(at: position).continuation.resume()
    }
    private func cancel(_ id: UUID) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        pending.remove(at: index).continuation.resume(throwing: CancellationError())
    }
    func cancelAll() {
        closed = true
        let saved = pending; pending.removeAll()
        for entry in saved { entry.continuation.resume(throwing: CancellationError()) }
    }
}

private final class RefreshMemoryKeychain: NativeKeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    private var rejectNextWrite = false
    private var rejectNextRead = false
    private var rejectNextRemove = false
    var itemCount: Int { lock.lock(); defer { lock.unlock() }; return values.count }
    func failNextWrite() { lock.lock(); defer { lock.unlock() }; rejectNextWrite = true }
    func write(_ data: Data, account: String) throws {
        lock.lock(); defer { lock.unlock() }
        if rejectNextWrite { rejectNextWrite = false; throw NativeIdentityError.keychainUnavailable }
        values[account] = data
    }
    func failNextRead() { lock.lock(); defer { lock.unlock() }; rejectNextRead = true }
    func read(account: String) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        if rejectNextRead { rejectNextRead = false; throw NativeIdentityError.keychainUnavailable }
        return values[account]
    }
    func failNextRemove() { lock.lock(); defer { lock.unlock() }; rejectNextRemove = true }
    func remove(account: String) throws {
        lock.lock(); defer { lock.unlock() }
        if rejectNextRemove { rejectNextRemove = false; throw NativeIdentityError.keychainUnavailable }
        values.removeValue(forKey: account)
    }
}

private actor RefreshClient: NativeAuthClient {
    let initial: NativeSessionGrant
    let clock: RefreshClock
    private var attempt: NativeAuthAttempt?
    private(set) var refreshCalls = 0
    private(set) var lastRefreshInput: NativeRefreshCredential?
    private(set) var sessionCalls = 0
    private(set) var revoked: [NativeAccessToken] = []
    private var failures: [any Error] = []
    private var httpRefresh: URLSessionNativeAuthClient?
    private var exchangeGrant: NativeSessionGrant?
    func setExchangeGrant(_ grant: NativeSessionGrant) { exchangeGrant = grant }
    func useHTTPRefresh(_ transport: any NativeHTTPTransport) {
        httpRefresh = URLSessionNativeAuthClient(transport: transport, now: { [clock] in clock.now() })
    }
    private var refreshEntered: XCTestExpectation?
    private var refreshContinuation: CheckedContinuation<Void, Never>?
    func holdRefresh(_ entered: XCTestExpectation) { refreshEntered = entered }
    func releaseRefresh() { refreshContinuation?.resume(); refreshContinuation = nil; refreshEntered = nil }
    init(initial: NativeSessionGrant, clock: RefreshClock) { self.initial = initial; self.clock = clock }
    func setFailures(_ failures: [any Error]) { self.failures = failures }
    func capabilities(issuer: NativeIssuer) -> NativeCapabilityDescriptor {
        NativeCapabilityDescriptor(issuer: issuer, capabilities: NativeCapability.allCases, refreshSupported: true)
    }
    func start(_ attempt: NativeAuthAttempt) throws -> NativeAuthStart {
        self.attempt = attempt
        let id = UUID()
        return try NativeAuthStart(issuer: attempt.issuer, transactionId: id,
            authorizationURL: attempt.issuer.endpoint("/native/auth/authorize?transactionId=\(id.uuidString.lowercased())"),
            expiresAt: clock.now().addingTimeInterval(300))
    }
    func callback(for authorizationURL: URL) throws -> URL {
        guard let attempt, let transaction = URLComponents(url: authorizationURL, resolvingAgainstBaseURL: false)?.queryItems?.first?.value else { throw NativeIdentityError.invalidCallback }
        var callback = URLComponents(string: NativeAuthCallback.redirectURI)!
        callback.queryItems = [URLQueryItem(name: "transactionId", value: transaction), URLQueryItem(name: "state", value: attempt.state),
            URLQueryItem(name: "issuer", value: attempt.issuer.rawValue), URLQueryItem(name: "code", value: String(repeating: "c", count: 43))]
        return callback.url!
    }
    func exchange(start: NativeAuthStart, code: String, attempt: NativeAuthAttempt) -> NativeSessionGrant { exchangeGrant ?? initial }
    func session(issuer: NativeIssuer, accessToken: NativeAccessToken) -> NativeSession { sessionCalls += 1; return initial.session }
    func refresh(session: NativeSession, credential: NativeRefreshCredential) async throws -> NativeSessionGrant {
        refreshCalls += 1
        lastRefreshInput = credential
        if let refreshEntered {
            await withCheckedContinuation { continuation in
                refreshContinuation = continuation
                refreshEntered.fulfill()
            }
        }
        if !failures.isEmpty { throw failures.removeFirst() }
        if let httpRefresh { return try await httpRefresh.refresh(session: session, credential: credential) }
        guard session.credentialKey == initial.session.credentialKey, credential.expiresAt > clock.now() else { throw NativeIdentityError.signedOut }
        let renewed = try NativeSession(issuer: session.issuer, sessionId: session.sessionId, account: session.account,
            expiresAt: clock.now().addingTimeInterval(900), capabilities: session.capabilities)
        return NativeSessionGrant(session: renewed, accessToken: try NativeAccessToken("fna1_" + String(repeating: "b", count: 43)),
            refreshCredential: try NativeRefreshCredential("fnr1_" + String(repeating: "s", count: 43), expiresAt: clock.now().addingTimeInterval(1800)))
    }
    func cancel(start: NativeAuthStart, attempt: NativeAuthAttempt) {}
    func revoke(issuer: NativeIssuer, accessToken: NativeAccessToken) { revoked.append(accessToken) }
}

private struct InvalidGrantTransport: NativeHTTPTransport {
    let body: Data

    init(retryable: Bool) throws {
        body = try JSONSerialization.data(withJSONObject: [
            "protocolVersion": 1, "error": ["code": "invalid_grant", "message": "Grant refused", "retryable": retryable]
        ])
    }

    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> NativeHTTPResult {
        NativeHTTPResult(statusCode: 400, url: request.url!, mimeType: "application/json", data: body)
    }
}

private struct SuccessfulRefreshTransport: NativeHTTPTransport {
    let body: Data

    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> NativeHTTPResult {
        NativeHTTPResult(statusCode: 200, url: try XCTUnwrap(request.url), mimeType: "application/json", data: body)
    }
}

private actor LostRefreshReplyTransport: NativeHTTPTransport {
    let refusal: Data
    let reply: Data
    private var attempts = 0
    private var originalRequest: Data?

    init(refusal: Data, reply: Data) {
        self.refusal = refusal
        self.reply = reply
    }

    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> NativeHTTPResult {
        attempts += 1
        if attempts == 1 {
            originalRequest = request.httpBody
            throw NativeIdentityError.transportUnavailable
        }
        guard let originalRequest, request.httpBody == originalRequest else { throw NativeIdentityError.invalidResponse }
        return NativeHTTPResult(statusCode: attempts == 2 ? 400 : 200, url: request.url!,
                                mimeType: "application/json", data: attempts == 2 ? refusal : reply)
    }
}

@MainActor
private final class RefreshBrowser: NativeBrowserAuthenticating {
    let client: RefreshClient
    init(client: RefreshClient) { self.client = client }
    func authenticate(at url: URL, callbackScheme: String) async throws -> URL { try await client.callback(for: url) }
    func cancel() {}
}
