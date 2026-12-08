import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeTerminalShellSettingsTests: XCTestCase {
    func testTerminalHasItsOwnSettingsSection() {
        XCTAssertNotNil(NativeSettingsTab(rawValue: "terminal"),
                        "Shell setup must be reachable from Settings → Terminal")
    }

    func testUserOpenedTerminalsDefaultToUserSetup() throws {
        let (settings, defaults, suite) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(settings.choice, .user)
        XCTAssertFalse(settings.needsConfirmation)
    }

    func testStartupProfileImportIsInSessionDetails() throws {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: package.appendingPathComponent(
            "Sources/FusionMac/Views/TerminalPaneView.swift"), encoding: .utf8)
        let introduction = try XCTUnwrap(source.range(of: "private var introduction:"))
        let review = try XCTUnwrap(source.range(of: "private var startupReview:", range: introduction.upperBound..<source.endIndex))
        let details = try XCTUnwrap(source.range(of: "private var details:", range: review.upperBound..<source.endIndex))
        XCTAssertFalse(source[introduction.upperBound..<review.lowerBound].contains("startupReview"))
        XCTAssertTrue(source[details.upperBound...].contains("startupReview"))
        XCTAssertFalse(source.contains("JSON fields:"))
    }

    func testReturningToUserSetupNeedsOneExplicitConfirmation() throws {
        let (settings, defaults, suite) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite) }
        settings.choose(.isolated)
        settings.choose(.user)
        XCTAssertEqual(settings.choice, .isolated)
        XCTAssertTrue(settings.needsConfirmation)
        settings.cancelUserSetup()
        XCTAssertEqual(NativeTerminalShellSettings(defaults: defaults).choice, .isolated)
        settings.choose(.user)
        settings.confirmUserSetup()
        XCTAssertEqual(settings.choice, .user)
        XCTAssertFalse(settings.needsConfirmation)
        let restored = NativeTerminalShellSettings(defaults: defaults)
        restored.choose(.isolated)
        restored.choose(.user)
        XCTAssertEqual(restored.choice, .user)
        XCTAssertFalse(restored.needsConfirmation)
    }

    func testPaneLabelSurvivesSettingsAndStoreRestart() throws {
        let (settings, defaults, suite) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite) }
        let pane = UUID()
        settings.record(.user, for: pane)
        settings.choose(.isolated)
        settings.record(.isolated, for: pane)
        let restored = NativeTerminalShellSettings(defaults: defaults)
        XCTAssertEqual(restored.choice, .isolated)
        XCTAssertEqual(restored.recordedMode(for: pane)?.sessionLabel, "Your shell setup")
        XCTAssertNil(restored.recordedMode(for: UUID()))
        XCTAssertEqual(NativeTerminalShellSetup.isolated.sessionLabel, "Isolated")
    }

    func testMalformedStoredChoiceFailsClosedToIsolation() throws {
        let (_, defaults, suite) = try fixture()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("unknown", forKey: NativeTerminalShellSettings.storageKey)
        XCTAssertEqual(NativeTerminalShellSettings(defaults: defaults).choice, .isolated)
    }

    private func fixture() throws -> (NativeTerminalShellSettings, UserDefaults, String) {
        let suite = "ShellSettingsFixture-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return (NativeTerminalShellSettings(defaults: defaults), defaults, suite)
    }
}
