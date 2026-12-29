import XCTest
@testable import FusionMac

@MainActor
final class NativeBrowserAuthorityTests: XCTestCase {
    private let page = URL(string: "https://example.com/app")!

    private func ready() throws -> (NativeBrowserAuthority, NativeBrowserAuthority.Run) {
        let owner = NativeBrowserAuthority()
        owner.documentSettled(at: page)
        try owner.allowCurrentSite()
        return (owner, try owner.beginRun())
    }

    func testAccessRequiresSettledPageAndExplicitSiteGrant() throws {
        let owner = NativeBrowserAuthority()
        XCTAssertThrowsError(try owner.allowCurrentSite())
        owner.documentSettled(at: page)
        XCTAssertThrowsError(try owner.beginRun())
        let grant = try owner.allowCurrentSite()
        XCTAssertEqual(grant.origin, "https://example.com")
        XCTAssertEqual(try owner.beginRun().grant, grant)
    }

    func testTabAccessContinuesAcrossSitesButOldDocumentReferencesDoNot() throws {
        let owner = NativeBrowserAuthority()
        owner.documentSettled(at: page)
        try owner.allowCurrentSite(tabScoped: true)
        let run = try owner.beginRun()
        let snapshot = try owner.begin(.snapshot, for: run, actualURL: page, isLoading: false)
        let other = URL(string: "https://example.org/next")!
        owner.navigationStarted(to: other)
        XCTAssertFalse(owner.mayPublish(snapshot, actualURL: other, isLoading: true))
        owner.finish(snapshot)
        owner.documentSettled(at: other)
        XCTAssertEqual(owner.run, run)
        XCTAssertThrowsError(try owner.begin(.click, for: run, document: snapshot.documentID, actualURL: other, isLoading: false))
        let current = try owner.begin(.snapshot, for: run, actualURL: other, isLoading: false)
        XCTAssertTrue(owner.mayPublish(current, actualURL: other, isLoading: false))
        owner.takeOver()
        XCTAssertFalse(owner.mayPublish(current, actualURL: other, isLoading: false))
    }

    func testTabAccessStillRefusesAURLWithCredentials() throws {
        let owner = NativeBrowserAuthority()
        owner.documentSettled(at: page)
        try owner.allowCurrentSite(tabScoped: true)
        let run = try owner.beginRun()
        let unexpected = URL(string: "https://person:example@example.org/")!
        owner.navigationStarted(to: unexpected)
        owner.documentSettled(at: unexpected)
        XCTAssertThrowsError(try owner.begin(.snapshot, for: run, actualURL: unexpected, isLoading: false))
    }

    func testOpeningATabDoesNotAuthorizeAnotherChatOrAChangedSelection() {
        let store = WorkspaceBrowserStore()
        let pane = UUID(), tab = UUID()
        let first = WorkspaceBrowserStore.ChatOwner(paneID: pane, threadID: UUID(), selection: 1)
        let other = WorkspaceBrowserStore.ChatOwner(paneID: pane, threadID: UUID(), selection: 2)
        let anotherPane = WorkspaceBrowserStore.ChatOwner(paneID: UUID(), threadID: first.threadID, selection: 1)
        store.associate(tab, with: first)
        XCTAssertEqual(store.visibleTab(for: first, isVisible: { $0 == tab }), tab)
        XCTAssertNil(store.visibleTab(for: other, isVisible: { _ in true }))
        XCTAssertNil(store.visibleTab(for: anotherPane, isVisible: { _ in true }))
        XCTAssertNil(store.visibleTab(for: first, isVisible: { _ in false }))
    }

    func testStoppingTheOpeningTurnImmediatelyFencesItsAttachedTab() throws {
        let opener = NativeBrowserPublicationPermit.opening()
        let owner = NativeBrowserAuthority()
        owner.documentSettled(at: page)
        try owner.allowCurrentSite(tabScoped: true)
        let run = try owner.beginRun(prerequisite: opener)
        let action = try owner.begin(.click, for: run, actualURL: page, isLoading: false)
        let result = try owner.publicationPermit(for: action)
        XCTAssertTrue(result.authorize())
        opener.revoke()
        XCTAssertFalse(result.authorize())
        XCTAssertFalse(owner.mayPublish(action, actualURL: page, isLoading: false))
    }

    func testTakeControlRevokesPublicationButKeepsDrainingSlot() throws {
        let (owner, run) = try ready()
        let op = try owner.begin(.click, for: run, actualURL: page, isLoading: false)
        owner.revoke()
        XCTAssertFalse(owner.mayPublish(op, actualURL: page, isLoading: false))
        XCTAssertThrowsError(try owner.allowCurrentSite())
        XCTAssertEqual(owner.pending, op)
        owner.finish(op)
        try owner.allowCurrentSite()
        let newRun = try owner.beginRun()
        XCTAssertNotEqual(newRun, run)
        XCTAssertThrowsError(try owner.begin(.snapshot, for: run, actualURL: page, isLoading: false))
    }

    func testSameOriginNavigationKeepsRunButInvalidatesSnapshotAndRefs() throws {
        let (owner, run) = try ready()
        let snapshot = try owner.begin(.snapshot, for: run, actualURL: page, isLoading: false)
        let next = URL(string: "https://example.com/next")!
        owner.navigationStarted(to: next)
        XCTAssertFalse(owner.mayPublish(snapshot, actualURL: next, isLoading: true))
        owner.finish(snapshot)
        XCTAssertThrowsError(try owner.begin(.snapshot, for: run, actualURL: next, isLoading: true))
        owner.documentSettled(at: next)
        XCTAssertEqual(owner.run, run)
        XCTAssertThrowsError(try owner.begin(.click, for: run, document: snapshot.documentID, actualURL: next, isLoading: false))
        let fresh = try owner.begin(.snapshot, for: run, actualURL: next, isLoading: false)
        XCTAssertTrue(owner.mayPublish(fresh, actualURL: next, isLoading: false))
    }

    func testClickReceiptCanSurviveSameOriginNavigationButNotCrossOrigin() throws {
        let (owner, run) = try ready()
        let click = try owner.begin(.click, for: run, actualURL: page, isLoading: false)
        let next = URL(string: "https://example.com/next")!
        owner.navigationStarted(to: next)
        XCTAssertTrue(owner.mayPublish(click, actualURL: next, isLoading: true))
        let other = URL(string: "https://example.org/next")!
        owner.navigationStarted(to: other)
        XCTAssertNil(owner.grant)
        XCTAssertFalse(owner.mayPublish(click, actualURL: other, isLoading: true))
        owner.documentSettled(at: other)
        XCTAssertThrowsError(try owner.beginRun())
    }

    func testActualURLAndLoadingFenceLaggingNativeState() throws {
        let (owner, run) = try ready()
        XCTAssertThrowsError(try owner.begin(.snapshot, for: run, actualURL: page, isLoading: true))
        XCTAssertThrowsError(try owner.begin(.snapshot, for: run, actualURL: URL(string: "https://example.org/app"), isLoading: false))
        XCTAssertThrowsError(try owner.begin(.snapshot, for: run, actualURL: nil, isLoading: false))
    }

    func testSameURLReloadInvalidatesOldDocument() throws {
        let (owner, run) = try ready()
        let oldID = try XCTUnwrap(owner.documentID)
        owner.navigationStarted(to: page)
        owner.documentSettled(at: page)
        XCTAssertNotEqual(owner.documentID, oldID)
        XCTAssertThrowsError(try owner.begin(.click, for: run, document: oldID, actualURL: page, isLoading: false))
    }

    func testCancellationAndLateSettlementCannotAffectNextRun() throws {
        let (owner, run) = try ready()
        let old = try owner.begin(.snapshot, for: run, actualURL: page, isLoading: false)
        owner.cancel(run)
        XCTAssertFalse(owner.mayPublish(old, actualURL: page, isLoading: false))
        XCTAssertThrowsError(try owner.beginRun())
        owner.finish(old)
        let next = try owner.beginRun()
        let current = try owner.begin(.snapshot, for: next, actualURL: page, isLoading: false)
        owner.finish(old)
        owner.cancel(run)
        XCTAssertEqual(owner.pending, current)
        XCTAssertTrue(owner.mayPublish(current, actualURL: page, isLoading: false))
    }

    func testClosedOwnerCannotBeRegrantedOrRevivedByLateDocument() throws {
        let (owner, run) = try ready()
        let op = try owner.begin(.snapshot, for: run, actualURL: page, isLoading: false)
        owner.close()
        owner.documentSettled(at: page)
        XCTAssertNil(owner.documentID)
        XCTAssertFalse(owner.mayPublish(op, actualURL: page, isLoading: false))
        owner.finish(op)
        XCTAssertThrowsError(try owner.allowCurrentSite())
    }

    func testOriginIncludesSchemeAndNondefaultPort() {
        XCTAssertEqual(NativeBrowserAuthority.origin(of: URL(string: "https://EXAMPLE.com:443/a")!), "https://example.com")
        XCTAssertEqual(NativeBrowserAuthority.origin(of: URL(string: "http://localhost:3000/a")!), "http://localhost:3000")
        XCTAssertNotEqual(NativeBrowserAuthority.origin(of: URL(string: "http://localhost:3000")!), NativeBrowserAuthority.origin(of: URL(string: "http://localhost:3001")!))
        XCTAssertNil(NativeBrowserAuthority.origin(of: URL(string: "file:///tmp/test")!))
        XCTAssertEqual(NativeBrowserAuthority.origin(of: URL(string: "http://[::1]:3000/a")!), "http://[::1]:3000")
    }

    func testIndependentSessionRejectsForeignRun() throws {
        let (first, run) = try ready()
        let (second, _) = try ready()
        XCTAssertNotEqual(first.sessionID, second.sessionID)
        XCTAssertThrowsError(try second.begin(.snapshot, for: run, actualURL: page, isLoading: false))
    }

    func testPublicationPermitRemainsRevocableAfterRendererTicketFinishes() throws {
        let (owner, run) = try ready()
        let op = try owner.begin(.snapshot, for: run, actualURL: page, isLoading: false)
        let permit = try owner.publicationPermit(for: op)
        owner.finish(op)
        XCTAssertTrue(permit.authorize())
        owner.revoke()
        XCTAssertFalse(permit.authorize())
    }

    func testSnapshotPublicationCannotSurviveNavigationButClickReceiptCan() throws {
        let (owner, run) = try ready()
        let snapshot = try owner.begin(.snapshot, for: run, actualURL: page, isLoading: false)
        let snapshotPermit = try owner.publicationPermit(for: snapshot)
        owner.finish(snapshot)
        let documentID = try XCTUnwrap(owner.documentID)
        let wait = try owner.begin(.wait, for: run, document: documentID, actualURL: page, isLoading: false)
        let waitPermit = try owner.publicationPermit(for: wait)
        owner.finish(wait)
        let click = try owner.begin(.click, for: run, actualURL: page, isLoading: false)
        let clickPermit = try owner.publicationPermit(for: click)
        owner.finish(click)
        owner.navigationStarted(to: URL(string: "https://example.com/next")!)
        XCTAssertFalse(snapshotPermit.authorize())
        XCTAssertFalse(waitPermit.authorize())
        XCTAssertTrue(clickPermit.authorize())
        owner.navigationStarted(to: URL(string: "https://example.org/")!)
        XCTAssertFalse(clickPermit.authorize())
    }
}
