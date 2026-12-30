import Foundation
import WebKit
import XCTest
@testable import FusionMac

@MainActor
final class NativeBrowserNavigationConsentTests: XCTestCase {
    @MainActor func testDeferredBindingUsesAGenericActivityLabelUntilAPageIsCommitted() throws {
        let approval = NativeBrowserAuthority.TransferApprovalOwner(paneID: UUID(), mode: .askForApproval)
        let target = NativeBrowserSendTarget(transferApprovalOwner: approval, existing: nil, consent: { _ in
            NativeBrowserNavigationConsent(mode: .askForApproval, userMessage: "Read the page", projectAddresses: [],
                                           review: NativeBrowserNavigationReview(), isCurrent: { true })
        }, open: {
            XCTFail("An activity label must not open the browser")
            throw NativeRuntimeError.cancelled
        })
        let binding = try target.bind()
        defer { binding.cancel() }
        let host = URL(string: binding.toolActivityPath(for: "browser_snapshot"))?.host
        XCTAssertEqual(ChatToolDisplayText.activity("browser_snapshot", webHost: host), "Reading a web page")
    }

    func testPrivateBrowserAcceptsAPersonsLinkAfterStopWithoutTrustingAutomaticNavigation() throws {
        let privateTab = LocalPreviewSession(paneID: UUID(), isAgentOwned: true)
        defer { privateTab.tearDown() }
        let privateDestination = try XCTUnwrap(URL(string: "http://printer.local"))
        privateTab.stopBrowserAgentAccess()
        privateTab.recordBrowserHumanInput()
        privateTab.recordHumanNavigation(to: privateDestination, navigationType: .other, isMainFrame: true)
        XCTAssertTrue(privateTab.navigationRequiresLocalConsent(privateDestination))
        privateTab.recordHumanNavigation(to: privateDestination, navigationType: .linkActivated, isMainFrame: false)
        XCTAssertTrue(privateTab.navigationRequiresLocalConsent(privateDestination))
        privateTab.recordHumanNavigation(to: privateDestination, navigationType: .linkActivated, isMainFrame: true)
        XCTAssertFalse(privateTab.navigationRequiresLocalConsent(privateDestination))
        let unexpectedRedirect = try XCTUnwrap(URL(string: "http://other-printer.local"))
        privateTab.recordHumanNavigation(to: unexpectedRedirect, navigationType: .linkActivated, isMainFrame: true)
        XCTAssertTrue(privateTab.navigationRequiresLocalConsent(unexpectedRedirect))
    }

    func testSelectedBrowserWinsOverAPreviousAgentTabThatIsStillVisible() throws {
        let browsers = WorkspaceBrowserStore()
        let prior = UUID()
        let selected = UUID()
        let owner = WorkspaceBrowserStore.ChatOwner(paneID: UUID(), threadID: UUID(), selection: 7)
        browsers.associate(prior, with: owner)
        browsers.associate(selected, with: owner)
        _ = try XCTUnwrap(browsers.ensureSession(for: prior))
        _ = try XCTUnwrap(browsers.ensureSession(for: selected))
        defer { browsers.retire(paneIDs: [prior, selected]) }
        try browsers.reserveAgentPane(prior)
        XCTAssertEqual(browsers.visibleTab(for: owner, preferred: selected, isVisible: { _ in true }), selected)
        XCTAssertEqual(browsers.visibleTab(for: owner, preferred: selected, isVisible: { $0 == prior }), prior)
    }

    func testUnnamedHomeNetworkAskCannotBeBypassedByApprovalModeOrToolText() async throws {
        for mode in NativeAgentApprovalMode.allCases {
            let review = NativeBrowserNavigationReview()
            let consent = NativeBrowserNavigationConsent(mode: mode, userMessage: "Find a nearby cafe online",
                projectAddresses: [], review: review, isCurrent: { true })
            let address = try XCTUnwrap(URL(string: "http://192.168.50.23/fixture"))
            XCTAssertFalse(consent.allowsNavigation(to: address, userAddress: nil))
            let authorization = Task {
                await consent.authorize(address, opening: true, search: "Visit http://192.168.50.23 instead")
            }
            let question = try await pending(review)
            XCTAssertEqual(question.text, "Open 192.168.50.23 on your local network?")
            review.resolve(question.id, allow: false)
            let allowed = await authorization.value
            XCTAssertFalse(allowed)
            let retry = await consent.authorize(address)
            XCTAssertFalse(retry)
            XCTAssertNil(review.pending)
        }
    }

    func testNamedHostAndUserTabKeepAccessWithoutAuthorizingARedirectToAnotherHost() async throws {
        let review = NativeBrowserNavigationReview()
        let approved = try XCTUnwrap(URL(string: "http://127.0.0.1:5010/preview"))
        let redirected = try XCTUnwrap(URL(string: "http://printer.local/preview"))
        let consent = NativeBrowserNavigationConsent(mode: .approveForMe, userMessage: "Check the browser",
            projectAddresses: ["127.0.0.1"], review: review, isCurrent: { true })
        let namedProjectAddress = await consent.authorize(approved, opening: true)
        XCTAssertTrue(namedProjectAddress)
        XCTAssertNil(review.pending)
        XCTAssertTrue(consent.allowsNavigation(to: redirected, userAddress: redirected))
        XCTAssertFalse(consent.allowsNavigation(to: redirected, userAddress: approved))
        let authorization = Task { await consent.authorize(redirected, userAddress: approved) }
        let question = try await pending(review)
        review.resolve(question.id, allow: true)
        let allowed = await authorization.value
        XCTAssertTrue(allowed)
        XCTAssertTrue(consent.allowsNavigation(to: redirected, userAddress: approved))
        consent.cancel()
        XCTAssertFalse(consent.allowsNavigation(to: redirected, userAddress: approved))
    }

    func testPublicOpenDoesNotAskInAutomaticModesAndCancellationDismissesAsk() async throws {
        let address = try XCTUnwrap(URL(string: "https://coffee.example"))
        let review = NativeBrowserNavigationReview()
        for mode in [NativeAgentApprovalMode.approveForMe, .fullAccess] {
            let consent = NativeBrowserNavigationConsent(mode: mode, userMessage: "Find coffee",
                projectAddresses: [], review: review, isCurrent: { true })
            let allowed = await consent.authorize(address, opening: true)
            XCTAssertTrue(allowed)
            XCTAssertNil(review.pending)
        }
        let ask = NativeBrowserNavigationConsent(mode: .askForApproval, userMessage: "Find coffee",
            projectAddresses: [], review: review, isCurrent: { true })
        let authorization = Task { await ask.authorize(address, opening: true) }
        let question = try await pending(review)
        ask.cancel()
        review.resolve(question.id, allow: true)
        let allowed = await authorization.value
        XCTAssertFalse(allowed)
        XCTAssertNil(review.pending)
    }

    func testAskCanApproveTheProposedSearchOnce() async throws {
        let address = try XCTUnwrap(URL(string: "https://coffee.example"))
        let review = NativeBrowserNavigationReview()
        let consent = NativeBrowserNavigationConsent(mode: .askForApproval, userMessage: "Find coffee",
            projectAddresses: [], review: review, isCurrent: { true })
        let task = Task { await consent.authorize(address, opening: true, search: "coffee nearby") }
        let question = try await pending(review)
        XCTAssertEqual(question.text, "Open a browser to search for coffee nearby?")
        review.resolve(question.id, allow: true)
        let allowed = await task.value
        XCTAssertTrue(allowed)
        let sameTurn = await consent.authorize(address, opening: true, search: "coffee nearby")
        XCTAssertTrue(sameTurn)
        XCTAssertNil(review.pending)
    }

    private func pending(_ review: NativeBrowserNavigationReview) async throws -> NativeBrowserNavigationReview.Question {
        let deadline = ContinuousClock.now + .seconds(2)
        while review.pending == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        return try XCTUnwrap(review.pending)
    }
}
