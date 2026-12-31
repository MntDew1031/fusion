import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeAgentApprovalSettingsTests: XCTestCase {
    func testPermissionSummariesMatchTheDesktopPicker() {
        XCTAssertEqual(NativeAgentApprovalMode.askForApproval.summary,
            "Review file changes and project-writing commands; read-only commands run without a question")
        XCTAssertEqual(NativeAgentApprovalMode.approveForMe.summary, "Project files can change or be deleted without asking. Undo a saved deletion from the chat. Fusion asks when it can’t save an undo copy.")
        XCTAssertEqual(NativeAgentApprovalMode.fullAccess.summary, "Full computer access (elevated risk)")
    }

    func testIsolatedSettingsDefaultToAskAndDoNotShareChanges() {
        let first = NativeAgentApprovalSettings()
        let second = NativeAgentApprovalSettings()

        XCTAssertEqual(first.mode, .askForApproval)
        XCTAssertEqual(second.mode, .askForApproval)
        first.setMode(.fullAccess)
        XCTAssertEqual(first.mode, .fullAccess)
        XCTAssertEqual(second.mode, .askForApproval)
    }

    func testPersistedModeRoundTripsThroughAnIsolatedDefaultsSuite() throws {
        try withDefaults { defaults in
            let first = NativeAgentApprovalSettings(defaults: defaults)
            XCTAssertEqual(first.mode, .askForApproval)

            first.setMode(.fullAccess)
            XCTAssertEqual(defaults.string(forKey: NativeAgentApprovalSettings.storageKey), "projectFullAccess")
            XCTAssertEqual(NativeAgentApprovalSettings(defaults: defaults).mode, .fullAccess)

            first.setMode(.approveForMe)
            XCTAssertEqual(defaults.string(forKey: NativeAgentApprovalSettings.storageKey), NativeAgentApprovalMode.approveForMe.rawValue)
            XCTAssertEqual(NativeAgentApprovalSettings(defaults: defaults).mode, .approveForMe)
        }
    }

    func testLegacyPersistedModesNeverSilentlyUpgradeDockerConsent() throws {
        try withDefaults { defaults in
            defaults.set("reviewChanges", forKey: NativeAgentApprovalSettings.storageKey)
            XCTAssertEqual(NativeAgentApprovalSettings(defaults: defaults).mode, .askForApproval)

            defaults.set("fullAccess", forKey: NativeAgentApprovalSettings.storageKey)
            XCTAssertEqual(NativeAgentApprovalSettings(defaults: defaults).mode, .approveForMe)

        }
    }

    func testCurrentFullAccessSpellingsSurviveReloadWithoutRewritingThePreference() throws {
        try withDefaults { defaults in
            for raw in ["fullAccessV2", "projectFullAccess"] {
                defaults.set(raw, forKey: NativeAgentApprovalSettings.storageKey)
                XCTAssertEqual(NativeAgentApprovalSettings(defaults: defaults).mode, .fullAccess, raw)
                XCTAssertEqual(defaults.string(forKey: NativeAgentApprovalSettings.storageKey), raw)
            }
        }
    }

    func testLegacyGlobalModeStaysStoredWhileOneSessionRequiresAsk() async throws {
        let suiteName = "FusionMacTests.SessionApproval." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("fullAccess", forKey: NativeAgentApprovalSettings.storageKey)
        let settings = NativeAgentApprovalSettings(defaults: defaults)
        XCTAssertEqual(settings.mode, .approveForMe)

        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("FusionSessionApproval-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = NativeAgentWorkspaceAccessStore(approvalSettings: settings)
        let second = NativeAgentWorkspaceAccessStore(approvalSettings: settings)
        let firstHost = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        let secondHost = try NativeAgentWorkspaceHost(rootURL: root, allowsEditing: true)
        func selection(_ host: NativeAgentWorkspaceHost) -> ProjectSelectionContext {
            .init(requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(), grantID: ProjectGrantID(),
                  grantRevision: 1, rootIdentity: host.rootIdentity, displayName: host.displayName, persistence: .sessionOnly)
        }
        await first.replaceHost(firstHost, selection: selection(firstHost))
        await second.replaceHost(secondHost, selection: selection(secondHost))
        defer { first.disconnect(); second.disconnect() }

        let originalPreferences = defaults.persistentDomain(forName: suiteName)
        first.requireApprovalForSession()
        first.requireApprovalForSession()
        XCTAssertEqual(originalPreferences as NSDictionary?, defaults.persistentDomain(forName: suiteName) as NSDictionary?)
        XCTAssertTrue(first.requiresApprovalForSession)
        XCTAssertEqual(first.approvalMode, .askForApproval)
        XCTAssertEqual(second.approvalMode, .approveForMe)
        XCTAssertEqual(defaults.string(forKey: NativeAgentApprovalSettings.storageKey), "fullAccess")

        settings.setMode(.fullAccess)
        XCTAssertEqual(first.approvalMode, .askForApproval)
        XCTAssertEqual(second.approvalMode, .approveForMe, "A default is not per-chat Full access confirmation")
        settings.setMode(.approveForMe)
        XCTAssertEqual(first.approvalMode, .askForApproval)
        XCTAssertEqual(second.approvalMode, .approveForMe)

        first.disconnect()
        XCTAssertFalse(first.requiresApprovalForSession)
        XCTAssertEqual(first.approvalMode, .approveForMe)
    }

    func testInvalidPersistedModeFallsBackToAskForApproval() throws {
        try withDefaults { defaults in
            defaults.set("future-unsupported-value", forKey: NativeAgentApprovalSettings.storageKey)
            let settings = NativeAgentApprovalSettings(defaults: defaults)

            XCTAssertEqual(settings.mode, .askForApproval)
            XCTAssertEqual(defaults.string(forKey: NativeAgentApprovalSettings.storageKey), "future-unsupported-value")
        }
    }

    func testObserversRunSynchronouslyOnlyForActualChangesAndDoNotRetainOwners() {
        let settings = NativeAgentApprovalSettings()
        var owner: ApprovalObserverOwner? = ApprovalObserverOwner()
        var observations: [NativeAgentApprovalMode] = []
        settings.observe(owner: owner!) { observations.append(settings.mode) }

        settings.setMode(.askForApproval)
        XCTAssertEqual(observations, [])
        settings.setMode(.fullAccess)
        XCTAssertEqual(observations, [.fullAccess])
        settings.setMode(.fullAccess)
        XCTAssertEqual(observations, [.fullAccess])

        owner = nil
        settings.setMode(.askForApproval)
        XCTAssertEqual(observations, [.fullAccess])
    }

    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suiteName = "FusionMacTests.NativeAgentApprovalSettings." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        try body(defaults)
    }
}

@MainActor
private final class ApprovalObserverOwner {}
