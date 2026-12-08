import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class ProjectRepositoryIndexLivenessTests: XCTestCase {
    private enum BodyError: Error, Equatable { case expected }

    func testAdmittedValueAndBodyErrorArePreserved() throws {
        let leaf = ProjectRepositoryIndexLiveness()
        try leaf.validate()
        XCTAssertEqual(try leaf.withAdmission { 42 }, 42)
        XCTAssertThrowsError(try leaf.withAdmission { throw BodyError.expected }) {
            XCTAssertEqual($0 as? BodyError, .expected)
        }
        // An ordinary body error does not silently revoke or consume liveness.
        XCTAssertEqual(try leaf.withAdmission { "still live" }, "still live")
    }

    func testInvalidationIsPermanentAndNeverInvokesBody() {
        let leaf = ProjectRepositoryIndexLiveness()
        leaf.invalidateAndWait(); leaf.invalidateAndWait()
        assertStale { try leaf.validate() }
        var invoked = false
        assertStale { try leaf.withAdmission { invoked = true } }
        XCTAssertFalse(invoked)
    }

    func testInvalidationJoinsHeldAdmission() {
        let leaf = ProjectRepositoryIndexLiveness()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let requested = DispatchSemaphore(value: 0), returned = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let bodyFinished = expectation(description: "original admitted body finishes")
        DispatchQueue.global().async {
            do {
                try leaf.withAdmission {
                    entered.signal()
                    XCTAssertEqual(release.wait(timeout: .now() + 3), .success)
                }
            } catch { XCTFail("Already admitted body failed: \(error)") }
            bodyFinished.fulfill()
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        let invalidationFinished = expectation(description: "invalidation joins body")
        DispatchQueue.global().async {
            requested.signal(); leaf.invalidateAndWait()
            returned.signal(); invalidationFinished.fulfill()
        }
        XCTAssertEqual(requested.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(returned.wait(timeout: .now() + 0.05), .timedOut)
        release.signal()
        wait(for: [bodyFinished, invalidationFinished], timeout: 3)
        assertStale { try leaf.validate() }
    }

    func testInvalidationRequestRejectsNewAdmissionBeforeFinalInvalidationLock() {
        let requestSet = DispatchSemaphore(value: 0), finishInvalidation = DispatchSemaphore(value: 0)
        defer { finishInvalidation.signal() }
        let leaf = ProjectRepositoryIndexLiveness(invalidationCheckpointForTesting: {
            requestSet.signal()
            XCTAssertEqual(finishInvalidation.wait(timeout: .now() + 3), .success)
        })
        let done = expectation(description: "invalidation finished")
        DispatchQueue.global().async { leaf.invalidateAndWait(); done.fulfill() }
        XCTAssertEqual(requestSet.wait(timeout: .now() + 2), .success)
        // The invalidator is outside the lifecycle lock and valid is still true;
        // only the irreversible requested flag can reject these new admissions.
        var called = false
        assertStale { try leaf.validate() }
        assertStale { try leaf.withAdmission { called = true } }
        XCTAssertFalse(called)
        finishInvalidation.signal()
        wait(for: [done], timeout: 3)
    }

    @MainActor
    func testScopeRevocationClosesSameAuthorizationLeafBeforeCallback() async throws {
        let fixture = try await ScopeFixture.open()
        let scope = try fixture.scope(), authorization = try scope.authorizeOperation(), copy = authorization
        XCTAssertTrue(copy.actionLiveness === authorization.actionLiveness)
        try authorization.actionLiveness.validate()
        var callbackCount = 0
        XCTAssertTrue(scope.onRevocation {
            callbackCount += 1
            XCTAssertTrue(scope.isRevoked)
            self.assertStale { try authorization.actionLiveness.validate() }
            var called = false
            self.assertStale { try copy.actionLiveness.withAdmission { called = true } }
            XCTAssertFalse(called)
        })
        scope.revoke(); scope.revoke()
        XCTAssertEqual(callbackCount, 1)
        do { try await authorization.validateOwner(); XCTFail("Revoked scope validated") } catch {}
        await fixture.store.close()
    }

    @MainActor
    func testDroppedScopeClosesRetainedLeafWithoutNativeCallback() async throws {
        let fixture = try await ScopeFixture.open()
        var scope: ProjectRepositoryIndexActionScope? = try fixture.scope()
        let authorization = try XCTUnwrap(scope).authorizeOperation()
        weak var original = scope
        var callbackCount = 0
        XCTAssertTrue(try XCTUnwrap(scope).onRevocation { callbackCount += 1 })
        scope = nil
        XCTAssertNil(original)
        XCTAssertEqual(callbackCount, 0, "deinit must not invoke an actor/native callback")
        assertStale { try authorization.actionLiveness.validate() }
        var called = false
        assertStale { try authorization.actionLiveness.withAdmission { called = true } }
        XCTAssertFalse(called)
        do { try await authorization.validateOwner(); XCTFail("Missing scope validated") } catch {}
        await fixture.store.close()
    }

    @MainActor
    func testObservedStaleAnchorAndWindowHoldCloseAuthorizationLeaf() async throws {
        for holdWindow in [false, true] {
            let fixture = try await ScopeFixture.open()
            var current = true
            let scope = try fixture.scope { current }
            let authorization = try scope.authorizeOperation()
            if holdWindow { fixture.store.agentMutationHold = true }
            else { current = false; XCTAssertFalse(scope.isCurrent) }
            assertStale { try authorization.actionLiveness.validate() }
            current = true; fixture.store.agentMutationHold = false
            XCTAssertFalse(scope.isCurrent)
            assertStale { try authorization.actionLiveness.withAdmission {} }
            await fixture.store.close()
        }
    }

    private func assertStale<T>(file: StaticString = #filePath, line: UInt = #line,
                                _ body: () throws -> T) {
        XCTAssertThrowsError(try body(), file: file, line: line) { error in
            guard case ProjectFileWriteOperationError.staleOperation = error else {
                return XCTFail("Expected underlying staleOperation; got \(error)", file: file, line: line)
            }
        }
    }

    /// Metadata-only native window harness. It never opens a URL or descriptor,
    /// starts an OS scope, or claims physical Git/write acceptance.
    @MainActor
    private struct ScopeFixture {
        let paneID = UUID()
        let store: ProjectWindowStore
        init() {
            store = ProjectWindowStore(access: Access(), reader: EmptyReader(), budget: ProjectResourceBudget())
        }
        static func open() async throws -> Self {
            let fixture = Self()
            await fixture.store.syncPanes([fixture.paneID])
            let request = try XCTUnwrap(fixture.store.chooseFolder())
            fixture.store.pickerCompleted(.success([URL(fileURLWithPath: "/synthetic-index-liveness")]), request: request)
            fixture.store.confirmConsent()
            await fixture.store.waitForOpening()
            XCTAssertEqual(fixture.store.phase, .idle)
            return fixture
        }
        func scope(_ predicate: @escaping @MainActor @Sendable () -> Bool = { true }) throws -> ProjectRepositoryIndexActionScope {
            let intent = try NativeGitIndexMutationIntent(action: .stage, rawPath: Data("file".utf8),
                statusOperationID: UUID(), statusGeneration: UUID(), sessionID: UUID())
            return try XCTUnwrap(.request(in: store, paneID: paneID, intent: intent, anchorIsCurrent: predicate))
        }
    }
    private actor Access: ProjectAccessServing {
        let profileID = LocalProfileID()
        func loadProfile() -> LocalProfileID { profileID }
        func rememberedGrants() -> [ProjectGrantRecord] { [] }
        func prepareSelection(pickerURL: URL, windowID: UUID, requestID: UUID,
                              persistence: ProjectGrantPersistence) throws -> ProjectSelectionContext {
            ProjectSelectionContext(requestID: requestID, windowID: windowID, profileID: profileID,
                grantID: ProjectGrantID(), grantRevision: 1, rootIdentity: try ProjectFileIdentity(bytes: Data([1])),
                displayName: "fixture", persistence: persistence)
        }
        func publishSelection(_ selection: ProjectSelectionContext) -> ProjectSelectionContext { selection }
        func acknowledgeSelection(_ selection: ProjectSelectionContext) {}
        func cancelSelection(requestID: UUID, windowID: UUID) {}
        func childLease(grantID: ProjectGrantID, windowID: UUID) throws -> any ProjectReaderRootLease {
            throw ProjectAccessError.grantUnavailable // Tree state is irrelevant to this scope/leaf test.
        }
        func closeWindow(_ windowID: UUID) {}
        func forget(_ prior: ProjectGrantRecord) {}
    }
    private actor EmptyReader: ProjectDirectoryReading {
        func start(root: any ProjectReaderRootLease, binding: ProjectCursorBinding) async throws -> DirectoryPage {
            await root.close()
            return try DirectoryPage(binding: binding, entries: [], nextCursor: nil, completeness: .complete)
        }
        func next(_ cursor: DirectoryCursor, expecting: ProjectCursorBinding) throws -> DirectoryPage { throw ProjectAccessError.staleSelection }
        func close(_ cursor: DirectoryCursor) {}
        func cancel(windowID: UUID, paneID: UUID) {}
        func quiesce(windowID: UUID, paneID: UUID) {}
        func shutdown() {}
    }
}
