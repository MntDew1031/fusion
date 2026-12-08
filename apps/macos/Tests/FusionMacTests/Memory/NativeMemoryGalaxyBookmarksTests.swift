import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeMemoryGalaxyBookmarksTests: XCTestCase {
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
    func start(_ url: URL) -> Bool { true }
    func stop(_ url: URL) {}
    func createReadOnly(_ url: URL) throws -> Data { readOnlyCreates += 1; return Data(url.path.utf8) }
    func createReadWrite(_ url: URL) throws -> Data { readWriteCreates += 1; return Data(url.path.utf8) }
    func resolve(_ data: Data) throws -> ProjectBookmarkResolution {
        .init(url: URL(fileURLWithPath: moved ? "/private/tmp/Moved" : String(decoding: data, as: UTF8.self)), isStale: stale)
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
    func createReadWrite(_ url: URL) throws -> Data { throw NativeMemoryGalaxyError.unsafeRoot }
    func resolve(_ data: Data) throws -> ProjectBookmarkResolution {
        if gateRestore { wait() }
        return .init(url: URL(fileURLWithPath: String(decoding: data, as: UTF8.self)), isStale: false)
    }
    func release() { condition.lock(); released = true; condition.broadcast(); condition.unlock() }
}
