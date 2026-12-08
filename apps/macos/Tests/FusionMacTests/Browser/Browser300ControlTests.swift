import Foundation
import WebKit
import XCTest
@testable import FusionMac

@MainActor
final class Browser300ControlTests: XCTestCase {
    private let page = URL(string: "http://localhost:49152/fixture")!

    private func ready() throws -> (NativeBrowserAuthority, NativeBrowserAuthority.Run) {
        let authority = NativeBrowserAuthority()
        authority.documentSettled(at: page)
        try authority.allowCurrentSite()
        return (authority, try authority.beginRun())
    }

    func testBrowserPaneUsesTheWorkspaceProfile() throws {
        let profileID = UUID().uuidString.lowercased()
        let store = WorkspaceBrowserStore(profileID: profileID)
        defer { store.retireAll() }
        let session = try XCTUnwrap(store.ensureSession(for: UUID()))
        XCTAssertEqual(session.profileID, profileID)
        XCTAssertEqual(session.dataMode, .private)
    }

    func testTakeoverRefusesCallsAndHandbackKeepsRunWithFreshRevision() throws {
        let (authority, run) = try ready()
        let oldID = try XCTUnwrap(authority.documentID)
        let ticket = try authority.begin(.click, for: run, document: oldID, actualURL: page, isLoading: false)
        let oldResult = try authority.publicationPermit(for: ticket)
        let oldEffect = try authority.runPublicationPermit(for: run)
        let lifetime = try authority.runLifetimePermit(for: run)

        authority.takeOver()
        XCTAssertTrue(authority.isUserInControl)
        XCTAssertThrowsError(try authority.begin(.snapshot, for: run, actualURL: page, isLoading: false)) {
            XCTAssertEqual($0 as? NativeBrowserAuthority.Failure, .userHasControl)
        }
        XCTAssertEqual(authority.pending, ticket, "Dispatched callbacks must drain before reuse")
        XCTAssertFalse(oldResult.authorize())
        XCTAssertFalse(oldEffect.authorize())
        XCTAssertTrue(lifetime.authorize(), "The suspended turn must still be able to receive a refusal")

        authority.handBack()
        XCTAssertFalse(authority.isUserInControl)
        XCTAssertEqual(authority.run, run)
        XCTAssertNotEqual(authority.documentID, oldID)
        XCTAssertFalse(authority.mayPublish(ticket, actualURL: page, isLoading: false))
        XCTAssertFalse(oldEffect.authorize(), "Handback cannot reactivate a previous transfer permit")
        authority.finish(ticket)
        XCTAssertThrowsError(try authority.begin(.click, for: run, document: oldID, actualURL: page, isLoading: false))
        let fresh = try authority.begin(.snapshot, for: run, actualURL: page, isLoading: false)
        XCTAssertTrue(authority.mayPublish(fresh, actualURL: page, isLoading: false))
    }

    func testRecoveryInvalidatesPublishedEffectWithoutDroppingSameOriginRun() throws {
        let (authority, run) = try ready()
        let prior = try authority.begin(.click, for: run, actualURL: page, isLoading: false)
        let result = try authority.publicationPermit(for: prior)
        authority.invalidateEffects()
        authority.navigationStarted(to: page)
        authority.documentSettled(at: page)
        XCTAssertEqual(authority.run, run)
        XCTAssertFalse(result.authorize())
        XCTAssertFalse(authority.mayPublish(prior, actualURL: page, isLoading: false))
        authority.finish(prior)
        XCTAssertNotEqual(try authority.begin(.snapshot, for: run, actualURL: page, isLoading: false).documentID, prior.documentID)
    }

    func testHandbackCannotRestoreARevokedCrossOriginGrant() throws {
        let (authority, run) = try ready()
        let lifetime = try authority.runLifetimePermit(for: run)
        authority.takeOver()
        let other = URL(string: "http://localhost:49153/fixture")!
        authority.navigationStarted(to: other)
        authority.documentSettled(at: other)
        authority.handBack()
        XCTAssertNil(authority.grant)
        XCTAssertNil(authority.run)
        XCTAssertFalse(lifetime.authorize())
        XCTAssertThrowsError(try authority.begin(.snapshot, for: run, actualURL: other, isLoading: false))
    }

    func testEveryGovernedToolReturnsUserControlWithoutDispatch() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        session.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        session.webView.loadHTMLString("<title>Control fixture</title><button>Fixture</button>", baseURL: page)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while session.webView.isLoading || session.browserAuthority.documentID == nil {
            guard ContinuousClock.now < deadline else { throw NativeBrowserAuthority.Failure.unavailable }
            try await Task.sleep(for: .milliseconds(20))
        }
        try session.allowBrowserAgentOnCurrentSite()
        let binding = try NativeBrowserRunBinding(session: session)
        let document = try XCTUnwrap(session.browserAuthority.documentID).uuidString.lowercased()
        let ref = "br_" + document
        let args: [String: NativeBrowserToolArguments] = [
            "browser_click": .init(documentId: document, ref: ref),
            "browser_drag": .init(documentId: document, ref: ref, targetRef: "br_" + UUID().uuidString.lowercased()),
            "browser_fill_form": .init(documentId: document, fields: [.init(ref: ref, text: "fixture")]),
            "browser_find": .init(documentId: document, text: "fixture"),
            "browser_handle_dialog": .init(documentId: document, dialogId: document, accept: false),
            "browser_hover": .init(documentId: document, ref: ref),
            "browser_mouse_wheel": .init(documentId: document, deltaX: 0, deltaY: 10),
            "browser_navigate": .init(documentId: document, url: page.absoluteString),
            "browser_navigate_back": .init(documentId: document),
            "browser_press_key": .init(documentId: document, ref: ref, key: "Enter"),
            "browser_resize": .init(documentId: document, width: 500, height: 500),
            "browser_select_option": .init(documentId: document, ref: ref, optionRef: "bo_" + document),
            "browser_snapshot": .init(),
            "browser_tabs": .init(documentId: document, action: "list"),
            "browser_take_screenshot": .init(documentId: document),
            "browser_type": .init(documentId: document, ref: ref, text: "fixture"),
            "browser_upload": .init(documentId: document, ref: ref),
            "browser_wait_for": .init(documentId: document, text: "fixture", timeoutMs: 250),
        ]
        session.takeOverBrowser()
        for (name, arguments) in args.sorted(by: { $0.key < $1.key }) {
            let receipt = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
                grantID: binding.configuration.grantId, toolName: name, arguments: arguments))
            let body = try JSONSerialization.jsonObject(with: Data(receipt.output.utf8)) as? [String: String]
            XCTAssertFalse(receipt.success, name)
            XCTAssertEqual(body?["status"], "userHasControl", name)
            XCTAssertTrue(receipt.permit.authorize(), name)
            XCTAssertNil(session.browserAuthority.pending, name)
        }
        session.handBackBrowser()
        let fresh = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "browser_snapshot", arguments: .init()))
        XCTAssertTrue(fresh.success)
        let page = try JSONDecoder().decode(NativeBrowserDOMSnapshot.self, from: Data(fresh.output.utf8))
        XCTAssertNotEqual(page.documentID, document)
    }
}
