#if DEBUG && !FUSION_RELEASE_BUILD
import Foundation
import FusionCore
import Observation
import XCTest
@testable import FusionMac

@MainActor final class NativeMacWorkspaceCatalogTests: XCTestCase {
    func testCatalogIncludesOnlyCurrentSharedOwnerFoldersAndLocalChats() async throws {
        let fixture = try Fixture()
        let other = try fixture.project("Other"), foreign = try fixture.project("Foreign", owner: LocalProfileID())
        let local = fixture.head(project: fixture.project.reference)
        var incoming = fixture.head(project: fixture.project.reference); incoming.madeElsewhere = true
        let archived = fixture.head(project: fixture.project.reference, archived: true)
        var projectless = fixture.head(project: nil)
        projectless.madeElsewhere = nil
        let otherChat = fixture.head(project: other.reference)
        let foreignChat = fixture.head(project: fixture.project.reference, owner: LocalProfileID())
        fixture.sources = .init(profile: fixture.owner, projects: [fixture.project, other, foreign],
            chatHeads: [local, incoming, archived, projectless, otherChat, foreignChat],
            activityByThreadID: [local.id: .running, projectless.id: .needsApproval])
        fixture.choices += [.init(id: fixture.id(other), name: "Other", isAllowed: true),
                            .init(id: fixture.id(foreign), name: "Foreign", isAllowed: true)]
        let adapter = fixture.adapter()
        let choices = try await adapter.projects()
        XCTAssertEqual(choices.first?.isAllowed, true)
        XCTAssertEqual(choices.last?.isAllowed, false)
        let loaded = await adapter.library.load(Set(fixture.choices.map(\.id)))
        let sources = try XCTUnwrap(loaded)
        XCTAssertEqual(sources.projects.map { $0.grant.id }, [fixture.project.grant.id])
        XCTAssertEqual(sources.chatHeads.map(\.id), [local.id])
        XCTAssertEqual(sources.activityByThreadID, [local.id: .running])
        XCTAssertNil(adapter.library.historyVersion?(projectless.id))
        XCTAssertNil(adapter.library.historyVersion?(incoming.id))
        XCTAssertNil(adapter.library.historyVersion?(foreignChat.id))
    }

    func testProjectlessHistoryRechecksItsOriginAndScopeAroundTheRead() async throws {
        let fixture = try Fixture()
        let known = fixture.head(project: nil)
        fixture.shared = []
        fixture.choices = []
        fixture.sources = .init(profile: fixture.owner, projects: [], chatHeads: [known], activityByThreadID: [:])
        fixture.page = .init(chunk: try .init(id: known.id, title: "Unfiled sample", project: nil),
                             earlier: nil, hasNewerMessages: false)
        let adapter = fixture.adapter()
        let sources = await adapter.library.load([])
        XCTAssertEqual(sources?.chatHeads.map(\.id), [known.id])
        let version = try XCTUnwrap(adapter.library.historyVersion?(known.id))
        let read = try XCTUnwrap(adapter.library.readHistory)
        let result = try await read(known.id, version, nil)
        XCTAssertEqual(result, fixture.page)

        fixture.onHistory = {
            var nowUnknown = known
            nowUnknown.madeElsewhere = nil
            fixture.sources = .init(profile: fixture.owner, projects: [], chatHeads: [nowUnknown], activityByThreadID: [:])
        }
        do {
            _ = try await read(known.id, version, nil)
            XCTFail("A changed origin must withdraw projectless history")
        } catch NativeChatLibraryServiceError.staleSelection { }
        XCTAssertNil(adapter.library.historyVersion?(known.id))

        fixture.onHistory = nil
        fixture.sources = .init(profile: fixture.owner, projects: [], chatHeads: [known], activityByThreadID: [:])
        _ = await adapter.library.load([])
        fixture.current = false
        XCTAssertNil(adapter.library.historyVersion?(known.id))
        do {
            _ = try await read(known.id, version, nil)
            XCTFail("History must disappear when its pair scope closes")
        } catch NativeChatLibraryServiceError.staleSelection { }
    }

    func testOwnerAndShareChangesDuringCatalogReadsDiscardResults() async throws {
        let fixture = try Fixture()
        let adapter = fixture.adapter()
        fixture.onSources = { fixture.current = false }
        let stale = await adapter.library.load(fixture.shared)
        XCTAssertNil(stale)
        XCTAssertFalse(adapter.library.isReady())
        fixture.current = true
        fixture.onSources = { fixture.shared = [] }
        let revoked = await adapter.library.load([fixture.id(fixture.project)])
        XCTAssertTrue(try XCTUnwrap(revoked).chatHeads.isEmpty)
        XCTAssertTrue(try XCTUnwrap(revoked).projects.isEmpty)
        fixture.onSources = nil
        fixture.shared = [fixture.id(fixture.project)]
        fixture.sources = .init(profile: LocalProfileID(), projects: [fixture.project],
            chatHeads: fixture.sources.chatHeads, activityByThreadID: [:])
        let wrongOwner = await adapter.library.load(fixture.shared)
        XCTAssertNil(wrongOwner)
    }

    func testHistoryChecksAuthorityBeforeAndAfterReadingWithoutChangingThePage() async throws {
        let fixture = try Fixture()
        let thread = try XCTUnwrap(fixture.sources.chatHeads.first)
        let page = try fixture.page(thread.id)
        fixture.page = page
        let adapter = fixture.adapter()
        _ = await adapter.library.load(fixture.shared)
        let version = try XCTUnwrap(adapter.library.historyVersion?(thread.id))
        let reader = try XCTUnwrap(adapter.library.readHistory)
        let result = try await reader(thread.id, version, nil)
        XCTAssertEqual(result, page)
        XCTAssertEqual(fixture.historyReads, 1)

        fixture.shared = []
        XCTAssertNil(adapter.library.historyVersion?(thread.id))
        do { _ = try await reader(thread.id, version, nil); XCTFail("Unshared history was admitted") }
        catch {}
        XCTAssertEqual(fixture.historyReads, 1)

        fixture.shared = [fixture.id(fixture.project)]
        _ = await adapter.library.load(fixture.shared)
        fixture.onHistory = { fixture.shared = [] }
        do { _ = try await reader(thread.id, version, nil); XCTFail("History escaped after unsharing") }
        catch {}
        XCTAssertEqual(fixture.historyReads, 2)
    }

    func testReadingOneFolderKeepsAnotherSharedFoldersHistoryAvailable() async throws {
        let fixture = try Fixture()
        let other = try fixture.project("Other")
        let thread = try XCTUnwrap(fixture.sources.chatHeads.first)
        let otherThread = fixture.head(project: other.reference)
        fixture.shared.insert(fixture.id(other))
        fixture.choices.append(.init(id: fixture.id(other), name: "Other", isAllowed: true))
        fixture.sources = .init(profile: fixture.owner, projects: [fixture.project, other],
            chatHeads: [thread, otherThread], activityByThreadID: [:])
        fixture.page = try fixture.page(thread.id)
        let adapter = fixture.adapter()
        _ = await adapter.library.load(fixture.shared)
        let version = try XCTUnwrap(adapter.library.historyVersion?(thread.id))
        let read = try XCTUnwrap(adapter.library.readHistory)
        _ = try await read(thread.id, version, nil)
        XCTAssertNotNil(adapter.library.historyVersion?(otherThread.id))
    }

    func testHistoryRejectsChangedGrantScopeAndVersionAcrossRead() async throws {
        for mutation in 0..<4 {
            let fixture = try Fixture()
            let thread = try XCTUnwrap(fixture.sources.chatHeads.first)
            let replacement = try fixture.project("Sample", grantID: fixture.project.grant.id, revision: 2)
            fixture.page = try fixture.page(thread.id)
            let adapter = fixture.adapter()
            _ = await adapter.library.load(fixture.shared)
            let version = try XCTUnwrap(adapter.library.historyVersion?(thread.id))
            fixture.onHistory = {
                switch mutation {
                case 0: fixture.current = false
                case 1: fixture.version = .init(lifecycle: UUID(), revision: 1)
                case 2:
                    fixture.sources = .init(profile: fixture.owner, projects: [],
                        chatHeads: fixture.sources.chatHeads, activityByThreadID: [:])
                default:
                    fixture.sources = .init(profile: fixture.owner, projects: [replacement],
                        chatHeads: fixture.sources.chatHeads, activityByThreadID: [:])
                }
            }
            let reader = try XCTUnwrap(adapter.library.readHistory)
            do { _ = try await reader(thread.id, version, nil); XCTFail("Stale history escaped: \(mutation)") }
            catch {}
        }
    }

    func testDuplicateHeadsAndIneligibleProjectsNeverAuthorizeHistory() async throws {
        let fixture = try Fixture()
        let head = try XCTUnwrap(fixture.sources.chatHeads.first)
        fixture.sources = .init(profile: fixture.owner, projects: [fixture.project],
            chatHeads: [head, head], activityByThreadID: [:])
        let adapter = fixture.adapter()
        let duplicate = await adapter.library.load(fixture.shared)
        XCTAssertTrue(try XCTUnwrap(duplicate).chatHeads.isEmpty)
        XCTAssertNil(adapter.library.historyVersion?(head.id))
        fixture.choices = [.init(id: fixture.id(fixture.project), name: "Sample", isAllowed: true, isEligible: false)]
        let ineligible = await adapter.library.load(fixture.shared)
        XCTAssertTrue(try XCTUnwrap(ineligible).projects.isEmpty)
    }

    func testChangeTrackingIsExplicitAndCanBeRearmed() throws {
        let fixture = try Fixture()
        let signal = ChangeSignal()
        fixture.observe = { onChange in
            withObservationTracking { _ = signal.revision } onChange: { onChange() }
        }
        let adapter = fixture.adapter()
        let first = expectation(description: "first metadata change")
        adapter.trackChanges { first.fulfill() }
        signal.revision += 1
        let second = expectation(description: "rearmed metadata change")
        adapter.trackChanges { second.fulfill() }
        signal.revision += 1
        wait(for: [first, second], timeout: 1)
    }

    @MainActor @Observable fileprivate final class ChangeSignal { var revision = 0 }

    @MainActor final class Fixture {
        let owner: LocalProfileID
        var current = true
        var shared: Set<String> = []
        var choices: [NativeDeviceLinkHost.ProjectChoice] = []
        var sources: NativeLinkedLibraryCatalog.Sources!
        var project: NativeLinkedLibraryCatalog.ProjectSource!
        var version = NativeLinkedHistoryMessage.Version(lifecycle: UUID(), revision: 1)
        var page: NativeChatLogicalHistoryPage?
        var historyReads = 0
        var onSources: (() -> Void)?
        var onHistory: (() -> Void)?
        var observe: (@MainActor (@escaping @Sendable () -> Void) -> Void)?

        init(owner: LocalProfileID = LocalProfileID()) throws {
            self.owner = owner
            project = try project("Sample")
            shared = [id(project)]
            choices = [.init(id: id(project), name: "Sample", isAllowed: false)]
            sources = .init(profile: owner, projects: [project], chatHeads: [head(project: project.reference)], activityByThreadID: [:])
        }

        func adapter() -> NativeMacWorkspaceCatalog {
            .init(owner: owner, isCurrent: { self.current }, sharedProjectIDs: { self.shared },
                reads: .init(isReady: { true }, projects: { self.choices }, sources: { _ in
                    let captured = self.sources!
                    self.onSources?()
                    return captured
                }, historyVersion: { _ in self.version }, history: { _, _, _ in
                    self.historyReads += 1
                    let captured = try XCTUnwrap(self.page)
                    self.onHistory?()
                    return captured
                }, trackChanges: { onChange in self.observe?(onChange) }))
        }

        func id(_ project: NativeLinkedLibraryCatalog.ProjectSource) -> String {
            project.grant.id.rawValue.uuidString.lowercased()
        }

        func project(_ title: String, owner: LocalProfileID? = nil, grantID: ProjectGrantID = ProjectGrantID(),
                     revision: UInt64 = 1) throws -> NativeLinkedLibraryCatalog.ProjectSource {
            let date = Date(timeIntervalSince1970: 1)
            let grant = try ProjectGrantRecord(id: grantID, ownerID: owner ?? self.owner, revision: revision, mode: .readWrite,
                bookmark: Data([1]), displayName: title, allowsAgentReading: true, createdAt: date, updatedAt: date)
            let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(
                URL(fileURLWithPath: "/synthetic-mac-catalog/" + title), displayName: title))
            return .init(grant: grant, reference: reference, lastUsedAtMilliseconds: nil)
        }

        func head(project: NativeChatProjectReference?, archived: Bool = false, owner: LocalProfileID? = nil) -> NativeChatFolderMetadata {
            var head = NativeChatFolderMetadata(ownerID: owner ?? self.owner, id: UUID(), title: "Sample chat", archived: archived,
                createdAtMilliseconds: 0, updatedAtMilliseconds: 1, project: project)
            head.madeElsewhere = false
            return head
        }

        func page(_ thread: UUID) throws -> NativeChatLogicalHistoryPage {
            .init(chunk: try .init(id: thread, title: "Sample chat", project: project.reference),
                  earlier: nil, hasNewerMessages: false)
        }
    }
}
#endif
