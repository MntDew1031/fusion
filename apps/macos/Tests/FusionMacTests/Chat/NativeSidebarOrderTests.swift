import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeSidebarOrderTests: XCTestCase {
    private func project(_ name: String) throws -> NativeChatProjectReference {
        try XCTUnwrap(.forFolder(URL(fileURLWithPath: "/tmp/sidebar-order/\(name)"), displayName: name))
    }

    func testSelectingAProjectNeverMovesIt() throws {
        let first = try project("first"), second = try project("second"), third = try project("third")
        let threads = try [first, second, third].map { try NativeChatThreadRecord(project: $0) }
        let expected = [first.key, second.key, third.key]
        for selected in [nil, first, second, third] {
            XCTAssertEqual(NativeChatProjectGroup.groups(threads: threads, selected: selected).map(\.id), expected,
                           "Selecting \(selected?.displayName ?? "nothing") changed the order")
        }
    }

    func testOpeningAndChangingAChatNeverMovesIt() async throws {
        let owner = LocalProfileID()
        let clock = SidebarOrderClock()
        let library = NativeChatLibraryService(ownerID: owner, profile: SidebarOrderProfile(owner),
            storage: NativeChatThreadMemoryStorage(), now: { clock.now() })
        await library.load()
        let a = try await library.createThread(project: try project("a")); clock.advance()
        let b = try await library.createThread(project: try project("b")); clock.advance()
        let c = try await library.createThread(); clock.advance()
        let workspace = WorkspaceStore(makeChatRuntime: { SidebarOrderRuntime() })
        workspace.bindChatLibrary(library)
        let expected = [c.id, b.id, a.id]
        XCTAssertEqual(workspace.recentChats.map(\.id), expected, "New chats start at the top")

        workspace.selectChat(threadID: a.id)
        XCTAssertEqual(workspace.recentChats.map(\.id), expected)
        _ = try await library.rename(threadID: a.id, expectedRevision: a.revision, title: "Changed last")
        XCTAssertEqual(library.recentThreads.first?.id, a.id, "The rename must be the latest change")
        XCTAssertEqual(workspace.recentChats.map(\.id), expected, "A change moved the chat")
        XCTAssertEqual(NativeChatProjectGroup.groups(threads: workspace.recentChats, selected: a.project).map(\.id),
                       [b, a].compactMap { $0.project?.key })
    }

    func testOrderSurvivesRestartSearchAndArchiving() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("library")
        let file = fixture.root.appendingPathComponent("sidebar/order.json")
        let owner = LocalProfileID(), clock = SidebarOrderClock()
        // One profile, as on a real Mac: change numbers must keep rising after a restart.
        let profile = SidebarOrderProfile(owner)
        func open() async throws -> NativeChatLibraryService {
            let library = NativeChatLibraryService(ownerID: owner, profile: profile,
                storage: NativeChatFolderThreadStorage(rootURL: root, owner: owner),
                sidebarOrder: NativeSidebarOrderStore(fileURL: file), now: { clock.now() })
            await library.load()
            XCTAssertTrue(library.isReady)
            return library
        }
        var ids: [UUID] = []
        let projects = try ["c", "b", "a"].map { try project($0).key }
        do {
            // Released before the restart: a library holds its folder while it is open.
            let library = try await open()
            for name in ["a", "b", "c"] {
                ids.insert(try await library.createThread(project: try project(name)).id, at: 0); clock.advance()
            }
            let oldest = try XCTUnwrap(library.thread(id: ids[2]))
            _ = try await library.rename(threadID: oldest.id, expectedRevision: oldest.revision, title: "Changed last")
            XCTAssertEqual(library.sidebarOrder.order.projects, projects)
        }

        let reopened = try await open()
        let workspace = WorkspaceStore(makeChatRuntime: { SidebarOrderRuntime() })
        workspace.bindChatLibrary(reopened)
        XCTAssertEqual(reopened.recentThreads.first?.id, ids[2])
        XCTAssertEqual(workspace.recentChats.map(\.id), ids)
        XCTAssertEqual(reopened.sidebarOrder.order.projects, projects)

        workspace.chatSearchQuery = "New Chat"
        XCTAssertEqual(workspace.recentChats.map(\.id), [ids[0], ids[1]])
        workspace.chatSearchQuery = ""
        for id in [ids[2], ids[1]] {
            let revision = try XCTUnwrap(reopened.thread(id: id)?.revision)
            try await reopened.setListFlag(threadID: id, revision: revision, flag: .archived, value: true)
        }
        XCTAssertEqual(workspace.recentChats.map(\.id), [ids[0]])
        workspace.showsArchivedChats = true
        XCTAssertEqual(workspace.recentChats.map(\.id), [ids[1], ids[2]], "Archived chats keep the same order")
        let revision = try XCTUnwrap(reopened.thread(id: ids[1])?.revision)
        try await reopened.setListFlag(threadID: ids[1], revision: revision, flag: .archived, value: false)
        workspace.showsArchivedChats = false
        XCTAssertEqual(workspace.recentChats.map(\.id), [ids[0], ids[1]], "A restored chat returns to its place")
    }

    func testMovingChangesOnlyTheMovedItem() throws {
        let a = UUID(), b = UUID(), c = UUID(), hidden = UUID()
        var order = NativeSidebarOrder(projects: ["x", "y", "z"], chats: [a, hidden, b, c])
        order.move(.chat(c), to: .chat(a), after: false)
        XCTAssertEqual(order.chats, [c, a, hidden, b])
        order.move(.chat(c), to: .chat(b), after: true)
        XCTAssertEqual(order.chats, [a, hidden, b, c])
        order.move(.project("x"), to: .project("y"), after: true)
        XCTAssertEqual(order.projects, ["y", "x", "z"])
        let before = order
        order.move(.project("x"), to: .chat(a), after: true)
        order.move(.chat(a), to: .chat(UUID()), after: true)
        order.move(.chat(a), to: .chat(a), after: true)
        XCTAssertEqual(order, before)
    }

    func testTheLandingLineShowsWhereTheItemGoes() throws {
        let items = (0..<3).map { SidebarItem.project("\($0)") }
        // The middle Project is open, so its block is taller.
        let rows = zip(items, [CGRect(x: 0, y: 0, width: 200, height: 32), .init(x: 0, y: 32, width: 200, height: 96),
                               .init(x: 0, y: 128, width: 200, height: 32)]).map { ($0, $1) }
        func landing(_ item: Int, _ y: CGFloat, x: CGFloat = 50) -> SidebarReorder.Landing? {
            SidebarReorder.landing(for: items[item], at: CGPoint(x: x, y: y), rows: rows)
        }
        XCTAssertEqual(landing(2, 4), .init(target: items[0], after: false, line: .init(x: 0, y: 0, width: 200, height: 0)))
        XCTAssertEqual(landing(2, 40), .init(target: items[0], after: true, line: .init(x: 0, y: 32, width: 200, height: 0)))
        XCTAssertEqual(landing(0, 155), .init(target: items[2], after: true, line: .init(x: 0, y: 160, width: 200, height: 0)))
        XCTAssertNil(landing(0, 20), "It would stay where it is")
        XCTAssertNil(landing(0, 60), "It would stay where it is")
        XCTAssertNil(landing(0, 400), "The pointer left the list")
        XCTAssertNil(landing(0, 155, x: 500), "The pointer left the sidebar")
    }

    func testAnOlderLibraryOpensAndReordersWithoutChangingItsFiles() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("library")
        let file = root.appendingPathComponent("sidebar/order.json")
        let owner = LocalProfileID(), profile = SidebarOrderProfile(owner)
        func files() throws -> [String: Data] {
            var found: [String: Data] = [:]
            for path in try FileManager.default.subpathsOfDirectory(atPath: root.path) where !path.hasPrefix("sidebar") {
                var isFolder: ObjCBool = false
                let url = root.appendingPathComponent(path)
                if FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), !isFolder.boolValue {
                    found[path] = try Data(contentsOf: url)
                }
            }
            return found
        }
        do {
            let older = NativeChatLibraryService(ownerID: owner, profile: profile,
                storage: NativeChatFolderThreadStorage(rootURL: root, owner: owner))
            await older.load()
            for name in ["a", "b"] { _ = try await older.createThread(project: try project(name)) }
        }
        let before = try files()
        XCTAssertFalse(before.isEmpty)
        let library = NativeChatLibraryService(ownerID: owner, profile: profile,
            storage: NativeChatFolderThreadStorage(rootURL: root, owner: owner), sidebarOrder: NativeSidebarOrderStore(fileURL: file))
        await library.load()
        XCTAssertEqual(library.sidebarOrder.order.chats, library.recentThreads.map(\.id), "It starts in the order the user last saw")
        let chats = library.sidebarOrder.order.chats, projects = library.sidebarOrder.order.projects
        library.sidebarOrder.update {
            $0.move(.chat(chats[0]), to: .chat(chats[1]), after: true)
            $0.move(.project(projects[0]), to: .project(projects[1]), after: true)
        }
        XCTAssertEqual(NativeSidebarOrderStore(fileURL: file).order.chats, chats.reversed())
        XCTAssertEqual(try files(), before, "Putting chats in order must not touch the chat library")
    }

    func testAProjectStaysListedUntilItIsRemoved() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let root = fixture.root.appendingPathComponent("library"), file = fixture.root.appendingPathComponent("sidebar/order.json")
        let owner = LocalProfileID(), profile = SidebarOrderProfile(owner)
        let empty = try project("empty"), pinned = try project("pinned"), archived = try project("archived"), chatty = try project("chatty")
        func open() async throws -> NativeChatLibraryService {
            let library = NativeChatLibraryService(ownerID: owner, profile: profile,
                storage: NativeChatFolderThreadStorage(rootURL: root, owner: owner), sidebarOrder: NativeSidebarOrderStore(fileURL: file))
            await library.load()
            XCTAssertTrue(library.isReady)
            return library
        }
        func listed(_ library: NativeChatLibraryService, search: String = "") -> [String] {
            let order = library.sidebarOrder.order
            let threads = library.search(search).filter { !library.archivedChatIDs.contains($0.id) }
            return SidebarRows(threads: order.sorted(threads), projectOrder: order.projects, knownProjects: order.listedProjects,
                pinnedIDs: library.pinnedChatIDs, selectedProject: search.isEmpty ? nil : empty, hasSearchQuery: !search.isEmpty)
                .projectGroups.map(\.project.displayName)
        }
        let expected = ["chatty", "archived", "pinned", "empty"]
        do {
            let library = try await open()
            library.sidebarOrder.update { $0.admit(empty) }
            let pin = try await library.createThread(project: pinned)
            try await library.setListFlag(threadID: pin.id, revision: pin.revision, flag: .pinned, value: true)
            let old = try await library.createThread(project: archived)
            try await library.setListFlag(threadID: old.id, revision: old.revision, flag: .archived, value: true)
            let chat = try await library.createThread(project: chatty)
            _ = try await library.rename(threadID: chat.id, expectedRevision: chat.revision, title: "Kite plans")
            XCTAssertEqual(listed(library), expected)
        }
        do {
            let library = try await open()
            XCTAssertEqual(listed(library), expected, "After a restart")
            XCTAssertEqual(listed(library, search: "kite"), ["chatty"], "A search shows only Projects with matches")
            XCTAssertEqual(listed(library, search: "nothing like this"), [])
            library.sidebarOrder.update { $0.finishRemoval(projectKey: archived.key) }
            _ = try await library.createThread()
            XCTAssertEqual(listed(library), ["chatty", "pinned", "empty"], "Its archived chats do not bring it back")
        }
        let library = try await open()
        XCTAssertEqual(listed(library), ["chatty", "pinned", "empty"])
    }

    func testAnUnreadableOrderFileIsKept() throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let folder = fixture.root.appendingPathComponent("sidebar"), file = folder.appendingPathComponent("order.json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let thread = try NativeChatThreadRecord(project: try project("a"))
        for (count, damaged) in ["{\"projects\":", "{\"removed\":{\"x\":7}}"].enumerated() {
            try Data(damaged.utf8).write(to: file)
            let store = NativeSidebarOrderStore(fileURL: file)
            XCTAssertEqual(store.order, .init())
            store.update { $0.admit([thread]) }
            XCTAssertEqual(NativeSidebarOrderStore(fileURL: file).order.chats, [thread.id])
            let kept = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix("order-unreadable-") }
            XCTAssertEqual(kept.count, count + 1)
            XCTAssertTrue(try kept.contains { try Data(contentsOf: $0) == Data(damaged.utf8) })
        }
    }

    func testAnUnreadableOrderFileThatCannotMoveIsNotOverwritten() throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let folder = fixture.root.appendingPathComponent("locked"), file = folder.appendingPathComponent("order.json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("damaged".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        let store = NativeSidebarOrderStore(fileURL: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        store.update { $0.chats = [UUID()] }
        XCTAssertEqual(try Data(contentsOf: file), Data("damaged".utf8))
    }
}

private final class SidebarOrderClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 2_000_000_000)
    func now() -> Date { lock.withLock { value } }
    func advance() { lock.withLock { value += 1 } }
}

actor SidebarOrderProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}

actor SidebarOrderRuntime: LegacyPreparedTestRuntime {
    nonisolated func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func cancel(requestID: String) {}
}
