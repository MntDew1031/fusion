import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeMemoryGalaxyBookmarksTests: XCTestCase {
    func testExplicitGalaxyPickerCreatesWritableRecordThatVaultCanOpen() async throws {
        let fixture = try SharedPickerFixture()
        defer { fixture.remove() }
        let profile = LocalProfileID()
        let record = try await fixture.bookmarks.rememberPickedFolder(fixture.selected,
            profile: profile, intent: fixture.bookmarks.beginIntent(profile))
        XCTAssertEqual(record.version, 2)
        XCTAssertEqual(record.path, fixture.selected.standardizedFileURL.path)
        XCTAssertEqual(fixture.scope.createdWritePaths, [fixture.selected.path])
        let access = NativeMemoryVaultAccess(bookmarks: fixture.bookmarks)
        XCTAssertEqual(access.grant(profile), record)
        let opened = try await access.vault(profile)
        XCTAssertTrue(fixture.bookmarks.writableVaults[profile]?.vault === opened)
        let saved = try XCTUnwrap(fixture.defaults.data(forKey: NativeMemoryGalaxyBookmarks.key(profile)))
        XCTAssertEqual(try JSONDecoder().decode(NativeMemoryGalaxyBookmarks.Record.self, from: saved), record)
    }

    func testExplicitVaultPickerCreatesOneRecordThatGalaxyCanOpen() async throws {
        let fixture = try SharedPickerFixture()
        defer { fixture.remove() }
        let profile = LocalProfileID()
        let access = NativeMemoryVaultAccess(bookmarks: fixture.bookmarks)
        try await access.choose(fixture.selected, profile: profile)
        let record = try XCTUnwrap(fixture.bookmarks.record(profile))
        XCTAssertEqual(record.version, 2)
        let restored = try await fixture.bookmarks.restoreURL(record, profile: profile)
        let selection = try NativeMemoryGalaxySelection.open(restored, profileID: profile, windowID: UUID())
        defer { selection.revoke() }
        let capture = try NativeMemoryGalaxySnapshotReader().capture(selection, operation: .init())
        XCTAssertEqual(capture.input.inventory.map(\.path), ["shared/Selected.md"])
        XCTAssertEqual(fixture.scope.createdWritePaths, [fixture.selected.path])
        XCTAssertEqual(fixture.scope.readOnlyCreates, 0)
    }

    func testLegacyReadRemainsReadOnlyUntilExplicitFolderSelection() async throws {
        let fixture = try SharedPickerFixture()
        defer { fixture.remove() }
        let profile = LocalProfileID()
        let old = try await fixture.bookmarks.remember(fixture.selected,
            profile: profile, intent: fixture.bookmarks.beginIntent(profile))
        let loaded = NativeMemoryGalaxyBookmarks(defaults: fixture.defaults, scope: fixture.scope)
        loaded.load(profile)
        let restored = try await loaded.restoreURL(old, profile: profile)
        XCTAssertEqual(restored.path, fixture.selected.path)
        XCTAssertEqual(loaded.pickerDirectory(profile)?.path, fixture.selected.standardizedFileURL.path)
        XCTAssertNil(NativeMemoryVaultAccess(bookmarks: loaded).grant(profile))
        XCTAssertEqual(fixture.scope.readWriteCreates, 0, "Loading, restoring and presenting a picker hint must not migrate v1")
        let selection = try NativeMemoryGalaxySelection.open(restored, profileID: profile, windowID: UUID())
        defer { selection.revoke() }
        XCTAssertEqual(try NativeMemoryGalaxySnapshotReader().capture(selection, operation: .init()).input.inventory.count, 1)
        let upgraded = try await loaded.rememberPickedFolder(fixture.selected,
            profile: profile, intent: loaded.beginIntent(profile))
        XCTAssertEqual(upgraded.version, 2)
        XCTAssertNotEqual(upgraded.id, old.id)
        XCTAssertEqual(fixture.scope.createdWritePaths, [fixture.selected.path])
        XCTAssertThrowsError(try loaded.requireCurrent(old, profile: profile))
    }

    func testSameFolderWritableSelectionRetainsRecordEditorLeaseAndRevision() async throws {
        let fixture = try SharedPickerFixture()
        defer { fixture.remove() }
        let profile = LocalProfileID()
        let access = NativeMemoryVaultAccess(bookmarks: fixture.bookmarks)
        try await access.choose(fixture.selected, profile: profile)
        let first = try XCTUnwrap(fixture.bookmarks.record(profile))
        let opened = try await access.vault(profile)
        let lease = try XCTUnwrap(fixture.bookmarks.writableVaults[profile]?.lease)
        let owner = NSObject()
        var invalidations = 0
        _ = try fixture.bookmarks.observe(first, owner: owner) { invalidations += 1 }
        let revision = fixture.bookmarks.revisions[profile]
        let reselected = try await fixture.bookmarks.rememberPickedFolder(fixture.selected,
            profile: profile, intent: fixture.bookmarks.beginIntent(profile))
        XCTAssertEqual(reselected, first)
        try await access.choose(fixture.selected, profile: profile)
        let reopened = try await access.vault(profile)
        XCTAssertTrue(reopened === opened)
        XCTAssertNoThrow(try lease.active {})
        XCTAssertEqual(invalidations, 0)
        XCTAssertEqual(fixture.bookmarks.revisions[profile], revision)
        XCTAssertEqual(fixture.scope.readWriteCreates, 1)
    }

    func testRetainedSameFolderGrantCanRetryFailedEditorLoadAndKeepDraft() async throws {
        let fixture = try SharedPickerFixture()
        defer { fixture.remove() }
        let profile = LocalProfileID()
        let record = try await fixture.bookmarks.rememberPickedFolder(fixture.selected,
            profile: profile, intent: fixture.bookmarks.beginIntent(profile))
        let revision = fixture.bookmarks.revisions[profile]
        let lease = NativeMemoryVault.Lease()
        let opened = try NativeMemoryVault(url: fixture.selected, lease: lease,
            importWitnessDirectory: fixture.root.appendingPathComponent("SyntheticWitnesses"))
        fixture.bookmarks.writableVaults[profile] = (record.id, opened, lease)
        let metadata = fixture.selected.appendingPathComponent(".fusion-native-vault", isDirectory: true)
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: false)
        let config = metadata.appendingPathComponent("configuration.json")
        try Data("invalid synthetic configuration".utf8).write(to: config)
        let access = NativeMemoryVaultAccess(bookmarks: fixture.bookmarks)
        let editor = NativeMemoryVaultEditorState()
        editor.strandedDraft = "keep this synthetic draft"
        do { try await editor.loadVault(access, profile: profile); XCTFail("Invalid configuration loaded") }
        catch {}
        XCTAssertNil(editor.vault)

        try JSONEncoder().encode(NativeMemoryVault.Configuration()).write(to: config)
        try await access.choose(fixture.selected, profile: profile)
        XCTAssertEqual(fixture.bookmarks.record(profile), record)
        XCTAssertEqual(fixture.bookmarks.revisions[profile], revision)
        try await editor.loadVault(access, profile: profile)
        XCTAssertTrue(editor.vault === opened, "The failed loaded identifier must not suppress a retry")
        XCTAssertEqual(editor.entries.filter { !$0.isFolder }.map(\.path), ["shared/Selected.md"])
        XCTAssertEqual(editor.strandedDraft, "keep this synthetic draft")
        XCTAssertNoThrow(try lease.active {})
    }

    func testStaleSameFolderGrantRefreshesOnlyAfterExplicitSelection() async throws {
        let fixture = try SharedPickerFixture()
        defer { fixture.remove() }
        let profile = LocalProfileID()
        let first = try await fixture.bookmarks.rememberPickedFolder(fixture.selected,
            profile: profile, intent: fixture.bookmarks.beginIntent(profile))
        fixture.scope.stale = true
        do { _ = try await fixture.bookmarks.restoreURL(first, profile: profile); XCTFail("Stale grant restored") } catch {}
        XCTAssertEqual(fixture.scope.readWriteCreates, 1)
        let refreshed = try await fixture.bookmarks.rememberPickedFolder(fixture.selected,
            profile: profile, intent: fixture.bookmarks.beginIntent(profile))
        XCTAssertNotEqual(refreshed.id, first.id)
        XCTAssertEqual(fixture.scope.createdWritePaths, [fixture.selected.path, fixture.selected.path])
    }

    func testDifferentExplicitSelectionNeverKeepsOrCreatesAncestorAuthority() async throws {
        let fixture = try SharedPickerFixture()
        defer { fixture.remove() }
        let profile = LocalProfileID()
        let access = NativeMemoryVaultAccess(bookmarks: fixture.bookmarks)
        try await access.choose(fixture.root, profile: profile)
        let ancestor = try XCTUnwrap(fixture.bookmarks.record(profile))
        let lease = try XCTUnwrap(fixture.bookmarks.writableVaults[profile]?.lease)
        fixture.scope.createdWritePaths.removeAll()
        let selected = try await fixture.bookmarks.rememberPickedFolder(fixture.selected,
            profile: profile, intent: fixture.bookmarks.beginIntent(profile))
        XCTAssertEqual(selected.path, fixture.selected.standardizedFileURL.path)
        XCTAssertEqual(fixture.scope.createdWritePaths, [fixture.selected.path])
        XCTAssertThrowsError(try fixture.bookmarks.requireCurrent(ancestor, profile: profile))
        XCTAssertThrowsError(try lease.active {})
        let restarted = NativeMemoryGalaxyBookmarks(defaults: fixture.defaults, scope: fixture.scope)
        restarted.load(profile)
        XCTAssertEqual(restarted.record(profile), selected)
        let resolved = try await restarted.restoreURL(selected, profile: profile)
        XCTAssertEqual(resolved.path, fixture.selected.path)
        let selection = try NativeMemoryGalaxySelection.open(resolved, profileID: profile, windowID: UUID())
        defer { selection.revoke() }
        XCTAssertEqual(try NativeMemoryGalaxySnapshotReader().capture(selection, operation: .init()).input.inventory.map(\.path),
            ["shared/Selected.md"], "A sibling or ancestor note must never enter the selected root")
    }

    func testForgetDuringSameFolderGrantCheckRejectsLatePickerCompletion() async throws {
        let name = "fusion.memory-picker-race.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let entered = expectation(description: "same-folder bookmark resolution entered")
        let scope = GalaxyBookmarkGate(entered: entered, gateRestore: true)
        let store = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: scope)
        let profile = LocalProfileID()
        let url = URL(fileURLWithPath: "/private/tmp/Synthetic Same Folder")
        _ = try await store.rememberPickedFolder(url, profile: profile, intent: store.beginIntent(profile))
        let intent = store.beginIntent(profile)
        let pending = Task { try await store.rememberPickedFolder(url, profile: profile, intent: intent) }
        await fulfillment(of: [entered], timeout: 5)
        store.forget(profile)
        scope.release()
        do { _ = try await pending.value; XCTFail("Forgotten same-folder grant was republished") }
        catch { XCTAssertEqual(error as? NativeMemoryGalaxyError, .cancelled) }
        XCTAssertNil(store.record(profile))
        XCTAssertNil(defaults.object(forKey: NativeMemoryGalaxyBookmarks.key(profile)))
    }

    func testContentChangePublishesOnlyForCurrentVaultSelection() async throws {
        let name = "fusion.galaxy321.test.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: GalaxyBookmarkFixtureScope())
        let profile = LocalProfileID()
        store.load(profile)
        let old = try await store.remember(URL(fileURLWithPath: "/private/tmp/Old Synthetic Vault"),
            profile: profile, intent: store.beginIntent(profile), writable: true)
        store.noteDidChange(in: old)
        XCTAssertEqual(store.contentRevisions[profile], 1)
        let current = try await store.remember(URL(fileURLWithPath: "/private/tmp/New Synthetic Vault"),
            profile: profile, intent: store.beginIntent(profile), writable: true)
        store.noteDidChange(in: old)
        XCTAssertEqual(store.contentRevisions[profile], 1)
        store.noteDidChange(in: current)
        XCTAssertEqual(store.contentRevisions[profile], 2)
        store.forget(profile)
        store.noteDidChange(in: current)
        XCTAssertEqual(store.contentRevisions[profile], 2)
    }

    func testReadOnlyBookmarkRoundTripAndForgetAreProfileScoped() async throws {
        let name = "fusion.galaxy260.test.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let scope = GalaxyBookmarkFixtureScope()
        let first = LocalProfileID(), second = LocalProfileID()
        let url = URL(fileURLWithPath: "/private/tmp/Markdown Vault")
        let store = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: scope)
        store.load(first); store.load(second)
        let intent = store.beginIntent(first)
        let record = try await store.remember(url, profile: first, intent: intent)
        XCTAssertEqual(scope.readOnlyCreates, 1)
        XCTAssertEqual(scope.readWriteCreates, 0)
        XCTAssertNil(store.record(second))
        let restarted = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: scope)
        restarted.load(first); restarted.load(second)
        XCTAssertEqual(restarted.record(first)?.id, record.id)
        let restored = try await restarted.restoreURL(record, profile: first)
        XCTAssertEqual(restored, url)
        XCTAssertNil(restarted.record(second))
        restarted.forget(first)
        XCTAssertFalse(restarted.hasSavedVault(first))
        XCTAssertThrowsError(try restarted.requireCurrent(record, profile: first))
        let fresh = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: scope)
        fresh.load(first)
        XCTAssertFalse(fresh.hasSavedVault(first))
        XCTAssertEqual(scope.readWriteCreates, 0)
    }

    func testForgetDuringBookmarkCreationOrResolutionRejectsLateCompletion() async throws {
        for restore in [false, true] {
            let name = "fusion.galaxy260.test.\(UUID())"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let entered = expectation(description: "bookmark operation entered")
            let scope = GalaxyBookmarkGate(entered: entered, gateRestore: restore)
            let profile = LocalProfileID()
            let store = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: scope)
            store.load(profile)
            let url = URL(fileURLWithPath: "/private/tmp/Synthetic Vault")
            let record = restore ? try await store.remember(url, profile: profile, intent: store.beginIntent(profile)) : nil
            let intent = store.beginIntent(profile)
            let pending = Task {
                if let record { _ = try await store.restoreURL(record, profile: profile) }
                else { _ = try await store.remember(url, profile: profile, intent: intent) }
            }
            await fulfillment(of: [entered], timeout: 5)
            store.forget(profile)
            scope.release()
            do { try await pending.value; XCTFail("Forgotten bookmark operation published") }
            catch { XCTAssertEqual(error as? NativeMemoryGalaxyError, .cancelled) }
            XCTAssertNil(defaults.object(forKey: NativeMemoryGalaxyBookmarks.key(profile)))
            XCTAssertFalse(store.hasSavedVault(profile))
        }
    }

    func testStaleMovedAndForeignBookmarksNeverRestoreAuthority() async throws {
        let name = "fusion.galaxy260.test.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let scope = GalaxyBookmarkFixtureScope()
        let store = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: scope)
        let profile = LocalProfileID(), foreign = LocalProfileID()
        store.load(profile)
        let record = try await store.remember(URL(fileURLWithPath: "/private/tmp/Vault"), profile: profile, intent: store.beginIntent(profile))
        scope.stale = true
        do { _ = try await store.restoreURL(record, profile: profile); XCTFail("Stale bookmark restored") } catch {}
        scope.stale = false; scope.moved = true
        do { _ = try await store.restoreURL(record, profile: profile); XCTFail("Moved bookmark restored") } catch {}
        do { _ = try await store.restoreURL(record, profile: foreign); XCTFail("Foreign bookmark restored") } catch {}
        XCTAssertEqual(store.record(profile)?.id, record.id, "Failure retains the saved choice for explicit Choose or Forget")
    }

    func testNewIntentAndForgetInvalidateOldPickerAndCorruptRecordIsVisible() async throws {
        let name = "fusion.galaxy260.test.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let scope = GalaxyBookmarkFixtureScope()
        let store = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: scope)
        let profile = LocalProfileID(); store.load(profile)
        let old = store.beginIntent(profile)
        _ = store.beginIntent(profile)
        do { _ = try await store.remember(URL(fileURLWithPath: "/private/tmp/Old"), profile: profile, intent: old); XCTFail("Old picker saved") } catch {}
        let pending = store.beginIntent(profile); store.forget(profile)
        do { _ = try await store.remember(URL(fileURLWithPath: "/private/tmp/Old"), profile: profile, intent: pending); XCTFail("Forgotten picker saved") } catch {}
        defaults.set(Data("corrupt".utf8), forKey: NativeMemoryGalaxyBookmarks.key(profile))
        let reload = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: scope); reload.load(profile)
        XCTAssertTrue(reload.hasSavedVault(profile))
        XCTAssertTrue(reload.isUnavailable(profile))
        XCTAssertNil(reload.record(profile))
        reload.forget(profile)
        XCTAssertFalse(reload.hasSavedVault(profile))
    }
}

private final class GalaxyBookmarkFixtureScope: SecurityScopedBookmarking, @unchecked Sendable {
    var stale = false, moved = false
    private(set) var readOnlyCreates = 0, readWriteCreates = 0
    var createdWritePaths: [String] = []
    func start(_ url: URL) -> Bool { true }
    func stop(_ url: URL) {}
    func createReadOnly(_ url: URL) throws -> Data { readOnlyCreates += 1; return Data(url.path.utf8) }
    func createReadWrite(_ url: URL) throws -> Data {
        readWriteCreates += 1; createdWritePaths.append(url.path)
        return Data(url.path.utf8)
    }
    func resolve(_ data: Data) throws -> ProjectBookmarkResolution {
        .init(url: URL(fileURLWithPath: moved ? "/private/tmp/Moved" : String(decoding: data, as: UTF8.self)), isStale: stale)
    }
}

@MainActor private struct SharedPickerFixture {
    let root: URL
    let selected: URL
    let suite: String
    let defaults: UserDefaults
    let scope: GalaxyBookmarkFixtureScope
    let bookmarks: NativeMemoryGalaxyBookmarks

    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/fusion-memory-picker-\(UUID())", isDirectory: true)
        selected = root.appendingPathComponent("Selected", isDirectory: true)
        suite = "fusion.memory-picker.\(UUID())"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        scope = GalaxyBookmarkFixtureScope()
        bookmarks = NativeMemoryGalaxyBookmarks(defaults: defaults, scope: scope)
        try FileManager.default.createDirectory(at: selected.appendingPathComponent("shared"), withIntermediateDirectories: true)
        try Data("selected synthetic note".utf8).write(to: selected.appendingPathComponent("shared/Selected.md"))
        try Data("outside synthetic note".utf8).write(to: root.appendingPathComponent("Outside.md"))
    }

    func remove() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
}

private final class GalaxyBookmarkGate: SecurityScopedBookmarking, @unchecked Sendable {
    private let condition = NSCondition()
    private var released = false
    private let entered: XCTestExpectation
    private let gateRestore: Bool
    init(entered: XCTestExpectation, gateRestore: Bool) { self.entered = entered; self.gateRestore = gateRestore }
    func start(_ url: URL) -> Bool { true }
    func stop(_ url: URL) {}
    private func wait() {
        condition.lock(); entered.fulfill()
        while !released { condition.wait() }
        condition.unlock()
    }
    func createReadOnly(_ url: URL) throws -> Data {
        if !gateRestore { wait() }
        return Data(url.path.utf8)
    }
    func createReadWrite(_ url: URL) throws -> Data {
        guard gateRestore else { throw NativeMemoryGalaxyError.unsafeRoot }
        return Data(url.path.utf8)
    }
    func resolve(_ data: Data) throws -> ProjectBookmarkResolution {
        if gateRestore { wait() }
        return .init(url: URL(fileURLWithPath: String(decoding: data, as: UTF8.self)), isStale: false)
    }
    func release() { condition.lock(); released = true; condition.broadcast(); condition.unlock() }
}
