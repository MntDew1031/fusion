import Darwin
import Foundation
import AppKit
import FusionCore
import FusionLanguageServiceProtocol
import XCTest
@testable import FusionMac

final class ProjectAccessServiceTests: XCTestCase {
    func testSessionOnlySelectionAndColdLoadHaveNoDiskTraceOrBookmarkResolution() async throws {
        let harness = try AccessHarness(); defer { try? harness.fixture.remove() }
        let window = UUID(), request = UUID()
        _ = try await harness.service.loadProfile()
        let selection = try await harness.service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: request)
        XCTAssertEqual(selection.persistence, .sessionOnly)
        XCTAssertEqual(selection.capturedRootDisplayPath, ProjectDisplayPath.capture(harness.folder))
        let before = await harness.service.selectedGrant(windowID: window)
        XCTAssertNil(before)
        _ = try await harness.service.publishSelection(selection)
        try await harness.service.acknowledgeSelection(selection)
        let child = try await harness.service.childLease(grantID: selection.grantID, windowID: window)
        try await child.validate()
        await child.close(); try await harness.service.closeWindow(window)
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.metadata.path))
        XCTAssertEqual(harness.bookmarks.snapshot(), .init(starts: 1, stops: 1, creates: 0, resolves: 0))
        XCTAssertEqual(harness.budget.snapshot().count(.rootScope), 0)
        XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
    }

    func testRememberedColdRecordsRequireReselectionAndCannotMintLease() async throws {
        let harness = try AccessHarness(); defer { try? harness.fixture.remove() }
        let source = harness.folder.appendingPathComponent("user-file.txt")
        let originalBytes = Data("Selected folder data stays here".utf8)
        try originalBytes.write(to: source)
        let window = UUID()
        let selection = try await harness.service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: UUID(), persistence: .remembered)
        _ = try await harness.service.publishSelection(selection)
        try await harness.service.acknowledgeSelection(selection)
        try await harness.service.closeWindow(window)
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.metadata.appendingPathComponent("grants.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.folder.appendingPathComponent("grants.json").path))
        XCTAssertEqual(try Data(contentsOf: source), originalBytes)
        let coldBookmarks = AccessBookmarks()
        let cold = ProjectAccessService(
            storage: harness.storage, bookmarks: coldBookmarks, opener: AccessRootOpener(),
            budget: harness.budget, profileID: selection.profileID
        )
        let profile = try await cold.loadProfile(), records = try await cold.rememberedGrants()
        XCTAssertEqual(profile, selection.profileID); XCTAssertEqual(records.count, 1); XCTAssertEqual(records[0].initialState, .needsReselection)
        do { _ = try await cold.childLease(grantID: selection.grantID, windowID: UUID()); XCTFail("Cold record granted access") } catch {}
        do { _ = try await cold.attach(grantID: selection.grantID, to: UUID()); XCTFail("Cold record silently reopened") } catch {}
        XCTAssertEqual(coldBookmarks.snapshot(), .init(starts: 0, stops: 0, creates: 0, resolves: 0))
        XCTAssertEqual(try Data(contentsOf: source), originalBytes)
    }

    func testTwoWindowsShareOneScopeAndRevokedChildrenHoldDescriptorUntilTheyFinish() async throws {
        let harness = try AccessHarness(); defer { try? harness.fixture.remove() }
        let first = UUID(), second = UUID()
        let selection = try await harness.service.prepareSelection(pickerURL: harness.folder, windowID: first, requestID: UUID())
        _ = try await harness.service.publishSelection(selection)
        try await harness.service.acknowledgeSelection(selection)
        _ = try await harness.service.attach(grantID: selection.grantID, to: second)
        let child = try await harness.service.childLease(grantID: selection.grantID, windowID: first)
        let other = try await harness.service.childLease(grantID: selection.grantID, windowID: second)
        XCTAssertEqual(harness.bookmarks.snapshot().starts, 1)
        XCTAssertEqual(harness.budget.snapshot().count(.rootScope), 1)
        try await harness.service.closeWindow(first)
        do { try await child.validate(); XCTFail("Closed window child stayed valid") } catch {}
        try await other.validate()
        try await harness.service.closeWindow(second)
        XCTAssertEqual(harness.bookmarks.snapshot().stops, 0)
        XCTAssertGreaterThanOrEqual(fcntl(child.descriptor, F_GETFD), 0, "A held kernel worker still owns its descriptor")
        await child.close(); await child.close()
        XCTAssertEqual(harness.bookmarks.snapshot().stops, 0)
        await other.close(); await other.close()
        XCTAssertEqual(harness.bookmarks.snapshot().stops, 1)
        XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
    }

    func testCandidateFailureAndOldCancellationPreservePublishedWindowSelection() async throws {
        let harness = try AccessHarness(); defer { try? harness.fixture.remove() }
        let window = UUID(), oldRequest = UUID()
        let old = try await harness.service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: oldRequest)
        _ = try await harness.service.publishSelection(old)
        try await harness.service.acknowledgeSelection(old)
        harness.bookmarks.setDenyStart(true)
        do { _ = try await harness.service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: UUID()); XCTFail("Denied start accepted") }
        catch { XCTAssertEqual(error as? ProjectError, .permissionLost) }
        harness.bookmarks.setDenyStart(false)
        let candidate = try await harness.service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: UUID())
        try await harness.service.cancelSelection(requestID: oldRequest, windowID: window)
        let selected = await harness.service.selectedGrant(windowID: window)
        XCTAssertEqual(selected, old)
        _ = try await harness.service.publishSelection(candidate)
        try await harness.service.acknowledgeSelection(candidate)
        try await harness.service.cancelSelection(requestID: candidate.requestID, windowID: window)
        let current = await harness.service.selectedGrant(windowID: window)
        XCTAssertEqual(current, candidate)
        try await harness.service.closeWindow(window)
        XCTAssertEqual(harness.bookmarks.snapshot().starts, 3); XCTAssertEqual(harness.bookmarks.snapshot().stops, 2)
        XCTAssertEqual(harness.budget.snapshot().count(.rootScope), 0)
    }

    func testFirstProfileConflictDoesNotRebindOrCloseExistingSessionRoot() async throws {
        let harness = try AccessHarness(); defer { try? harness.fixture.remove() }
        let window = UUID()
        let old = try await harness.service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: UUID())
        _ = try await harness.service.publishSelection(old)
        try await harness.service.acknowledgeSelection(old)
        let foreign = try ProjectGrantRecord(ownerID: LocalProfileID(), revision: 1, bookmark: Data([9]), displayName: "other",
            createdAt: Date(), updatedAt: Date())
        _ = try await harness.storage.replace(foreign, expecting: nil)
        do { _ = try await harness.service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: UUID(), persistence: .remembered); XCTFail("Owner rebound") }
        catch { XCTAssertEqual(error as? ProjectError, .profileConflict) }
        let selected = await harness.service.selectedGrant(windowID: window)
        XCTAssertEqual(selected, old)
        let child = try await harness.service.childLease(grantID: old.grantID, windowID: window)
        try await child.validate(); await child.close()
        let disk = try await harness.storage.load()
        XCTAssertEqual(disk?.grants, [foreign])
        try await harness.service.closeWindow(window)
        let recoveryID = UUID()
        try await harness.service.beginProfileRecovery(recoveryID: recoveryID)
        _ = try await harness.service.drainProfileRecovery(recoveryID: recoveryID)
        do {
            _ = try await harness.service.reloadProfileAfterClosingRoots(recoveryID: recoveryID)
            XCTFail("Recovery rebound project access to a foreign owner")
        } catch { XCTAssertEqual(error as? ProjectError, .profileConflict) }
        let preserved = try await harness.storage.load()
        XCTAssertEqual(preserved?.profileID, foreign.ownerID)
        XCTAssertEqual(harness.budget.snapshot().count(.rootScope), 0)
    }

    func testCancelledReadyRememberedCandidateRollsBackOnlyItsExactRecord() async throws {
        let harness = try AccessHarness(); defer { try? harness.fixture.remove() }
        let window = UUID()
        let candidate = try await harness.service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: UUID(), persistence: .remembered)
        let priorDocument = try await harness.storage.load(), prior = try XCTUnwrap(priorDocument?.grants.first)
        let newer = try ProjectGrantRecord(id: prior.id, ownerID: prior.ownerID, revision: 2, bookmark: Data([8]), displayName: prior.displayName,
            createdAt: prior.createdAt, updatedAt: prior.updatedAt)
        _ = try await harness.storage.replace(newer, expecting: prior)
        do { try await harness.service.cancelSelection(requestID: candidate.requestID, windowID: window); XCTFail("Newer remembered record needs explicit Forget recovery") }
        catch { XCTAssertEqual(error as? ProjectAccessError, .cleanupFailed) }
        let disk = try await harness.storage.load(), selected = await harness.service.selectedGrant(windowID: window)
        XCTAssertEqual(disk?.grants, [newer]); XCTAssertNil(selected)
        do { _ = try await harness.service.publishSelection(candidate); XCTFail("Cancelled candidate published") } catch {}
        XCTAssertEqual(harness.bookmarks.snapshot().stops, 1)
        XCTAssertEqual(harness.budget.snapshot().count(.rootScope), 0)
    }

    func testExternalForgetInvalidatesNewLeasesAndPagesButRetainsInFlightFD() async throws {
        let harness = try AccessHarness(); defer { try? harness.fixture.remove() }
        let window = UUID()
        let selected = try await harness.service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: UUID(), persistence: .remembered)
        _ = try await harness.service.publishSelection(selected)
        try await harness.service.acknowledgeSelection(selected)
        let child = try await harness.service.childLease(grantID: selected.grantID, windowID: window)
        let document = try await harness.storage.load(), record = try XCTUnwrap(document?.grants.first)
        _ = try await harness.storage.remove(record)
        do { try await child.validate(); XCTFail("Forgotten grant validated page") } catch {}
        do { _ = try await harness.service.childLease(grantID: selected.grantID, windowID: window); XCTFail("Forgotten grant minted lease") } catch {}
        XCTAssertGreaterThanOrEqual(fcntl(child.descriptor, F_GETFD), 0)
        XCTAssertEqual(harness.bookmarks.snapshot().stops, 0)
        await child.close()
        XCTAssertEqual(harness.bookmarks.snapshot().stops, 1); XCTAssertEqual(harness.budget.snapshot().count(.rootScope), 0)
    }

    func testRootScopeLimitCountsUnpublishedCandidatesAndReleasesOnCancel() async throws {
        let harness = try AccessHarness(); defer { try? harness.fixture.remove() }
        var candidates: [ProjectSelectionContext] = []
        for _ in 0..<32 {
            candidates.append(try await harness.service.prepareSelection(pickerURL: harness.folder, windowID: UUID(), requestID: UUID()))
        }
        do { _ = try await harness.service.prepareSelection(pickerURL: harness.folder, windowID: UUID(), requestID: UUID()); XCTFail("Root capacity bypassed") }
        catch { XCTAssertEqual(error as? ProjectResourceBudget.Failure, .capacity(.rootScope, .process)) }
        XCTAssertEqual(harness.bookmarks.snapshot().starts, 32)
        for candidate in candidates { try await harness.service.cancelSelection(requestID: candidate.requestID, windowID: candidate.windowID) }
        XCTAssertEqual(harness.bookmarks.snapshot().stops, 32)
        XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
    }

    func testCancelBetweenPublicationAndAcknowledgementRestoresOldRootAndExactDiskState() async throws {
        let harness = try AccessHarness(); defer { try? harness.fixture.remove() }
        let window = UUID()
        let old = try await harness.service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: UUID())
        _ = try await harness.service.publishSelection(old)
        try await harness.service.acknowledgeSelection(old)
        let candidate = try await harness.service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: UUID(), persistence: .remembered)
        _ = try await harness.service.publishSelection(candidate)
        XCTAssertEqual(harness.bookmarks.snapshot().stops, 0, "Old root remains owned until UI acknowledgement")
        try await harness.service.cancelSelection(requestID: candidate.requestID, windowID: window)
        let current = await harness.service.selectedGrant(windowID: window), document = try await harness.storage.load()
        XCTAssertEqual(current, old); XCTAssertEqual(document?.grants, [])
        let oldChild = try await harness.service.childLease(grantID: old.grantID, windowID: window)
        try await oldChild.validate(); await oldChild.close()
        do { try await harness.service.acknowledgeSelection(candidate); XCTFail("Cancelled publication acknowledged") } catch {}
        try await harness.service.closeWindow(window)
        XCTAssertEqual(harness.bookmarks.snapshot().stops, 2)
    }

    func testWindowCloseDuringUnacknowledgedPublicationDoesNotRestoreOldRoot() async throws {
        let harness = try AccessHarness(); defer { try? harness.fixture.remove() }
        let window = UUID()
        let old = try await harness.service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: UUID())
        _ = try await harness.service.publishSelection(old); try await harness.service.acknowledgeSelection(old)
        let candidate = try await harness.service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: UUID(), persistence: .remembered)
        _ = try await harness.service.publishSelection(candidate)
        try await harness.service.closeWindow(window)
        let current = await harness.service.selectedGrant(windowID: window), document = try await harness.storage.load()
        XCTAssertNil(current); XCTAssertEqual(document?.grants, [])
        XCTAssertEqual(harness.bookmarks.snapshot().stops, 2)
        XCTAssertEqual(harness.budget.snapshot().count(.rootScope), 0)
    }

    func testRootPathReplacementInvalidatesPinnedDescriptorWithoutOpeningFileContents() async throws {
        let harness = try AccessHarness(); defer { try? harness.fixture.remove() }
        let window = UUID()
        let selection = try await harness.service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: UUID())
        _ = try await harness.service.publishSelection(selection); try await harness.service.acknowledgeSelection(selection)
        let child = try await harness.service.childLease(grantID: selection.grantID, windowID: window)
        let moved = harness.fixture.root.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: harness.folder, to: moved)
        try FileManager.default.createDirectory(at: harness.folder, withIntermediateDirectories: false)
        do { try await child.validate(); XCTFail("Replacement path inherited live descriptor authority") }
        catch { XCTAssertEqual(error as? ProjectError, .rootContinuityUnproven) }
        XCTAssertGreaterThanOrEqual(fcntl(child.descriptor, F_GETFD), 0)
        await child.close()
        XCTAssertEqual(harness.bookmarks.snapshot().stops, 1)
        XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
    }

    func testCancellationAfterCommitBeforePreparationReturnsRollsBackWithoutClosingOldRoot() async throws {
        let harness = try AccessHarness(); defer { try? harness.fixture.remove() }
        let gated = AccessGateStorage(harness.storage)
        let service = ProjectAccessService(storage: gated, bookmarks: harness.bookmarks,
            opener: AccessRootOpener(), budget: harness.budget, profileID: harness.profileID)
        let window = UUID(), request = UUID()
        let old = try await service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: UUID())
        _ = try await service.publishSelection(old); try await service.acknowledgeSelection(old)
        await gated.pauseNextReplace()
        let preparing = Task { try await service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: request, persistence: .remembered) }
        defer { Task { await gated.resume() } }
        try await waitForPause(gated)
        try await service.cancelSelection(requestID: request, windowID: window)
        preparing.cancel()
        do { _ = try await service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: UUID()); XCTFail("Second picker bypassed unresolved commit") }
        catch { XCTAssertEqual(error as? ProjectAccessError, .selectionInProgress) }
        XCTAssertEqual(harness.budget.snapshot().count(.rootScope), 2)
        await gated.resume()
        do { _ = try await preparing.value; XCTFail("Cancelled prepare published") }
        catch { XCTAssertTrue(error is CancellationError || error as? ProjectError == .cancelled) }
        let selected = await service.selectedGrant(windowID: window), document = try await harness.storage.load()
        XCTAssertEqual(selected, old); XCTAssertEqual(document?.grants, [])
        XCTAssertEqual(harness.bookmarks.snapshot().stops, 1)
        try await service.closeWindow(window)
        XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
    }

    func testCloseWindowWhileAttachAwaitsMetadataCannotResurrectWindow() async throws {
        let harness = try AccessHarness(); defer { try? harness.fixture.remove() }
        let gated = AccessGateStorage(harness.storage)
        let service = ProjectAccessService(storage: gated, bookmarks: harness.bookmarks,
            opener: AccessRootOpener(), budget: harness.budget, profileID: harness.profileID)
        let first = UUID(), second = UUID()
        let selected = try await service.prepareSelection(pickerURL: harness.folder, windowID: first, requestID: UUID(), persistence: .remembered)
        _ = try await service.publishSelection(selected); try await service.acknowledgeSelection(selected)
        await gated.pauseNextLoad()
        let attaching = Task { try await service.attach(grantID: selected.grantID, to: second) }
        defer { Task { await gated.resume() } }
        try await waitForPause(gated)
        try await service.closeWindow(second)
        await gated.resume()
        do { _ = try await attaching.value; XCTFail("Closed window resurrected by late attach") } catch {}
        let absent = await service.selectedGrant(windowID: second)
        XCTAssertNil(absent)
        let child = try await service.childLease(grantID: selected.grantID, windowID: first)
        try await child.validate(); await child.close(); try await service.closeWindow(first)
        XCTAssertEqual(harness.bookmarks.snapshot().stops, 1)
    }

    func testCleanupFailureReportsRememberedAccessStillPresentAndBalancesCandidateScope() async throws {
        let harness = try AccessHarness(); defer { try? harness.fixture.remove() }
        let failing = AccessGateStorage(harness.storage)
        let service = ProjectAccessService(storage: failing, bookmarks: harness.bookmarks,
            opener: AccessRootOpener(), budget: harness.budget, profileID: harness.profileID)
        let selection = try await service.prepareSelection(pickerURL: harness.folder, windowID: UUID(), requestID: UUID(), persistence: .remembered)
        await failing.failRemovals()
        do { try await service.cancelSelection(requestID: selection.requestID, windowID: selection.windowID); XCTFail("Cleanup failure hidden") }
        catch { XCTAssertEqual(error as? ProjectAccessError, .cleanupFailed) }
        let document = try await harness.storage.load()
        XCTAssertEqual(document?.grants.first?.id, selection.grantID)
        XCTAssertEqual(harness.bookmarks.snapshot().stops, 1)
        XCTAssertEqual(harness.budget.snapshot().count(.rootScope), 0)
    }

    func testTransientDescriptorCapacityCanRetryWithoutRevokingPublishedRoot() async throws {
        let harness = try AccessHarness(); defer { try? harness.fixture.remove() }
        let window = UUID()
        let selection = try await harness.service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: UUID())
        _ = try await harness.service.publishSelection(selection); try await harness.service.acknowledgeSelection(selection)
        let held = try harness.budget.reserve([.init(.fileDescriptor, 95)])
        do { _ = try await harness.service.childLease(grantID: selection.grantID, windowID: window); XCTFail("Descriptor limit bypassed") }
        catch { XCTAssertEqual(error as? ProjectResourceBudget.Failure, .capacity(.fileDescriptor, .process)) }
        held.release()
        let child = try await harness.service.childLease(grantID: selection.grantID, windowID: window)
        try await child.validate(); await child.close(); try await harness.service.closeWindow(window)
        XCTAssertEqual(harness.bookmarks.snapshot().stops, 1)
        XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
    }

    func testBookmarkCreationFailureNeverSilentlyDowngradesOrReplacesOldSelection() async throws {
        let harness = try AccessHarness(); defer { try? harness.fixture.remove() }
        let window = UUID()
        let old = try await harness.service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: UUID())
        _ = try await harness.service.publishSelection(old); try await harness.service.acknowledgeSelection(old)
        harness.bookmarks.setDenyCreate(true)
        do { _ = try await harness.service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: UUID(), persistence: .remembered); XCTFail("Requested remember silently downgraded") }
        catch { XCTAssertEqual(error as? ProjectError, .permissionLost) }
        let selected = await harness.service.selectedGrant(windowID: window)
        XCTAssertEqual(selected, old)
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.metadata.path))
        XCTAssertEqual(harness.bookmarks.snapshot().stops, 1)
        try await harness.service.closeWindow(window)
        XCTAssertEqual(harness.budget.snapshot().count(.rootScope), 0)
    }

    func testProductionRootOpenerUsesOnlyDirectoryDescriptorsAndRejectsSymlinksAndCloudClass() throws {
        let harness = try AccessHarness(); defer { try? harness.fixture.remove() }
        let opener = ProjectSelectedRootOpener()
        let metadata = try harness.folder.resourceValues(forKeys: [.volumeIsLocalKey, .isUbiquitousItemKey])
        XCTAssertEqual(metadata.volumeIsLocal, true)
        // Reproduced nil here on macOS 26.5; either nil or explicit false is valid
        // on other hosts. A missing key is checked through the actual documented API.
        XCTAssertNotEqual(metadata.isUbiquitousItem, true)
        XCTAssertFalse(FileManager.default.isUbiquitousItem(at: harness.folder))
        let opened = try opener.open(harness.folder, budget: harness.budget)
        try opener.validate(harness.folder, opened: opened, budget: harness.budget)
        XCTAssertTrue(opened.identity.isDirectory)
        opened.close()
        let link = harness.fixture.root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: harness.folder)
        XCTAssertThrowsError(try opener.open(link, budget: harness.budget))
        let cloud = try harness.fixture.makeDirectory("CloudStorage")
        XCTAssertThrowsError(try opener.open(cloud, budget: harness.budget)) { XCTAssertEqual($0 as? ProjectError, .unsupportedVolume) }
        let file = harness.fixture.root.appendingPathComponent("ordinary-file")
        try Data().write(to: file)
        XCTAssertThrowsError(try opener.open(file, budget: harness.budget))
        XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
    }

    func testConcurrentCancellationJoinsOneRollbackAndKeepsRestoredOldRootAlive() async throws {
        let harness = try AccessHarness(); defer { try? harness.fixture.remove() }
        let gated = AccessGateStorage(harness.storage), cancellations = expectation(description: "both cancellations entered")
        cancellations.expectedFulfillmentCount = 2
        let service = ProjectAccessService(storage: gated, bookmarks: harness.bookmarks,
            opener: AccessRootOpener(), budget: harness.budget, profileID: harness.profileID,
            checkpoint: { _ in cancellations.fulfill() })
        let window = UUID()
        let old = try await service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: UUID())
        _ = try await service.publishSelection(old); try await service.acknowledgeSelection(old)
        let candidate = try await service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: UUID(), persistence: .remembered)
        _ = try await service.publishSelection(candidate)
        await gated.pauseNextRemove()
        let first = Task { try await service.cancelSelection(requestID: candidate.requestID, windowID: window) }
        defer { Task { await gated.resume() } }
        try await waitForPause(gated)
        let second = Task { try await service.cancelSelection(requestID: candidate.requestID, windowID: window) }
        await fulfillment(of: [cancellations], timeout: 2)
        await gated.resume()
        try await first.value; try await second.value
        let restored = await service.selectedGrant(windowID: window), removalCount = await gated.removeCount()
        XCTAssertEqual(restored, old); XCTAssertEqual(removalCount, 1)
        let child = try await service.childLease(grantID: old.grantID, windowID: window)
        try await child.validate(); await child.close(); try await service.closeWindow(window)
        XCTAssertEqual(harness.bookmarks.snapshot().stops, 2)
        XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
    }

    func testConcurrentPublicationCannotReplaceItsOwnPriorSelectionOrCloseAcknowledgedRoot() async throws {
        let harness = try AccessHarness(); defer { try? harness.fixture.remove() }
        let gated = AccessGateStorage(harness.storage)
        let service = ProjectAccessService(storage: gated, bookmarks: harness.bookmarks,
            opener: AccessRootOpener(), budget: harness.budget, profileID: harness.profileID)
        let window = UUID()
        let old = try await service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: UUID())
        _ = try await service.publishSelection(old); try await service.acknowledgeSelection(old)
        let candidate = try await service.prepareSelection(pickerURL: harness.folder, windowID: window, requestID: UUID(), persistence: .remembered)
        await gated.pauseNextLoad()
        let delayed = Task { try await service.publishSelection(candidate) }
        defer { Task { await gated.resume() } }
        try await waitForPause(gated)
        _ = try await service.publishSelection(candidate)
        await gated.resume()
        do { _ = try await delayed.value; XCTFail("Same candidate published twice") }
        catch { XCTAssertEqual(error as? ProjectAccessError, .staleSelection) }
        try await service.acknowledgeSelection(candidate)
        let child = try await service.childLease(grantID: candidate.grantID, windowID: window)
        try await child.validate(); await child.close(); try await service.closeWindow(window)
        XCTAssertEqual(harness.bookmarks.snapshot().stops, 2)
        XCTAssertEqual(harness.budget.snapshot().count(.fileDescriptor), 0)
    }

    private func waitForPause(_ gated: AccessGateStorage) async throws {
        for _ in 0..<200 {
            if await gated.isPaused() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw ProjectGrantStorageError.lockTimeout
    }
}

private actor AccessGateStorage: ProjectGrantStoring {
    let underlying: any ProjectGrantStoring
    private var holdReplace = false
    private var holdBeforeReplace = false
    private var holdLoad = false
    private var holdRemove = false
    private var removals = 0
    private var removalFailure = false
    private var removalFailureAttempt: Int?
    private var loadsUntilPause: Int?
    private var paused: CheckedContinuation<Void, Never>?
    init(_ underlying: any ProjectGrantStoring) { self.underlying = underlying }
    func pauseNextReplace() { holdReplace = true }
    func pauseBeforeNextReplace() { holdBeforeReplace = true }
    func pauseNextLoad() { holdLoad = true }
    func pauseLoad(afterAdditionalLoads count: Int) { loadsUntilPause = max(1, count) }
    func pauseNextRemove() { holdRemove = true }
    func removeCount() -> Int { removals }
    func failRemovals() { removalFailure = true }
    func failRemoval(atAttempt attempt: Int) { removalFailureAttempt = max(1, attempt) }
    func isPaused() -> Bool { paused != nil }
    func resume() { paused?.resume(); paused = nil }
    func load() async throws -> ProjectGrantDocument? {
        let result = try await underlying.load()
        if let remaining = loadsUntilPause {
            loadsUntilPause = remaining - 1
            if remaining == 1 {
                loadsUntilPause = nil
                await withCheckedContinuation { paused = $0 }
            }
        } else if holdLoad {
            holdLoad = false
            await withCheckedContinuation { paused = $0 }
        }
        return result
    }
    func replace(_ record: ProjectGrantRecord, expecting prior: ProjectGrantRecord?) async throws -> Bool {
        if holdBeforeReplace {
            holdBeforeReplace = false
            await withCheckedContinuation { paused = $0 }
        }
        let result = try await underlying.replace(record, expecting: prior)
        if holdReplace { holdReplace = false; await withCheckedContinuation { paused = $0 } }
        return result
    }
    func remove(_ prior: ProjectGrantRecord) async throws -> Bool {
        removals += 1
        if removalFailure || removalFailureAttempt == removals {
            throw ProjectGrantStorageError.unavailable
        }
        let result = try await underlying.remove(prior)
        if holdRemove { holdRemove = false; await withCheckedContinuation { paused = $0 } }
        return result
    }
}

private struct AccessHarness {
    let fixture: ProjectDirectoryFixture
    let folder: URL
    let metadata: URL
    let budget: ProjectResourceBudget
    let storage: ProjectGrantStorage
    let bookmarks: AccessBookmarks
    let profileID: LocalProfileID
    let service: ProjectAccessService
    init() throws {
        fixture = try ProjectDirectoryFixture(); folder = try fixture.makeDirectory("selected")
        metadata = fixture.root.appendingPathComponent("metadata"); budget = ProjectResourceBudget()
        storage = ProjectGrantStorage(rootURL: metadata, budget: budget); bookmarks = AccessBookmarks()
        profileID = LocalProfileID()
        service = ProjectAccessService(storage: storage, bookmarks: bookmarks,
            opener: AccessRootOpener(), budget: budget, profileID: profileID)
    }
}

private final class AccessBookmarks: SecurityScopedBookmarking, @unchecked Sendable {
    struct Counts: Equatable { var starts = 0; var stops = 0; var creates = 0; var resolves = 0; var usedMainThread = false }
    private let lock = NSLock()
    private var counts = Counts()
    private var stopHook: (@Sendable () -> Void)?
    func setStopHook(_ hook: (@Sendable () -> Void)?) { lock.lock(); defer { lock.unlock() }; stopHook = hook }
    private var resolution: ProjectBookmarkResolution?
    func setResolution(_ url: URL, stale: Bool = false) { lock.lock(); defer { lock.unlock() }; resolution = .init(url: url, isStale: stale) }
    private var denyStart = false
    private var denyCreate = false
    func snapshot() -> Counts { lock.lock(); defer { lock.unlock() }; return counts }
    func setDenyStart(_ denied: Bool) { lock.lock(); defer { lock.unlock() }; denyStart = denied }
    func setDenyCreate(_ denied: Bool) { lock.lock(); defer { lock.unlock() }; denyCreate = denied }
    func start(_ url: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }; counts.starts += 1; counts.usedMainThread = counts.usedMainThread || Thread.isMainThread; return !denyStart
    }
    func stop(_ url: URL) {
        lock.lock(); counts.stops += 1; counts.usedMainThread = counts.usedMainThread || Thread.isMainThread
        let hook = stopHook; lock.unlock()
        hook?()
    }
    func createReadWrite(_ url: URL) throws -> Data { try createReadOnly(url) }
    func createReadOnly(_ url: URL) throws -> Data {
        lock.lock(); defer { lock.unlock() }; counts.creates += 1; counts.usedMainThread = counts.usedMainThread || Thread.isMainThread
        if denyCreate { throw ProjectError.permissionLost }
        return Data([1])
    }
    func resolve(_ data: Data) throws -> ProjectBookmarkResolution {
        lock.lock(); defer { lock.unlock() }; counts.resolves += 1
        guard let resolution else { throw ProjectError.rootContinuityUnproven }; return resolution
    }
}

private struct AccessRootOpener: ProjectSelectedRootOpening {
    func open(_ pickerURL: URL, budget: ProjectResourceBudget) throws -> ProjectOpenedRoot {
        let reservation = try budget.reserve([.init(.fileDescriptor)])
        let descriptor = Darwin.open(pickerURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { reservation.release(); throw ProjectError.permissionLost }
        do { return try ProjectOpenedRoot(descriptor: descriptor, reservation: reservation) }
        catch { Darwin.close(descriptor); reservation.release(); throw error }
    }
}

extension ProjectAccessServiceTests {
    @MainActor
    func testProductionGitSessionReadsRefreshesAndReleasesActualProjectLease() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let git = try GitSandboxFixture(); defer { git.removeIfSettled() }
        let tool = try await git.locate()
        let setup = try await git.run(tool.executable,
            NativeGitReadSandbox.commonArguments(repository: h.folder) + ["init", "--quiet", "-b", "main", h.folder.path])
        XCTAssertTrue(git.isComplete(setup))
        let source = h.folder.appendingPathComponent("tracked.txt")
        try Data("index content\n".utf8).write(to: source)
        let add = try await git.run(tool.executable,
            NativeGitReadSandbox.commonArguments(repository: h.folder) + ["add", "--", "tracked.txt"])
        XCTAssertTrue(git.isComplete(add))
        try Data("working content\n".utf8).write(to: source)
        let indexURL = h.folder.appendingPathComponent(".git/index")
        let configURL = h.folder.appendingPathComponent(".git/config")
        let index = try Data(contentsOf: indexURL), config = try Data(contentsOf: configURL)
        let (projects, pane) = try await repositoryStore(h)
        let owner = WorkspaceGitStore()
        XCTAssertTrue(owner.read(paneID: pane) { projects.makeGitSession(paneID: pane) })
        let session = try XCTUnwrap(owner.sessions[pane])
        await session.waitForRead()
        XCTAssertEqual(session.phase, .ready, "\(String(describing: session.failure))")
        XCTAssertEqual(session.receipt?.selection, projects.selection)
        XCTAssertEqual(session.changes?.sections.map(\.id), [.staged, .unstaged])
        XCTAssertEqual(session.changes?.changedFileCount, 1)
        XCTAssertTrue(session.isSettled)
        let statusID = try XCTUnwrap(session.receipt?.operationID)
        for (group, expected) in [(NativeGitChangesPresentation.Group.staged, "+index content\n"),
                                  (.unstaged, "+working content\n")] {
            XCTAssertTrue(owner.selectPreview(paneID: pane,
                rowID: .init(group: group, path: Data("tracked.txt".utf8))))
            await session.waitForRead()
            let receipt = try XCTUnwrap(session.preview, "\(String(describing: session.previewFailure))")
            guard case .text(let text) = receipt.payload else { return XCTFail("Expected complete production preview") }
            XCTAssertNotNil(text.rawBytes.range(of: Data(expected.utf8)))
            XCTAssertEqual(receipt.selection, projects.selection)
            XCTAssertNotEqual(receipt.operationID, statusID)
            XCTAssertEqual(receipt.anchor.statusOperationID, statusID)
            XCTAssertTrue(session.isSettled)
            XCTAssertEqual(h.budget.snapshot().count(.activeContentRead), 0)
        }
        XCTAssertEqual(h.budget.snapshot().count(.activeContentRead), 0)
        XCTAssertEqual(h.bookmarks.snapshot().stops, 0, "Selected project still owns the root")
        let generation = session.generation
        try Data("new file\n".utf8).write(to: h.folder.appendingPathComponent("untracked.txt"))
        owner.refresh(paneID: pane)
        await session.waitForRead()
        XCTAssertEqual(session.phase, .ready, "\(String(describing: session.failure))")
        XCTAssertNotEqual(session.generation, generation)
        XCTAssertEqual(session.changes?.changedFileCount, 2)
        XCTAssertNil(session.previewSelection); XCTAssertNil(session.preview)
        XCTAssertTrue(owner.selectPreview(paneID: pane,
            rowID: .init(group: .untracked, path: Data("untracked.txt".utf8))))
        await session.waitForRead()
        let untracked = try XCTUnwrap(session.preview)
        guard case .text(let text) = untracked.payload else { return XCTFail("Expected native untracked content") }
        XCTAssertEqual(text.rawBytes, Data("new file\n".utf8))
        XCTAssertEqual(try Data(contentsOf: indexURL), index)
        XCTAssertEqual(try Data(contentsOf: configURL), config)
        XCTAssertEqual(try Data(contentsOf: source), Data("working content\n".utf8))
        await projects.close()
        XCTAssertNil(session.receipt)
        XCTAssertNil(session.preview)
        XCTAssertFalse(owner.canSelectPreview(paneID: pane))
        XCTAssertFalse(session.isCurrent)
        let drained = await owner.finishClosedWindow()
        XCTAssertTrue(drained)
        XCTAssertEqual(h.bookmarks.snapshot().stops, 1)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    @MainActor
    func testProductionGitPendingMintJoinsActualGlobalQuitAndReleasesProject() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let (projects, _) = try await repositoryStore(h)
        let workspace = WorkspaceStore()
        workspace.projects = projects
        workspace.nativeCloseIsProtected = { true }
        workspace.requestPreset(.chatCode)
        let pane = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .code }?.id)
        await projects.syncPanes([pane])
        let coordinator = NativeQuitCoordinator { _, reply in reply(.dontSave) }
        let registration = UUID()
        coordinator.register(id: registration, owner: workspace) { workspace.prepareForNativeQuit() }
        workspace.setTerminalQuitRegistration(registration, windowID: projects.windowID)
        XCTAssertTrue(workspace.canReadGitChanges(paneID: pane))
        workspace.readGitChanges(paneID: pane)
        let session = try XCTUnwrap(workspace.git.sessions[pane])
        XCTAssertFalse(session.isSettled, "The production factory task is retained before its first await")
        var reply: Bool?
        XCTAssertEqual(coordinator.requestTermination { reply = $0 }, .terminateLater)
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while reply == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(reply, true)
        XCTAssertTrue(session.isSettled)
        XCTAssertNil(session.receipt)
        XCTAssertFalse(workspace.isClosed, "Acceptance drains access; only actual termination closes the workspace")
        coordinator.applicationWillTerminate()
        XCTAssertTrue(workspace.isClosed)
        let cleanup = workspace.finishNativeClose()
        _ = await cleanup?.value
        XCTAssertEqual(h.bookmarks.snapshot().stops, 1)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    @MainActor
    func testActualGlobalQuitWaitsForExecutingGitAndRealReadLease() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let git = try GitSandboxFixture(); defer { git.removeIfSettled() }
        let tool = try await git.locate()
        let setup = try await git.run(tool.executable,
            NativeGitReadSandbox.commonArguments(repository: h.folder) + ["init", "--quiet", "-b", "main", h.folder.path])
        XCTAssertTrue(git.isComplete(setup))
        let (projects, _) = try await repositoryStore(h)
        let workspace = WorkspaceStore()
        workspace.projects = projects; workspace.nativeCloseIsProtected = { true }
        workspace.requestPreset(.chatCode)
        let pane = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .code }?.id)
        await projects.syncPanes([pane])
        let entered = expectation(description: "Real Git operation reached owned repository work")
        let gate = DispatchSemaphore(value: 0); defer { gate.signal() }
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: projects, paneID: pane))
        let session = try XCTUnwrap(NativeGitSession(scope: scope) { authorization, id, generation, deadline in
            let lease = try await h.service.repositoryReadLease(authorization: authorization)
            return NativeGitReadOperation(lease: lease, operationID: id, generation: generation,
                deadline: deadline, budget: h.budget, hooksForTesting: .init(checkpoint: { phase in
                    if phase == .controls {
                        entered.fulfill()
                        if gate.wait(timeout: .now() + 7) != .success { XCTFail("Executing Git gate expired") }
                    }
                }))
        })
        XCTAssertTrue(workspace.git.read(paneID: pane) { session })
        await fulfillment(of: [entered], timeout: 5)
        XCTAssertEqual(h.budget.snapshot().count(.activeContentRead), 1)
        let coordinator = NativeQuitCoordinator { _, reply in reply(.dontSave) }
        coordinator.register(id: UUID(), owner: workspace) { workspace.prepareForNativeQuit() }
        var reply: Bool?
        XCTAssertEqual(coordinator.requestTermination { reply = $0 }, .terminateLater)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(reply, "Quit cannot release an executing native read")
        XCTAssertFalse(session.isSettled)
        XCTAssertFalse(session.isCurrent)
        XCTAssertNil(session.receipt)
        XCTAssertEqual(h.bookmarks.snapshot().stops, 0)
        XCTAssertFalse(workspace.isClosed)
        gate.signal()
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while reply == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(reply, true)
        XCTAssertTrue(session.isSettled)
        XCTAssertFalse(workspace.isClosed)
        coordinator.applicationWillTerminate()
        let cleanup = workspace.finishNativeClose()
        _ = await cleanup?.value
        XCTAssertTrue(workspace.isClosed)
        XCTAssertEqual(h.bookmarks.snapshot().stops, 1)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    @MainActor
    func testRepositoryReadLeaseIsSingleUseAndRetainsRevokedDescriptorUntilDrain() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let (store, pane) = try await repositoryStore(h)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: store, paneID: pane))
        let authorization = try scope.authorizeOperation()
        let lease = try await h.service.repositoryReadLease(authorization: authorization)
        do { try await lease.validate(); XCTFail("Unclaimed lease validated") } catch {}
        try await lease.claim(); try await lease.validate()
        do { try await lease.claim(); XCTFail("Duplicate claim accepted") } catch {}
        do { _ = try await h.service.repositoryReadLease(authorization: authorization); XCTFail("Duplicate mint accepted") } catch {}
        XCTAssertEqual(lease.selection, store.selection)
        await store.close()
        do { try await lease.validate(); XCTFail("Closed window retained read authority") } catch {}
        XCTAssertGreaterThanOrEqual(fcntl(lease.descriptor, F_GETFD), 0)
        XCTAssertEqual(h.bookmarks.snapshot().stops, 0)
        await lease.closeAfterDrain(); await lease.closeAfterDrain()
        XCTAssertEqual(h.bookmarks.snapshot().stops, 1)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    @MainActor
    func testConcurrentRepositoryCloseCallersJoinPhysicalScopeRelease() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let (store, pane) = try await repositoryStore(h)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: store, paneID: pane))
        let lease = try await h.service.repositoryReadLease(authorization: scope.authorizeOperation())
        try await lease.claim()
        await store.close()
        let entered = expectation(description: "Physical security scope stop entered")
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal(); h.bookmarks.setStopHook(nil) }
        h.bookmarks.setStopHook {
            entered.fulfill()
            if gate.wait(timeout: .now() + 3) != .success { XCTFail("Held close was not released") }
        }
        let first = Task { await lease.closeAfterDrain() }
        await fulfillment(of: [entered], timeout: 1)
        let secondEntered = expectation(description: "Second close caller started")
        let returnedBeforeRelease = expectation(description: "Close must not finish while physical release is held")
        returnedBeforeRelease.isInverted = true
        var holding = true
        let second = Task { @MainActor in
            secondEntered.fulfill()
            await lease.closeAfterDrain()
            if holding { returnedBeforeRelease.fulfill() }
        }
        await fulfillment(of: [secondEntered], timeout: 1)
        await fulfillment(of: [returnedBeforeRelease], timeout: 0.1)
        holding = false; gate.signal()
        await first.value; await second.value
        XCTAssertEqual(h.bookmarks.snapshot().stops, 1)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    @MainActor
    func testRepositoryReadRejectsSameGrantSelectionABAAndNewMint() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let (store, pane) = try await repositoryStore(h)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: store, paneID: pane))
        let lease = try await h.service.repositoryReadLease(authorization: scope.authorizeOperation())
        try await lease.claim(); try await lease.validate()
        let replacement = try await h.service.attach(grantID: lease.selection.grantID, to: store.windowID)
        XCTAssertNotEqual(replacement.requestID, lease.selection.requestID)
        do { try await lease.validate(); XCTFail("Same-grant ABA retained content authority") } catch {}
        do { _ = try await h.service.repositoryReadLease(authorization: scope.authorizeOperation()); XCTFail("Old selection minted new authority") } catch {}
        await store.close(); await lease.closeAfterDrain()
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    @MainActor
    func testLanguageServiceReadLeaseIsSingleUseAndRetainsRevokedDescriptorUntilDrain() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let (store, _) = try await repositoryStore(h)
        let scope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: store))
        let authorization = try scope.authorizeSession()
        let lease = try await h.service.languageServiceReadLease(authorization: authorization)
        do { try await lease.validate(); XCTFail("Unclaimed lease validated") } catch {}
        try await lease.claim(); try await lease.validate()
        do { try await lease.claim(); XCTFail("Duplicate claim accepted") } catch {}
        do { _ = try await h.service.languageServiceReadLease(authorization: authorization); XCTFail("Duplicate mint accepted") } catch {}
        XCTAssertEqual(lease.selection, store.selection)
        await store.close()
        do { try await lease.validate(); XCTFail("Closed window retained language-service read authority") } catch {}
        XCTAssertGreaterThanOrEqual(fcntl(lease.descriptor, F_GETFD), 0)
        XCTAssertEqual(h.bookmarks.snapshot().stops, 0)
        await lease.closeAfterDrain(); await lease.closeAfterDrain()
        XCTAssertEqual(h.bookmarks.snapshot().stops, 1)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    @MainActor
    func testLanguageServiceReadRejectsSameGrantSelectionABAAndNewMint() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let (store, _) = try await repositoryStore(h)
        let scope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: store))
        let lease = try await h.service.languageServiceReadLease(authorization: scope.authorizeSession())
        try await lease.claim(); try await lease.validate()
        let replacement = try await h.service.attach(grantID: lease.selection.grantID, to: store.windowID)
        XCTAssertNotEqual(replacement.requestID, lease.selection.requestID)
        do { try await lease.validate(); XCTFail("Same-grant ABA retained language-service authority") } catch {}
        do { _ = try await h.service.languageServiceReadLease(authorization: scope.authorizeSession()); XCTFail("Old selection minted language-service authority") } catch {}
        await store.close(); await lease.closeAfterDrain()
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    @MainActor
    func testLanguageServiceReadRetainsProfileLifetimeUntilLeaseDrains() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let (store, _) = try await repositoryStore(h)
        let scope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: store))
        let lease = try await h.service.languageServiceReadLease(authorization: scope.authorizeSession())
        try await lease.claim()
        let recovery = UUID()
        store.beginProfileRecovery(recoveryID: recovery)
        try await h.service.beginProfileRecovery(recoveryID: recovery)
        _ = try await h.service.drainProfileRecovery(recoveryID: recovery)
        _ = await store.drainProfileRecovery(recoveryID: recovery)
        do { _ = try await h.service.reloadProfileAfterClosingRoots(recoveryID: recovery); XCTFail("Profile released retained language-service reader") }
        catch { XCTAssertEqual(error as? ProjectProfileRecoveryError, .notQuiescent) }
        do { try await lease.validate(); XCTFail("Recovery retained language-service authority") } catch {}
        XCTAssertGreaterThanOrEqual(fcntl(lease.descriptor, F_GETFD), 0)
        await lease.closeAfterDrain()
        _ = try await h.service.reloadProfileAfterClosingRoots(recoveryID: recovery)
        try await h.service.completeProfileRecovery(recoveryID: recovery)
        await store.close()
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    @MainActor
    func testLanguageServiceRegistryUsesRealProjectLeaseAndCacheThroughWindowClose() async throws {
        let h = try AccessHarness()
        let (store, _) = try await repositoryStore(h)
        let registry = NativeLanguageServiceRegistry(windowID: store.windowID)
        defer {
            registry.close()
            if registry.snapshot.isSettled { try? h.fixture.remove() }
        }
        let sentinel = h.folder.appendingPathComponent("sentinel.txt")
        try Data("authorized fixture\n".utf8).write(to: sentinel, options: .withoutOverwriting)
        let scope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: store))
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let peer = package.appendingPathComponent("Tests/Fixtures/language_service_lease_peer.py")
        XCTAssertTrue(FileManager.default.fileExists(atPath: peer.path))
        let service = h.service, budget = h.budget, fixtureRoot = h.fixture.root
        XCTAssertTrue(registry.request(scope: scope) { authorization in
            let cache = try NativeLanguageServiceCache(budget: budget)
            do {
                let lease = try await service.languageServiceReadLease(authorization: authorization)
                return NativeLanguageServiceLeaseProcess(lease: lease, launch: .init(
                    executable: URL(fileURLWithPath: "/usr/bin/python3"), arguments: [peer.path, "normal"],
                    environment: ["HOME": fixtureRoot.path, "CFFIXED_USER_HOME": fixtureRoot.path,
                                  "TMPDIR": fixtureRoot.path, "PATH": "/usr/bin:/bin", "LANG": "C"],
                    retainedContext: scope, validate: {}, resource: cache
                ), limits: .init(launchTimeout: .seconds(5), drainTimeout: .seconds(5),
                                  connection: .init(initializationTimeout: .seconds(5), requestTimeout: .seconds(5),
                                                    shutdownTimeout: .seconds(3), slots: 2, retainedBytes: 65_536)))
            } catch {
                // No owner was constructed; this fresh, unclaimed cache has no
                // child. A throwing preparation joins cleanup before returning.
                _ = await cache.finishAfterDrain()
                throw error
            }
        })
        let originalAdmission = try XCTUnwrap(registry.snapshot.admissionID)
        do {
            let readyDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while registry.currentSession == nil && !registry.snapshot.isSettled && ContinuousClock.now < readyDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            guard let owner = registry.currentSession as? NativeLanguageServiceLeaseProcess else {
                store.prepareForWindowClose()
                await store.close()
                _ = await registry.drain()
                return XCTFail("Lease peer did not become ready: \(String(describing: registry.snapshot.failure))")
            }
            XCTAssertEqual(registry.snapshot.admissionID, originalAdmission)
            XCTAssertTrue(owner.snapshot.ownsResource)
            let document = UUID()
            let requestID = try await owner.submit(.init(method: .diagnostics, documentID: document, revision: 1))
            var outcome: NativeLanguageServiceConnection.Outcome?
            let replyDeadline = ContinuousClock.now.advanced(by: .seconds(5))
            while outcome == nil && ContinuousClock.now < replyDeadline {
                outcome = try await owner.takeResult(requestID)
                if outcome == nil { try await Task.sleep(for: .milliseconds(20)) }
            }
            guard case .reply(let reply) = outcome else {
                store.prepareForWindowClose()
                await store.close()
                _ = await registry.drain()
                return XCTFail("Lease peer did not return diagnostics")
            }
            XCTAssertEqual(reply.documentID, document); XCTAssertEqual(reply.revision, 1)
            XCTAssertEqual(reply.diagnostics, [])
            XCTAssertEqual(h.bookmarks.snapshot().stops, 0, "The running owner retains the project grant")
            store.prepareForWindowClose()
            XCTAssertNil(registry.currentSession, "Window retirement hides the session synchronously")
            registry.close()
            await store.close()
            let drained = await registry.drain()
            XCTAssertTrue(drained)
            XCTAssertEqual(registry.snapshot.phase, .closed)
            XCTAssertNil(registry.snapshot.admissionID)
            XCTAssertTrue(owner.isSettled); XCTAssertFalse(owner.snapshot.ownsLease)
            XCTAssertEqual(owner.snapshot.resourceDisposition, .removed)
            XCTAssertEqual(owner.snapshot.connection?.transport.cleanup, .settled)
            XCTAssertEqual(h.bookmarks.snapshot().stops, 1)
            XCTAssertEqual(h.budget.snapshot().reservations, 0)
            XCTAssertEqual(try Data(contentsOf: sentinel), Data("authorized fixture\n".utf8))
        } catch {
            store.prepareForWindowClose()
            registry.close()
            await store.close()
            _ = await registry.drain()
            throw error
        }
    }

    @MainActor
    func testLanguageServiceFactoryLaunchesSignedHelperWithRealProjectLease() async throws {
        try await verifyLanguageServiceFactory(toolchain: NativeLanguageServiceToolchain.inspect(
            developerDirectory: URL(fileURLWithPath: "/Library/Developer/CommandLineTools")))
    }

    @MainActor
    func testLanguageServiceFactoryUsesSystemSelectedToolchainWithRealProjectLease() async throws {
        try await verifyLanguageServiceFactory(toolchain: NativeLanguageServiceDiscovery.discover())
    }

    @MainActor
    private func verifyLanguageServiceFactory(toolchain: NativeLanguageServiceToolchain.Selection) async throws {
        let h = try AccessHarness()
        let (store, _) = try await repositoryStore(h)
        let registry = NativeLanguageServiceRegistry(windowID: store.windowID)
        defer {
            registry.close()
            if registry.snapshot.isSettled { try? h.fixture.remove() }
        }
        let bundle = try languageServiceFixtureBundle(at: h.fixture.root)
        print("Factory toolchain: \(toolchain.developerDirectory.path)")
        let factory = NativeLanguageServiceFactory(forTesting: h.service, budget: h.budget,
            discover: { toolchain }, locate: { try BundledLanguageServiceHelperLocator.locateInFixtureBundle(bundle) })
        let scope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: store))
        XCTAssertTrue(registry.request(scope: scope) { try await factory.prepare($0) })
        do {
            let deadline = ContinuousClock.now.advanced(by: .seconds(15))
            while registry.currentSession == nil && !registry.snapshot.isSettled && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let owner = try XCTUnwrap(registry.currentSession as? NativeLanguageServiceLeaseProcess,
                                      "Factory failed: \(String(describing: registry.snapshot.failure))")
            XCTAssertTrue(owner.snapshot.ownsLease); XCTAssertTrue(owner.snapshot.ownsResource)
            let document = UUID()
            func reply(_ command: NativeLanguageServiceConnection.Command) async throws -> FusionLanguageServiceResponse {
                let started = ContinuousClock.now
                print("Factory exchange: \(command.method.rawValue)")
                let request = try await owner.submit(command)
                // Match the existing real SourceKit document-journey budget;
                // cold compiler/SDK loading can exceed a synthetic-peer timeout.
                let deadline = ContinuousClock.now.advanced(by: .seconds(45))
                while ContinuousClock.now < deadline {
                    if let outcome = try await owner.takeResult(request) {
                        switch outcome {
                        case .reply(let value):
                            print("Factory exchange complete: \(command.method.rawValue) in \(started.duration(to: .now))")
                            return value
                        case .failed(let failure): throw failure
                        }
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTFail("Factory exchange timed out: \(command.method.rawValue), \(owner.snapshot)")
                throw NativeLanguageServiceDiscovery.Failure.unavailable
            }
            _ = try await reply(.init(method: .open, documentID: document, revision: 1,
                                     relativePath: "Factory.swift", text: "let value: Int = \"wrong\"\n"))
            let before = try await reply(.init(method: .diagnostics, documentID: document, revision: 1))
            XCTAssertTrue(try XCTUnwrap(before.diagnostics).contains { $0.severity == .error })
            _ = try await reply(.init(method: .change, documentID: document, revision: 2, text: "let value: Int = 42\n"))
            let after = try await reply(.init(method: .diagnostics, documentID: document, revision: 2))
            XCTAssertEqual(after.diagnostics, [])
            XCTAssertFalse(FileManager.default.fileExists(atPath: h.folder.appendingPathComponent("Factory.swift").path))
            store.prepareForWindowClose(); registry.close(); await store.close()
            let drained = await registry.drain()
            XCTAssertTrue(drained); XCTAssertTrue(owner.isSettled)
            XCTAssertEqual(owner.snapshot.resourceDisposition, .removed)
            XCTAssertEqual(owner.snapshot.connection?.transport.cleanup, .settled)
            XCTAssertEqual(h.bookmarks.snapshot().stops, 1)
            XCTAssertEqual(h.budget.snapshot().reservations, 0)
        } catch {
            store.prepareForWindowClose(); registry.close(); await store.close()
            _ = await registry.drain()
            throw error
        }
    }

    @MainActor
    func testLanguageServiceFactoryPreparationFailureReleasesMintedResources() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let (store, _) = try await repositoryStore(h)
        let scope = try XCTUnwrap(ProjectLanguageServiceReadScope.request(in: store))
        let baseline = h.budget.snapshot().reservations
        let toolchain = try NativeLanguageServiceToolchain.inspect(
            developerDirectory: URL(fileURLWithPath: "/Library/Developer/CommandLineTools"))
        let missing = h.fixture.root.appendingPathComponent("missing-helper")
        let factory = NativeLanguageServiceFactory(forTesting: h.service, budget: h.budget,
            discover: { toolchain }, locate: { missing })
        do { _ = try await factory.prepare(scope.authorizeSession()); XCTFail("Missing helper was prepared") }
        catch { XCTAssertEqual(error as? NativeLanguageServiceSandbox.Failure, .invalidPath) }
        XCTAssertEqual(h.budget.snapshot().reservations, baseline, "Failed preparation cannot strand its fresh cache/lease")
        await store.close()
        XCTAssertEqual(h.bookmarks.snapshot().stops, 1)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    private func languageServiceFixtureBundle(at root: URL) throws -> URL {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let bundle = root.appendingPathComponent("payload.noindex/Fusion.app")
        let helper = bundle.appendingPathComponent("Contents/Helpers/FusionLanguageServiceHelper")
        let outer = bundle.appendingPathComponent("Contents/MacOS/FusionMac")
        try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outer.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: package.appendingPathComponent(".build/debug/FusionLanguageServiceHelper"), to: helper)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: outer)
        let appID = "com.obsidian-raven.fusion.mac.app"
        try PropertyListSerialization.data(fromPropertyList: ["CFBundlePackageType": "APPL",
            "CFBundleExecutable": "FusionMac", "CFBundleIdentifier": appID], format: .xml, options: 0)
            .write(to: bundle.appendingPathComponent("Contents/Info.plist"), options: .withoutOverwriting)
        for args in [["--force", "--sign", "-", "--identifier", appID + ".language-service", helper.path],
                     ["--force", "--sign", "-", "--identifier", appID, bundle.path]] {
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            process.arguments = args; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            try process.run(); process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw NativeLanguageServiceDiscovery.Failure.unavailable }
        }
        return bundle
    }

    @MainActor
    func testRepositoryReadRetainsProfileLifetimeAndScopeRevocationBlocksNewReaders() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let (store, pane) = try await repositoryStore(h)
        let scope = try XCTUnwrap(ProjectRepositoryReadScope.request(in: store, paneID: pane))
        let pending = try scope.authorizeOperation()
        let lease = try await h.service.repositoryReadLease(authorization: scope.authorizeOperation())
        try await lease.claim()
        scope.revoke()
        do { _ = try await h.service.repositoryReadLease(authorization: pending); XCTFail("Revoked scope minted lease") } catch {}
        let recovery = UUID()
        store.beginProfileRecovery(recoveryID: recovery)
        try await h.service.beginProfileRecovery(recoveryID: recovery)
        _ = try await h.service.drainProfileRecovery(recoveryID: recovery)
        _ = await store.drainProfileRecovery(recoveryID: recovery)
        do { _ = try await h.service.reloadProfileAfterClosingRoots(recoveryID: recovery); XCTFail("Profile released retained reader") }
        catch { XCTAssertEqual(error as? ProjectProfileRecoveryError, .notQuiescent) }
        do { try await lease.validate(); XCTFail("Recovery retained authority") } catch {}
        XCTAssertGreaterThanOrEqual(fcntl(lease.descriptor, F_GETFD), 0)
        await lease.closeAfterDrain()
        _ = try await h.service.reloadProfileAfterClosingRoots(recoveryID: recovery)
        try await h.service.completeProfileRecovery(recoveryID: recovery)
        await store.close()
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    @MainActor
    private func repositoryStore(_ h: AccessHarness) async throws -> (ProjectWindowStore, UUID) {
        let store = ProjectWindowStore(access: h.service, reader: LocalDirectoryReader(budget: h.budget), budget: h.budget)
        let pane = UUID()
        await store.syncPanes([pane])
        let request = try XCTUnwrap(store.chooseFolder())
        store.pickerCompleted(.success([h.folder]), request: request)
        store.confirmConsent()
        await store.waitForOpening()
        XCTAssertNotNil(store.selection, store.errorMessage ?? "")
        return (store, pane)
    }

    @MainActor
    func testExplicitContentConsentReadsDisposableFileThroughRealAccessAndReader() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let bytes = Data([0xEF, 0xBB, 0xBF]) + Data("source\r\nnext\n".utf8)
        let url = h.folder.appendingPathComponent("sample.swift")
        try bytes.write(to: url, options: .withoutOverwriting)
        let window = UUID(), pane = UUID()
        let selected = try await h.service.prepareSelection(pickerURL: h.folder, windowID: window, requestID: UUID())
        _ = try await h.service.publishSelection(selected); try await h.service.acknowledgeSelection(selected)
        var metadata = Darwin.stat(); XCTAssertEqual(Darwin.lstat(url.path, &metadata), 0)
        let entry = try ProjectEntry(id: .init(grantID: selected.grantID,
            relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data("sample.swift".utf8))])),
            kind: .regularFile, fileIdentity: ProjectDescriptorIdentity(metadata: metadata).fileIdentity)
        let preview = ProjectFilePreviewStore(windowID: window, access: h.service,
            reader: LocalProjectFileContentReader(budget: h.budget), budget: h.budget)
        XCTAssertTrue(preview.request(selection: selected, entry: entry, paneID: pane, authorityEpoch: UUID(), isCurrent: { true }))
        XCTAssertNil(preview.document)
        XCTAssertTrue(preview.confirmConsent(id: try XCTUnwrap(preview.consent?.id)))
        await preview.drain()
        XCTAssertEqual(preview.state, .preview, preview.errorMessage ?? "")
        XCTAssertEqual(preview.document?.baseline.bytes, bytes)
        XCTAssertEqual(preview.session?.mode, .readOnlySnapshot)
        preview.retire(); await preview.drain(); try await h.service.closeWindow(window)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
        XCTAssertEqual(try Data(contentsOf: url), bytes, "Read-only preview must not modify source")
    }

    @MainActor
    func testRealContentPreviewEditCopyLeavesDisposableSourceBytesUnchanged() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let bytes = Data([0xEF, 0xBB, 0xBF]) + Data("original\r\n".utf8)
        let url = h.folder.appendingPathComponent("edit-copy.txt")
        try bytes.write(to: url, options: .withoutOverwriting)
        let window = UUID(), pane = UUID()
        let selected = try await h.service.prepareSelection(pickerURL: h.folder, windowID: window, requestID: UUID())
        _ = try await h.service.publishSelection(selected); try await h.service.acknowledgeSelection(selected)
        var metadata = Darwin.stat(); XCTAssertEqual(Darwin.lstat(url.path, &metadata), 0)
        let entry = try ProjectEntry(id: .init(grantID: selected.grantID,
            relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data("edit-copy.txt".utf8))])),
            kind: .regularFile, fileIdentity: ProjectDescriptorIdentity(metadata: metadata).fileIdentity)
        let preview = ProjectFilePreviewStore(windowID: window, access: h.service,
            reader: LocalProjectFileContentReader(budget: h.budget), budget: h.budget)
        let editors = EditorWindowStore(windowID: window, budget: h.budget)
        try editors.ensurePane(paneID: pane)
        XCTAssertTrue(preview.request(selection: selected, entry: entry, paneID: pane, authorityEpoch: UUID(), isCurrent: { true }))
        let consent = try XCTUnwrap(preview.consent?.id)
        XCTAssertTrue(preview.confirmConsent(id: consent))
        await preview.drain()
        let viewReleased = expectation(description: "Real-file copy native view actually deinitializes")
        let storageReleased = expectation(description: "Real-file copy native storage actually deinitializes")
        let budget = h.budget
        // Run this one synchronous phase outside a main-queue task, which
        // cannot reenter its own queue drain. This is a single scheduled callback,
        // not polling; resume only after the bounded checks of both deinit events.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated {
                do {
                    weak var weakView: NSTextView?
                    weak var weakStorage: NSTextStorage?
                    try EditorPayloadLifetimeObservation.releaseView(viewReleased, releaseOwners: {
                        var copy: EditorBufferStore? = try preview.editCopy(into: editors, previewID: consent,
                            documentID: XCTUnwrap(preview.document?.id), paneID: pane)
                        let host = NativeEditorMountView()
                        host.bind(try XCTUnwrap(copy?.session))
                        weakView = (host.subviews.first as? NSScrollView)?.documentView as? NSTextView
                        weakStorage = weakView?.textStorage
                        EditorPayloadLifetimeObservation.observe(try XCTUnwrap(weakView), released: viewReleased)
                        EditorPayloadLifetimeObservation.observe(try XCTUnwrap(weakStorage), released: storageReleased)
                        XCTAssertEqual(copy?.document.baseline.bytes, bytes)
                        try copy?.session.replaceText("edited in native memory\n")
                        XCTAssertTrue(copy?.document.isModified == true)
                        XCTAssertEqual(try Data(contentsOf: url), bytes)
                        XCTAssertEqual(preview.state, .idle)
                        XCTAssertTrue(editors.discard(try editors.snapshot(paneIDs: [pane])))
                        XCTAssertTrue(copy?.session.isClosed == true)
                        XCTAssertEqual(budget.snapshot().count(.editorBuffer), 1, "Retained disposed sessions still own payload quota")
                        copy = nil
                        host.unbind()
                    })
                    EditorPayloadLifetimeObservation.assertReleased(storageReleased)
                    autoreleasepool { XCTAssertNil(weakView); XCTAssertNil(weakStorage) }
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            } }
        }
        try await h.service.closeWindow(window)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    @MainActor
    func testContentLeaseRejectsSameGrantSelectionABAAndDuplicateClaim() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let reader = AccessContentProbe(), window = UUID()
        let selected = try await h.service.prepareSelection(pickerURL: h.folder, windowID: window, requestID: UUID())
        _ = try await h.service.publishSelection(selected); try await h.service.acknowledgeSelection(selected)
        let preview = try contentProbe(h: h, reader: reader, selected: selected)
        await reader.waitForEntry()
        let captured = await reader.capturedLease(), lease = try XCTUnwrap(captured)
        do { try await lease.claim(); XCTFail("Duplicate claim accepted") } catch {}
        try await lease.validate()
        let replacement = try await h.service.attach(grantID: selected.grantID, to: window)
        XCTAssertNotEqual(replacement.requestID, selected.requestID)
        do { try await lease.validate(); XCTFail("Same-grant selection ABA retained authority") } catch {}
        await reader.release(); await preview.drain()
        XCTAssertNil(preview.document); XCTAssertEqual(preview.state, .failed)
        preview.retire(); try await h.service.closeWindow(window)
        XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    @MainActor
    func testProfileCannotAdoptWhileClaimedContentLeaseStillOwnsRoot() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let reader = AccessContentProbe(), window = UUID(), recovery = UUID()
        let selected = try await h.service.prepareSelection(pickerURL: h.folder, windowID: window, requestID: UUID())
        _ = try await h.service.publishSelection(selected); try await h.service.acknowledgeSelection(selected)
        let preview = try contentProbe(h: h, reader: reader, selected: selected)
        await reader.waitForEntry()
        preview.closePreview()
        try await h.service.beginProfileRecovery(recoveryID: recovery)
        _ = try await h.service.drainProfileRecovery(recoveryID: recovery)
        do { _ = try await h.service.reloadProfileAfterClosingRoots(recoveryID: recovery); XCTFail("Profile adopted before content cleanup") }
        catch { XCTAssertEqual(error as? ProjectProfileRecoveryError, .notQuiescent) }
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 1)
        XCTAssertEqual(h.budget.snapshot().count(.contentPreview), 1)
        await reader.release(); await preview.drain()
        _ = try await h.service.reloadProfileAfterClosingRoots(recoveryID: recovery)
        try await h.service.completeProfileRecovery(recoveryID: recovery)
        XCTAssertNil(preview.document); XCTAssertEqual(h.budget.snapshot().reservations, 0)
    }

    @MainActor
    private func contentProbe(h: AccessHarness, reader: AccessContentProbe,
                              selected: ProjectSelectionContext) throws -> ProjectFilePreviewStore {
        let entry = try ProjectEntry(id: .init(grantID: selected.grantID,
            relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data("observation.swift".utf8))])),
            kind: .regularFile, fileIdentity: ProjectFileIdentity(bytes: Data([3])))
        let preview = ProjectFilePreviewStore(windowID: selected.windowID, access: h.service, reader: reader, budget: h.budget)
        XCTAssertTrue(preview.request(selection: selected, entry: entry, paneID: UUID(), authorityEpoch: UUID(), isCurrent: { true }))
        XCTAssertTrue(preview.confirmConsent(id: try XCTUnwrap(preview.consent?.id)))
        return preview
    }
}

private actor AccessContentProbe: ProjectFileContentReading {
    private var lease: (any ProjectContentReadLease)?
    private var pending: CheckedContinuation<Void, Never>?
    private var entered = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func capturedLease() -> (any ProjectContentReadLease)? { lease }
    func waitForEntry() async { if !entered { await withCheckedContinuation { waiters.append($0) } } }
    func release() { pending?.resume(); pending = nil }
    func read(consuming lease: any ProjectContentReadLease) async throws -> EditorDocument {
        try await lease.claim()
        self.lease = lease
        let result: Result<EditorDocument, Error>
        do {
            try await lease.validate()
            entered = true
            let waiters = waiters; self.waiters.removeAll(); waiters.forEach { $0.resume() }
            await withCheckedContinuation { pending = $0 }
            try await lease.validate()
            result = .success(EditorDocument(source: lease.source, baseline: try EditorTextCodec.decode(Data("supplied".utf8))))
        } catch { result = .failure(error) }
        await lease.close()
        return try result.get()
    }
}

extension ProjectAccessServiceTests {
    func testRememberedProjectGestureRestoresColdFolderWithoutNewConsentOrRecord() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let firstWindow = UUID()
        let first = try await h.service.prepareSelection(pickerURL: h.folder, windowID: firstWindow,
            requestID: UUID(), persistence: .remembered)
        _ = try await h.service.publishSelection(first)
        try await h.service.acknowledgeSelection(first)
        try await h.service.closeWindow(firstWindow)
        h.bookmarks.setResolution(h.folder)
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(h.folder, displayName: "selected"))
        let window = UUID()
        let restored = try await h.service.prepareRememberedSelection(project: reference, windowID: window, requestID: UUID())
        XCTAssertEqual(restored.grantID, first.grantID)
        XCTAssertFalse(first.allowsAgentReading)
        XCTAssertFalse(restored.allowsAgentReading)
        XCTAssertTrue(first.allowsWorkingAgentAccess)
        XCTAssertFalse(restored.allowsWorkingAgentAccess, "Chat tools require a recorded bookmark identity")
        _ = try await h.service.publishSelection(restored)
        try await h.service.acknowledgeSelection(restored)
        let actualURL = try await h.service.projectURL(for: restored)
        XCTAssertEqual(actualURL, h.folder)
        let records = try await h.service.rememberedGrants()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].mode, .readWrite)
        XCTAssertFalse(records[0].allowsAgentReading)
        XCTAssertEqual(h.bookmarks.snapshot().creates, 1)
        let lease = try await h.service.childLease(grantID: restored.grantID, windowID: window)
        try await lease.validate(); await lease.close()
        try await h.service.closeWindow(window)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
    }

    func testForgottenSceneGrantCannotSelectASeparateApprovalAtTheSamePath() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let window = UUID()
        let first = try await h.service.prepareSelection(pickerURL: h.folder, windowID: window,
            requestID: UUID(), persistence: .remembered)
        _ = try await h.service.publishSelection(first)
        try await h.service.acknowledgeSelection(first)
        try await h.service.closeWindow(window)
        let records = try await h.service.rememberedGrants()
        try await h.service.forget(XCTUnwrap(records.first))
        let later = try await h.service.prepareSelection(pickerURL: h.folder, windowID: window,
            requestID: UUID(), persistence: .rememberedWithAgentReading)
        _ = try await h.service.publishSelection(later)
        try await h.service.acknowledgeSelection(later)
        try await h.service.closeWindow(window)
        let before = h.bookmarks.snapshot()
        h.bookmarks.setResolution(h.folder)
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(h.folder, displayName: "selected"))
        do {
            _ = try await h.service.prepareRememberedSelection(project: reference, grantID: first.grantID,
                windowID: window, requestID: UUID())
            XCTFail("A forgotten scene selected a subsequent approval")
        } catch { XCTAssertEqual(error as? ProjectAccessError, .grantUnavailable) }
        let after = h.bookmarks.snapshot()
        XCTAssertEqual(after.starts, before.starts)
        XCTAssertEqual(after.resolves, before.resolves)
        let selected = await h.service.selectedGrant(windowID: window)
        XCTAssertNil(selected)
    }

    func testBookmarkCapturesOriginalDirectoryAndRejectsReplacementDescriptor() throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let opener = AccessRootOpener()
        let original = try opener.open(h.folder, budget: h.budget)
        defer { original.close() }
        let bookmarks = SecurityScopedBookmarks()
        let data = try bookmarks.createProjectBookmark(h.folder, opened: original)
        let anchor = try XCTUnwrap(ProjectBookmarkRootIdentity(bookmark: data))
        try FileManager.default.moveItem(at: h.folder, to: h.fixture.root.appendingPathComponent("moved"))
        let replacement = try h.fixture.makeDirectory("selected")
        let decoy = try opener.open(replacement, budget: h.budget)
        defer { decoy.close() }
        XCTAssertNoThrow(try anchor.validate(original))
        XCTAssertThrowsError(try anchor.validate(decoy)) {
            XCTAssertEqual($0 as? ProjectError, .rootContinuityUnproven)
        }
    }

    func testExplicitRememberedAgentReadConsentPersistsAndRestoresThroughRealService() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let originalWindow = UUID()
        let first = try await h.service.prepareSelection(pickerURL: h.folder, windowID: originalWindow,
            requestID: UUID(), persistence: .rememberedWithAgentReading)
        XCTAssertTrue(first.allowsAgentReading)
        _ = try await h.service.publishSelection(first)
        try await h.service.acknowledgeSelection(first)
        let records = try await h.service.rememberedGrants()
        XCTAssertEqual(records.count, 1)
        XCTAssertTrue(records[0].allowsAgentReading)
        try await h.service.closeWindow(originalWindow)

        h.bookmarks.setResolution(h.folder)
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(h.folder, displayName: "selected"))
        let restoredWindow = UUID()
        let restored = try await h.service.prepareRememberedSelection(project: reference,
            windowID: restoredWindow, requestID: UUID())
        XCTAssertEqual(restored.grantID, first.grantID)
        XCTAssertTrue(restored.allowsAgentReading)
        _ = try await h.service.publishSelection(restored)
        try await h.service.acknowledgeSelection(restored)
        try await h.service.closeWindow(restoredWindow)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
    }

    func testAgentAccessPickerPromotesRememberedBrowseOnlyProjectForColdRestoreWithoutDuplicates() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let window = UUID()
        let browseOnly = try await h.service.prepareSelection(
            pickerURL: h.folder,
            windowID: window,
            requestID: UUID(),
            persistence: .remembered
        )
        _ = try await h.service.publishSelection(browseOnly)
        try await h.service.acknowledgeSelection(browseOnly)
        h.bookmarks.setResolution(h.folder)
        XCTAssertEqual(h.bookmarks.snapshot().creates, 1)
        h.bookmarks.setDenyCreate(true)

        try await h.service.rememberAgentReading(pickerURL: h.folder, current: browseOnly)
        var records = try await h.service.rememberedGrants()
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records.filter(\.allowsAgentReading).count, 1)
        XCTAssertEqual(h.bookmarks.snapshot().creates, 1,
                       "Promotion must reuse the already validated bookmark authority")
        let liveAfterPromotion = await h.service.selectedGrant(windowID: window)
        XCTAssertEqual(liveAfterPromotion, browseOnly,
                       "Persisting restart consent must not replace the live window selection")

        try await h.service.rememberAgentReading(pickerURL: h.folder, current: browseOnly)
        records = try await h.service.rememberedGrants()
        XCTAssertEqual(records.count, 2, "Repeating the explicit approval must reuse durable consent")
        XCTAssertEqual(records.filter(\.allowsAgentReading).count, 1)

        try await h.service.closeWindow(window)
        let cold = ProjectAccessService(storage: h.storage, bookmarks: h.bookmarks,
            opener: AccessRootOpener(), budget: h.budget, profileID: h.profileID)
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(h.folder, displayName: "selected"))
        let restoredWindow = UUID()
        let restored = try await cold.prepareRememberedSelection(
            project: reference,
            windowID: restoredWindow,
            requestID: UUID()
        )
        XCTAssertTrue(restored.allowsAgentReading)
        _ = try await cold.publishSelection(restored)
        try await cold.acknowledgeSelection(restored)
        try await cold.closeWindow(restoredWindow)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
    }

    func testForgettingBrowseGrantAfterAgentReadPromotionRemovesAllProjectAuthority() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let window = UUID()
        let browseOnly = try await h.service.prepareSelection(
            pickerURL: h.folder,
            windowID: window,
            requestID: UUID(),
            persistence: .remembered
        )
        _ = try await h.service.publishSelection(browseOnly)
        try await h.service.acknowledgeSelection(browseOnly)
        h.bookmarks.setResolution(h.folder)
        try await h.service.rememberAgentReading(pickerURL: h.folder, current: browseOnly)

        let records = try await h.service.rememberedGrants()
        let browseRecord = try XCTUnwrap(records.first { !$0.allowsAgentReading })
        XCTAssertEqual(records.filter(\.allowsAgentReading).count, 1)
        try await h.service.forget(browseRecord)
        let afterForget = try await h.service.rememberedGrants()
        XCTAssertTrue(afterForget.isEmpty)

        try await h.service.closeWindow(window)
        let cold = ProjectAccessService(storage: h.storage, bookmarks: h.bookmarks,
            opener: AccessRootOpener(), budget: h.budget, profileID: h.profileID)
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(h.folder, displayName: "selected"))
        do {
            _ = try await cold.prepareRememberedSelection(project: reference,
                windowID: UUID(), requestID: UUID())
            XCTFail("Forgotten agent-read sibling restored model-visible project access")
        } catch {
            XCTAssertEqual(error as? ProjectAccessError, .grantUnavailable)
        }
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
    }

    func testForgettingPromotedAgentReadGrantAlsoRemovesBrowseSibling() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let window = UUID()
        let browseOnly = try await h.service.prepareSelection(pickerURL: h.folder,
            windowID: window, requestID: UUID(), persistence: .remembered)
        _ = try await h.service.publishSelection(browseOnly)
        try await h.service.acknowledgeSelection(browseOnly)
        h.bookmarks.setResolution(h.folder)
        try await h.service.rememberAgentReading(pickerURL: h.folder, current: browseOnly)

        let records = try await h.service.rememberedGrants()
        let agentRecord = try XCTUnwrap(records.first { $0.allowsAgentReading })
        try await h.service.forget(agentRecord)
        let afterForget = try await h.service.rememberedGrants()
        XCTAssertTrue(afterForget.isEmpty)
        try await h.service.closeWindow(window)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
    }

    func testProjectForgetPrioritizesAgentReadRemovalAndReportsPartialCleanupFailure() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let gated = AccessGateStorage(h.storage)
        let service = ProjectAccessService(storage: gated, bookmarks: h.bookmarks,
            opener: AccessRootOpener(), budget: h.budget, profileID: h.profileID)
        let window = UUID()
        let browseOnly = try await service.prepareSelection(pickerURL: h.folder,
            windowID: window, requestID: UUID(), persistence: .remembered)
        _ = try await service.publishSelection(browseOnly)
        try await service.acknowledgeSelection(browseOnly)
        h.bookmarks.setResolution(h.folder)
        try await service.rememberAgentReading(pickerURL: h.folder, current: browseOnly)
        let records = try await service.rememberedGrants()
        let browseRecord = try XCTUnwrap(records.first { !$0.allowsAgentReading })
        await gated.failRemoval(atAttempt: 2)

        do {
            try await service.forget(browseRecord)
            XCTFail("Partial project-consent cleanup was reported as complete")
        } catch {
            XCTAssertEqual(error as? ProjectGrantStorageError, .unavailable)
        }
        let document = try await h.storage.load()
        let remaining = try XCTUnwrap(document).grants
        XCTAssertEqual(remaining.count, 1)
        XCTAssertFalse(try XCTUnwrap(remaining.first).allowsAgentReading,
                       "Agent-readable consent must be removed before browse-only metadata")
        try await service.closeWindow(window)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
    }

    func testProjectForgetFirstRemovalFailureKeepsVisibleFamilyAndReportsFailure() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let gated = AccessGateStorage(h.storage)
        let service = ProjectAccessService(storage: gated, bookmarks: h.bookmarks,
            opener: AccessRootOpener(), budget: h.budget, profileID: h.profileID)
        let window = UUID()
        let browseOnly = try await service.prepareSelection(pickerURL: h.folder,
            windowID: window, requestID: UUID(), persistence: .remembered)
        _ = try await service.publishSelection(browseOnly)
        try await service.acknowledgeSelection(browseOnly)
        h.bookmarks.setResolution(h.folder)
        try await service.rememberAgentReading(pickerURL: h.folder, current: browseOnly)
        let records = try await service.rememberedGrants()
        let browseRecord = try XCTUnwrap(records.first { !$0.allowsAgentReading })
        await gated.failRemoval(atAttempt: 1)

        do {
            try await service.forget(browseRecord)
            XCTFail("Failed agent-consent removal was reported as complete")
        } catch {
            XCTAssertEqual(error as? ProjectGrantStorageError, .unavailable)
        }
        let remaining = try await service.rememberedGrants()
        XCTAssertEqual(remaining.count, 2)
        XCTAssertEqual(remaining.filter(\.allowsAgentReading).count, 1)
        let removeCount = await gated.removeCount()
        XCTAssertEqual(removeCount, 1,
                       "Browse metadata must remain visible when agent-consent removal fails first")
        try await service.closeWindow(window)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
    }

    func testProjectForgetPreservesUnrelatedRecordWithDifferentBookmark() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let window = UUID()
        let browseOnly = try await h.service.prepareSelection(pickerURL: h.folder,
            windowID: window, requestID: UUID(), persistence: .remembered)
        _ = try await h.service.publishSelection(browseOnly)
        try await h.service.acknowledgeSelection(browseOnly)
        h.bookmarks.setResolution(h.folder)
        try await h.service.rememberAgentReading(pickerURL: h.folder, current: browseOnly)
        let records = try await h.service.rememberedGrants()
        let browseRecord = try XCTUnwrap(records.first { !$0.allowsAgentReading })
        let unrelated = try ProjectGrantRecord(ownerID: h.profileID, revision: 1,
            mode: browseRecord.mode, bookmark: Data([9]), displayName: browseRecord.displayName,
            createdAt: Date(), updatedAt: Date())
        let inserted = try await h.storage.replace(unrelated, expecting: nil)
        XCTAssertTrue(inserted)

        try await h.service.forget(browseRecord)
        let remaining = try await h.service.rememberedGrants()
        XCTAssertEqual(remaining, [unrelated])
        try await h.service.closeWindow(window)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
    }

    func testProjectForgetCannotSucceedWhileMatchingAgentReadPromotionIsUnpublished() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let gated = AccessGateStorage(h.storage)
        let service = ProjectAccessService(storage: gated, bookmarks: h.bookmarks,
            opener: AccessRootOpener(), budget: h.budget, profileID: h.profileID)
        let window = UUID()
        let browseOnly = try await service.prepareSelection(pickerURL: h.folder,
            windowID: window, requestID: UUID(), persistence: .remembered)
        _ = try await service.publishSelection(browseOnly)
        try await service.acknowledgeSelection(browseOnly)
        h.bookmarks.setResolution(h.folder)
        let initialRecords = try await service.rememberedGrants()
        let browseRecord = try XCTUnwrap(initialRecords.first)

        await gated.pauseBeforeNextReplace()
        let promoting = Task {
            try await service.rememberAgentReading(pickerURL: h.folder, current: browseOnly)
        }
        defer { Task { await gated.resume() } }
        try await waitForPause(gated)

        do {
            try await service.forget(browseRecord)
            XCTFail("Forget reported success while matching consent publication was in flight")
        } catch {
            XCTAssertEqual(error as? ProjectAccessError, .selectionInProgress)
        }
        let removalsBeforeSettlement = await gated.removeCount()
        XCTAssertEqual(removalsBeforeSettlement, 0)

        await gated.resume()
        try await promoting.value
        let promotedRecords = try await service.rememberedGrants()
        XCTAssertEqual(promotedRecords.count, 2)
        XCTAssertEqual(promotedRecords.filter(\.allowsAgentReading).count, 1)

        try await service.forget(browseRecord)
        let afterForget = try await service.rememberedGrants()
        XCTAssertTrue(afterForget.isEmpty)
        try await service.closeWindow(window)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
    }

    func testAgentAccessPickerCannotRememberADifferentFolderForCurrentProject() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let other = try h.fixture.makeDirectory("other")
        let window = UUID()
        let browseOnly = try await h.service.prepareSelection(
            pickerURL: h.folder,
            windowID: window,
            requestID: UUID(),
            persistence: .remembered
        )
        _ = try await h.service.publishSelection(browseOnly)
        try await h.service.acknowledgeSelection(browseOnly)
        h.bookmarks.setResolution(h.folder)

        do {
            try await h.service.rememberAgentReading(pickerURL: other, current: browseOnly)
            XCTFail("A different folder received remembered agent-read consent")
        } catch {
            XCTAssertEqual(error as? ProjectAccessError, .grantUnavailable)
        }
        let records = try await h.service.rememberedGrants()
        XCTAssertEqual(records.count, 1)
        XCTAssertFalse(records[0].allowsAgentReading)
        let liveAfterRejectedPromotion = await h.service.selectedGrant(windowID: window)
        XCTAssertEqual(liveAfterRejectedPromotion, browseOnly)
        try await h.service.closeWindow(window)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
    }

    func testAgentAccessWrongFolderNeverWritesConsentEvenWhenRemovalWouldFail() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let gated = AccessGateStorage(h.storage)
        let service = ProjectAccessService(storage: gated, bookmarks: h.bookmarks,
            opener: AccessRootOpener(), budget: h.budget, profileID: h.profileID)
        let other = try h.fixture.makeDirectory("other")
        let window = UUID()
        let browseOnly = try await service.prepareSelection(pickerURL: h.folder,
            windowID: window, requestID: UUID(), persistence: .remembered)
        _ = try await service.publishSelection(browseOnly)
        try await service.acknowledgeSelection(browseOnly)
        h.bookmarks.setResolution(h.folder)
        await gated.failRemovals()

        do {
            try await service.rememberAgentReading(pickerURL: other, current: browseOnly)
            XCTFail("A different folder received remembered agent-read consent")
        } catch {
            XCTAssertEqual(error as? ProjectAccessError, .grantUnavailable)
        }
        let document = try await h.storage.load()
        XCTAssertEqual(document?.grants.count, 1)
        XCTAssertEqual(document?.grants.first?.id, browseOnly.grantID)
        XCTAssertFalse(try XCTUnwrap(document?.grants.first).allowsAgentReading)
        let removeCount = await gated.removeCount()
        XCTAssertEqual(removeCount, 0,
                       "Identity rejection must happen before any durable write/rollback")
        try await service.closeWindow(window)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
    }

    func testAgentReadPromotionRejectsRootReplacementBeforeDurableWriteWithoutRollbackNeed() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let gated = AccessGateStorage(h.storage)
        let service = ProjectAccessService(storage: gated, bookmarks: h.bookmarks,
            opener: AccessRootOpener(), budget: h.budget, profileID: h.profileID)
        let window = UUID()
        let browseOnly = try await service.prepareSelection(pickerURL: h.folder,
            windowID: window, requestID: UUID(), persistence: .remembered)
        _ = try await service.publishSelection(browseOnly)
        try await service.acknowledgeSelection(browseOnly)
        h.bookmarks.setResolution(h.folder)
        await gated.failRemovals()
        // Hold the remembered lookup after the exact picker candidate is open,
        // then replace the path before any durable promotion can be written.
        await gated.pauseLoad(afterAdditionalLoads: 2)
        let promoting = Task {
            try await service.rememberAgentReading(pickerURL: h.folder, current: browseOnly)
        }
        try await waitForPause(gated)
        let moved = h.fixture.root.appendingPathComponent("moved-selected")
        try FileManager.default.moveItem(at: h.folder, to: moved)
        try FileManager.default.createDirectory(at: h.folder, withIntermediateDirectories: false)
        await gated.resume()
        do {
            try await promoting.value
            XCTFail("A replacement root received remembered agent-read consent")
        } catch {
            XCTAssertTrue(error as? ProjectError == .rootContinuityUnproven ||
                          error as? ProjectAccessError == .grantUnavailable)
        }
        let document = try await h.storage.load()
        XCTAssertEqual(document?.grants.count, 1)
        XCTAssertFalse(try XCTUnwrap(document?.grants.first).allowsAgentReading)
        let removeCount = await gated.removeCount()
        XCTAssertEqual(removeCount, 0)
        try await service.closeWindow(window)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
    }

    func testAgentReadPromotionRollsBackWhenOriginalWindowClosesDuringDurableReplace() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let gated = AccessGateStorage(h.storage)
        let service = ProjectAccessService(storage: gated, bookmarks: h.bookmarks,
            opener: AccessRootOpener(), budget: h.budget, profileID: h.profileID)
        let window = UUID()
        let browseOnly = try await service.prepareSelection(pickerURL: h.folder,
            windowID: window, requestID: UUID(), persistence: .remembered)
        _ = try await service.publishSelection(browseOnly)
        try await service.acknowledgeSelection(browseOnly)
        h.bookmarks.setResolution(h.folder)
        await gated.pauseNextReplace()
        let promoting = Task {
            try await service.rememberAgentReading(pickerURL: h.folder, current: browseOnly)
        }
        try await waitForPause(gated)
        try await service.closeWindow(window)
        await gated.resume()
        do {
            try await promoting.value
            XCTFail("Closed original window retained a newly promoted consent")
        } catch {
            XCTAssertTrue(error as? ProjectAccessError == .staleSelection ||
                          error as? ProjectError == .cancelled)
        }
        let document = try await h.storage.load()
        XCTAssertEqual(document?.grants.count, 1)
        XCTAssertEqual(document?.grants.first?.id, browseOnly.grantID)
        XCTAssertFalse(try XCTUnwrap(document?.grants.first).allowsAgentReading)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
    }

    func testAgentReadPromotionCannotResurrectForgottenGrantDuringDurableReplace() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let gated = AccessGateStorage(h.storage)
        let service = ProjectAccessService(storage: gated, bookmarks: h.bookmarks,
            opener: AccessRootOpener(), budget: h.budget, profileID: h.profileID)
        let window = UUID()
        let browseOnly = try await service.prepareSelection(pickerURL: h.folder,
            windowID: window, requestID: UUID(), persistence: .remembered)
        _ = try await service.publishSelection(browseOnly)
        try await service.acknowledgeSelection(browseOnly)
        let originalDocument = try await h.storage.load()
        let original = try XCTUnwrap(originalDocument?.grants.first)
        h.bookmarks.setResolution(h.folder)
        await gated.pauseNextReplace()
        let promoting = Task {
            try await service.rememberAgentReading(pickerURL: h.folder, current: browseOnly)
        }
        try await waitForPause(gated)

        do {
            try await service.forget(original)
            XCTFail("Forget reported success while an unpublished promotion could still land")
        } catch {
            XCTAssertEqual(error as? ProjectAccessError, .selectionInProgress)
        }
        await gated.resume()
        try await promoting.value
        try await service.forget(original)
        let document = try await h.storage.load()
        XCTAssertTrue(document?.grants.isEmpty == true)
        try await service.closeWindow(window)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), 0)
    }

    func testProfileRecoveryWaitsForAgentReadReplaceAndRollsBackCommittedConsent() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let gated = AccessGateStorage(h.storage)
        let service = ProjectAccessService(storage: gated, bookmarks: h.bookmarks,
            opener: AccessRootOpener(), budget: h.budget, profileID: h.profileID)
        let window = UUID()
        let browseOnly = try await service.prepareSelection(pickerURL: h.folder,
            windowID: window, requestID: UUID(), persistence: .remembered)
        _ = try await service.publishSelection(browseOnly)
        try await service.acknowledgeSelection(browseOnly)
        h.bookmarks.setResolution(h.folder)
        await gated.pauseNextReplace()
        let promoting = Task {
            try await service.rememberAgentReading(pickerURL: h.folder, current: browseOnly)
        }
        try await waitForPause(gated)

        let recovery = UUID()
        try await service.beginProfileRecovery(recoveryID: recovery)
        let draining = Task { try await service.drainProfileRecovery(recoveryID: recovery) }
        await gated.resume()
        do {
            try await promoting.value
            XCTFail("Profile recovery retained consent committed by an in-flight promotion")
        } catch {
            XCTAssertTrue(error as? ProjectError == .cancelled ||
                          error as? ProjectAccessError == .staleSelection)
        }
        let outcome = try await draining.value
        XCTAssertFalse(outcome.cleanupWarning)
        let document = try await h.storage.load()
        XCTAssertEqual(document?.grants.count, 1)
        XCTAssertEqual(document?.grants.first?.id, browseOnly.grantID)
        XCTAssertFalse(try XCTUnwrap(document?.grants.first).allowsAgentReading)
        _ = try await service.reloadProfileAfterClosingRoots(recoveryID: recovery)
        try await service.completeProfileRecovery(recoveryID: recovery)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), 0)
    }

    func testConcurrentAgentReadPromotionsAdmitOnlyOneDurableCreator() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let gated = AccessGateStorage(h.storage)
        let service = ProjectAccessService(storage: gated, bookmarks: h.bookmarks,
            opener: AccessRootOpener(), budget: h.budget, profileID: h.profileID)
        let window = UUID()
        let browseOnly = try await service.prepareSelection(pickerURL: h.folder,
            windowID: window, requestID: UUID(), persistence: .remembered)
        _ = try await service.publishSelection(browseOnly)
        try await service.acknowledgeSelection(browseOnly)
        h.bookmarks.setResolution(h.folder)
        await gated.pauseNextLoad()
        let first = Task {
            try await service.rememberAgentReading(pickerURL: h.folder, current: browseOnly)
        }
        try await waitForPause(gated)
        do {
            try await service.rememberAgentReading(pickerURL: h.folder, current: browseOnly)
            XCTFail("A second promotion bypassed the project-scoped admission")
        } catch {
            XCTAssertEqual(error as? ProjectAccessError, .selectionInProgress)
        }
        await gated.resume()
        try await first.value
        let document = try await h.storage.load()
        XCTAssertEqual(document?.grants.count, 2)
        XCTAssertEqual(document?.grants.filter(\.allowsAgentReading).count, 1)
        try await service.closeWindow(window)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
    }

    func testExistingAgentReadLookupCleansTemporaryOwnerWhenOriginalClosesDuringValidation() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let gated = AccessGateStorage(h.storage)
        let service = ProjectAccessService(storage: gated, bookmarks: h.bookmarks,
            opener: AccessRootOpener(), budget: h.budget, profileID: h.profileID)
        let browseWindow = UUID(), consentWindow = UUID()
        let browseOnly = try await service.prepareSelection(pickerURL: h.folder,
            windowID: browseWindow, requestID: UUID(), persistence: .remembered)
        _ = try await service.publishSelection(browseOnly)
        try await service.acknowledgeSelection(browseOnly)
        let consented = try await service.prepareSelection(pickerURL: h.folder,
            windowID: consentWindow, requestID: UUID(), persistence: .rememberedWithAgentReading)
        _ = try await service.publishSelection(consented)
        try await service.acknowledgeSelection(consented)
        try await service.closeWindow(consentWindow)
        h.bookmarks.setResolution(h.folder)

        // Promotion validates the current grant, loads remembered grants, then
        // validates the retained existing-consent root. Retire the original
        // owner while that retained root is being validated.
        await gated.pauseLoad(afterAdditionalLoads: 3)
        let promoting = Task {
            try await service.rememberAgentReading(pickerURL: h.folder, current: browseOnly)
        }
        try await waitForPause(gated)
        try await service.closeWindow(browseWindow)
        await gated.resume()
        do {
            try await promoting.value
            XCTFail("A retired original owner completed an existing-consent lookup")
        } catch {
            XCTAssertEqual(error as? ProjectAccessError, .staleSelection)
        }
        let document = try await h.storage.load()
        XCTAssertEqual(document?.grants.count, 2)
        XCTAssertEqual(document?.grants.filter(\.allowsAgentReading).count, 1)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
        XCTAssertEqual(h.budget.snapshot().count(.fileDescriptor), 0)
    }

    func testRememberedAgentReadRootWinsOverLiveBrowseOnlyRootForSameFolder() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let browseWindow = UUID()
        let browseOnly = try await h.service.prepareSelection(pickerURL: h.folder,
            windowID: browseWindow, requestID: UUID(), persistence: .sessionOnly)
        XCTAssertFalse(browseOnly.allowsAgentReading)
        _ = try await h.service.publishSelection(browseOnly)
        try await h.service.acknowledgeSelection(browseOnly)

        let consentWindow = UUID()
        let consented = try await h.service.prepareSelection(pickerURL: h.folder,
            windowID: consentWindow, requestID: UUID(), persistence: .rememberedWithAgentReading)
        _ = try await h.service.publishSelection(consented)
        try await h.service.acknowledgeSelection(consented)
        try await h.service.closeWindow(consentWindow)

        h.bookmarks.setResolution(h.folder)
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(h.folder, displayName: "selected"))
        let restoredWindow = UUID()
        let restored = try await h.service.prepareRememberedSelection(project: reference,
            windowID: restoredWindow, requestID: UUID())
        XCTAssertEqual(restored.grantID, consented.grantID)
        XCTAssertTrue(restored.allowsAgentReading)
        _ = try await h.service.publishSelection(restored)
        try await h.service.acknowledgeSelection(restored)

        try await h.service.closeWindow(restoredWindow)
        try await h.service.closeWindow(browseWindow)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
    }

    func testRestoringSameRootAndCancellingSharedCandidateKeepsBothWindowOwners() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let window = UUID(), other = UUID()
        let first = try await h.service.prepareSelection(pickerURL: h.folder, windowID: window, requestID: UUID())
        _ = try await h.service.publishSelection(first); try await h.service.acknowledgeSelection(first)
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(h.folder, displayName: "selected"))
        let same = try await h.service.prepareRememberedSelection(project: reference, windowID: window, requestID: UUID())
        _ = try await h.service.publishSelection(same); try await h.service.acknowledgeSelection(same)
        let ownLease = try await h.service.childLease(grantID: same.grantID, windowID: window)
        let candidate = try await h.service.prepareRememberedSelection(project: reference, windowID: other, requestID: UUID())
        _ = try await h.service.publishSelection(candidate)
        try await h.service.cancelSelection(requestID: candidate.requestID, windowID: other)
        try await ownLease.validate()
        XCTAssertEqual(h.bookmarks.snapshot().starts, 1)
        XCTAssertEqual(h.bookmarks.snapshot().stops, 0)
        await ownLease.close(); try await h.service.closeWindow(window)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
    }

    func testForgetDuringColdRestoreCannotPublishOldGrant() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let firstWindow = UUID()
        let first = try await h.service.prepareSelection(pickerURL: h.folder, windowID: firstWindow,
            requestID: UUID(), persistence: .rememberedWithAgentReading)
        XCTAssertTrue(first.allowsAgentReading)
        _ = try await h.service.publishSelection(first); try await h.service.acknowledgeSelection(first)
        let records = try await h.service.rememberedGrants()
        try await h.service.closeWindow(firstWindow)
        let gated = AccessGateStorage(h.storage)
        let cold = ProjectAccessService(storage: gated, bookmarks: h.bookmarks, opener: AccessRootOpener(),
            budget: h.budget, profileID: h.profileID)
        h.bookmarks.setResolution(h.folder)
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(h.folder, displayName: "selected"))
        let window = UUID()
        await gated.pauseNextLoad()
        let task = Task { try await cold.prepareRememberedSelection(project: reference, windowID: window, requestID: UUID()) }
        try await waitForPause(gated)
        try await cold.forget(records[0])
        await gated.resume()
        do { _ = try await task.value; XCTFail("Forgotten approval restored") } catch {}
        let selected = await cold.selectedGrant(windowID: window)
        XCTAssertNil(selected)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
    }

    func testStaleRememberedBookmarkDoesNotStartScopeOrReplaceSelection() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let firstWindow = UUID()
        let first = try await h.service.prepareSelection(pickerURL: h.folder, windowID: firstWindow,
            requestID: UUID(), persistence: .rememberedWithAgentReading)
        XCTAssertTrue(first.allowsAgentReading)
        _ = try await h.service.publishSelection(first); try await h.service.acknowledgeSelection(first)
        try await h.service.closeWindow(firstWindow)
        h.bookmarks.setResolution(h.folder, stale: true)
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(h.folder, displayName: "selected"))
        do { _ = try await h.service.prepareRememberedSelection(project: reference, windowID: UUID(), requestID: UUID()); XCTFail("Stale approval restored") }
        catch { XCTAssertEqual(error as? ProjectError, .rootContinuityUnproven) }
        XCTAssertEqual(h.bookmarks.snapshot().starts, 1)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
    }
}


extension ProjectAccessServiceTests {
    func testUnacknowledgedCreatorCannotBeAdoptedByAnotherWindow() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let firstWindow = UUID(), secondWindow = UUID()
        let first = try await h.service.prepareSelection(pickerURL: h.folder, windowID: firstWindow,
            requestID: UUID(), persistence: .remembered)
        _ = try await h.service.publishSelection(first)
        h.bookmarks.setResolution(h.folder)
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(h.folder, displayName: "selected"))
        do {
            _ = try await h.service.prepareRememberedSelection(project: reference, windowID: secondWindow, requestID: UUID())
            XCTFail("Rollback-capable creator was shared")
        } catch { XCTAssertEqual(error as? ProjectAccessError, .selectionInProgress) }
        do {
            _ = try await h.service.attach(grantID: first.grantID, to: secondWindow)
            XCTFail("Attach shared rollback-capable creator")
        } catch { XCTAssertEqual(error as? ProjectAccessError, .grantUnavailable) }
        try await h.service.cancelSelection(requestID: first.requestID, windowID: firstWindow)
        let selected = await h.service.selectedGrant(windowID: secondWindow)
        XCTAssertNil(selected)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
    }

    func testLiveReadOnlyRootDoesNotHideRememberedReadWriteUpgrade() async throws {
        let h = try AccessHarness(); defer { try? h.fixture.remove() }
        let date = Date()
        let legacy = try ProjectGrantRecord(id: ProjectGrantID(), ownerID: h.profileID, revision: 1,
            mode: .readOnly, bookmark: Data([1]), displayName: "selected", createdAt: date, updatedAt: date)
        let inserted = try await h.storage.replace(legacy, expecting: nil)
        XCTAssertTrue(inserted)
        h.bookmarks.setResolution(h.folder)
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(h.folder, displayName: "selected"))
        let legacyWindow = UUID(), upgradeWindow = UUID(), reopenedWindow = UUID()
        let old = try await h.service.prepareRememberedSelection(project: reference, windowID: legacyWindow, requestID: UUID())
        _ = try await h.service.publishSelection(old); try await h.service.acknowledgeSelection(old)
        let upgrade = try await h.service.prepareSelection(pickerURL: h.folder, windowID: upgradeWindow,
            requestID: UUID(), persistence: .remembered)
        _ = try await h.service.publishSelection(upgrade); try await h.service.acknowledgeSelection(upgrade)
        try await h.service.closeWindow(upgradeWindow)
        let restored = try await h.service.prepareRememberedSelection(project: reference, windowID: reopenedWindow, requestID: UUID())
        XCTAssertEqual(restored.grantID, upgrade.grantID)
        _ = try await h.service.publishSelection(restored); try await h.service.acknowledgeSelection(restored)
        let legacyLease = try await h.service.childLease(grantID: legacy.id, windowID: legacyWindow)
        try await legacyLease.validate(); await legacyLease.close()
        try await h.service.closeWindow(legacyWindow); try await h.service.closeWindow(reopenedWindow)
        XCTAssertEqual(h.budget.snapshot().count(.rootScope), 0)
    }
}
