import os
import XCTest
@testable import FusionMac

@MainActor
final class NativeVendorStatusPresentationTests: XCTestCase {
    func testBelowMinimumShowsExactUpdateCommandInSettingsAndChat() {
        let status = NativeVendorProgramStatus(installedVersion: "0.1.0", state: .updateRequired,
                                               reason: "Codex 0.1.0 is below Fusion's minimum tested version.")
        let presentation = NativeVendorStatusPresentation(vendor: .codex, status: status)
        XCTAssertEqual(presentation.installedVersionText, "Installed version: 0.1.0")
        XCTAssertEqual(presentation.statusText, "Update needed: brew upgrade --cask codex")
        XCTAssertEqual(presentation.commandToCopy, "brew upgrade --cask codex")
        XCTAssertTrue(presentation.chatBannerText?.contains("brew upgrade --cask codex") == true)
    }

    func testNewerRejectedNamesReasonAndTestedVersionHelp() {
        let reason = "Codex 0.999.0 is newer than Fusion has tested."
        let status = NativeVendorProgramStatus(installedVersion: "0.999.0", state: .incompatible,
                                               reason: reason)
        let presentation = NativeVendorStatusPresentation(vendor: .codex, status: status)
        XCTAssertEqual(presentation.statusText, "Not compatible")
        XCTAssertEqual(presentation.reasonText, reason)
        XCTAssertTrue(presentation.testedVersionHelp?.contains("Use a tested version") == true)
        XCTAssertTrue(presentation.chatBannerText?.contains(reason) == true)
    }

    func testNewerCompatibleVersionWarnsButDoesNotBlockChat() {
        let status = NativeVendorProgramStatus(installedVersion: "0.999.0", state: .newerThanTested,
                                               reason: "Newer than Fusion has tested.")
        let presentation = NativeVendorStatusPresentation(vendor: .codex, status: status)
        XCTAssertEqual(presentation.statusText, "Newer than tested — should work")
        XCTAssertNil(presentation.chatBannerText)
        XCTAssertNil(presentation.testedVersionHelp)
    }

    func testSupportedRouteHasNoBlockedChatBanner() {
        let status = NativeVendorProgramStatus(installedVersion: "1.2.3", state: .supported,
                                               reason: nil)
        let presentation = NativeVendorStatusPresentation(vendor: .claude, status: status)
        XCTAssertEqual(presentation.statusText, "Supported")
        XCTAssertNil(presentation.chatBannerText)
        XCTAssertNil(presentation.commandToCopy)
    }

    func testClaudeBelowMinimumUsesClaudeUpdate() {
        let status = NativeVendorProgramStatus(installedVersion: "1.0.0", state: .updateRequired,
                                               reason: nil)
        let presentation = NativeVendorStatusPresentation(vendor: .claude, status: status)
        XCTAssertEqual(presentation.commandToCopy, "claude update")
        XCTAssertTrue(presentation.chatBannerText?.contains("claude update") == true)
    }

    func testCheckAgainReevaluatesBothProgramsWithoutRestart() async {
        let initial = NativeVendorProgramStatus(installedVersion: "0.1.0", state: .updateRequired,
                                                reason: "Update required")
        let supported = NativeVendorProgramStatus(installedVersion: "0.169.0", state: .supported,
                                                  reason: nil)
        let fixture = VendorStatusFixture(initial)
        let store = NativeVendorProgramSettings(statusLookup: { fixture.status(for: $0) })
        await store.prepareOnce()
        XCTAssertEqual(store.codexStatus, initial)
        XCTAssertEqual(store.claudeStatus, initial)
        fixture.set(supported)
        await store.refresh()
        XCTAssertEqual(store.codexStatus, supported)
        XCTAssertEqual(store.claudeStatus, supported)
        XCTAssertFalse(store.isChecking)
    }

    func test74XStatusVerificationLookupIsOffMain() async {
        let status = NativeVendorProgramStatus(installedVersion: nil, state: .unavailable, reason: nil)
        let observedMain = OSAllocatedUnfairLock(initialState: [Bool]())
        let store = NativeVendorProgramSettings(statusLookup: { _ in
            observedMain.withLock { $0.append(Thread.isMainThread) }
            return status
        })
        await store.refresh()
        XCTAssertEqual(observedMain.withLock { $0 }, [false, false])
    }
}

private final class VendorStatusFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var current: NativeVendorProgramStatus

    init(_ status: NativeVendorProgramStatus) { current = status }

    func set(_ status: NativeVendorProgramStatus) { lock.withLock { current = status } }

    func status(for _: NativeVendorExec.Vendor) -> NativeVendorProgramStatus {
        lock.withLock { current }
    }
}
