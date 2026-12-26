import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeLinkedLibraryCatalogTests: XCTestCase {
    private typealias Catalog = NativeLinkedLibraryCatalog
    private let profile = LocalProfileID()

    func testOnlySharedLocalProjectsAndEligibleChatsAppear() throws {
        let ids = try makeIDs()
        let first = try project("one/shared", name: "shared", usedAt: 20)
        let second = try project("two/shared", name: "shared", usedAt: 10)
        let unshared = try project("private", name: "Private")
        let removed = try project("removed", name: "Removed")
        let browseOnly = try project("browse", name: "Browse", allowsAgentReading: false)
        let readOnly = try project("readonly", name: "Read only", mode: .readOnly)
        let otherProfile = LocalProfileID()
        let foreign = try project("foreign", name: "Foreign", owner: otherProfile)
        let unsafeName = try project("unsafe", name: "/private/fixture/sensitive")
        let current = [second, first, unshared, browseOnly, readOnly, foreign, unsafeName]
        let explicitlyShared = [first, second, removed, browseOnly, readOnly, foreign, unsafeName]

        let projectChat = chat("First folder", project: first.reference, updatedAt: 30)
        let savedLegacyProject = chat("Older local project chat", project: second.reference,
                                      updatedAt: 20, madeElsewhere: nil)
        let localProjectless = chat("Local projectless", updatedAt: 10)
        let excluded = [
            chat("Archived project", project: first.reference, updatedAt: 101, archived: true),
            chat("Archived projectless", updatedAt: 102, archived: true),
            chat("Synced projectless", updatedAt: 103, madeElsewhere: true),
            chat("Synced project", project: first.reference, updatedAt: 104, madeElsewhere: true),
            chat("Unknown legacy projectless", updatedAt: 105, madeElsewhere: nil),
            chat("Unshared project", project: unshared.reference, updatedAt: 106),
            chat("Removed project", project: removed.reference, updatedAt: 107),
            chat("Other local profile", updatedAt: 108, owner: otherProfile),
            chat("Browse only", project: browseOnly.reference, updatedAt: 109),
        ]
        let activity: [UUID: Catalog.Activity] = [projectChat.id: .running, localProjectless.id: .needsApproval]
        let eligible = [localProjectless, savedLegacyProject, projectChat]
        let view = build(ids, current: current, shared: explicitlyShared, heads: excluded + eligible, activity: activity)

        let expectedProjectIDs = [first, second].map { ids.projectID($0.reference, profile: profile) }
        XCTAssertEqual(view.hostID, ids.hostID)
        XCTAssertEqual(view.projects.map(\.name), ["shared", "shared"])
        XCTAssertEqual(view.projects.map(\.projectID), expectedProjectIDs)
        XCTAssertNotEqual(expectedProjectIDs[0], expectedProjectIDs[1])
        XCTAssertEqual(view.projects.map(\.legacyProjectID), [first, second].map(legacyID))
        XCTAssertEqual(view.chats.map(\.threadID), [projectChat.id, savedLegacyProject.id, localProjectless.id])
        XCTAssertEqual(view.chats.map(\.projectID), [expectedProjectIDs[0], expectedProjectIDs[1], nil])
        XCTAssertEqual(view.chats.map(\.activity), [.running, .idle, .needsApproval])
        XCTAssertEqual(view, build(ids, current: [first, second], shared: [first, second],
                                   heads: eligible, activity: activity))
    }

    func testANamedChatFollowsTheRuleOfTheList() throws {
        let ids = try makeIDs(), shared = try project("shared", name: "Shared"), other = try project("other", name: "Other")
        let twice = chat("Twice", project: shared.reference)
        let heads = [
            chat("Made here", project: shared.reference), chat("Older, unknown origin", project: shared.reference, madeElsewhere: nil),
            chat("From sync", project: shared.reference, madeElsewhere: true),
            chat("Archived", project: shared.reference, archived: true),
            chat("Other folder", project: other.reference), chat("No project"),
            chat("Other profile", project: shared.reference, owner: LocalProfileID()), twice, twice,
        ]
        let listed = Set(build(ids, current: [shared], shared: [shared], heads: heads).chats
            .filter { $0.projectID != nil }.map(\.threadID))
        let startable = Set(heads.map(\.id).filter {
            Catalog.namedChat($0, inFolder: shared.reference.key, profile: profile, heads: heads) != nil
        })
        XCTAssertEqual(listed, startable)
        XCTAssertEqual(listed, Set(heads.prefix(2).map(\.id)))
    }

    func testProjectCapAt49And500And501KeepsTheMostRecentlyUsedFolders() throws {
        let ids = try makeIDs()
        let sources = try (0..<501).map { index in
            try project("folder-\(index)", name: "Folder \(index)", usedAt: Int64(index))
        }
        let oldest = chat("Project below the cap", project: sources[0].reference, updatedAt: 500)
        let newest = chat("Most recent project", project: sources[500].reference, updatedAt: 600)

        for size in [49, 500, 501] {
            let offered = Array(sources.prefix(size))
            let view = build(ids, current: Array(offered.reversed()), shared: offered, heads: [oldest, newest])
            let expected = Array(offered.reversed().prefix(500)).map { ids.projectID($0.reference, profile: profile) }
            XCTAssertEqual(view.projects.map(\.projectID), expected, "Offered \(size) projects")
            XCTAssertEqual(view.sharedProjectsTruncated, size > 500)
            XCTAssertEqual(view.chats.map(\.threadID), [size == 501 ? newest.id : oldest.id])
            XCTAssertNotNil(view.chats.first?.projectID)
        }

        let hidden = try project("unshared-later", name: "Unshared", usedAt: 1_000_000)
        let atLimit = Array(sources.prefix(500))
        let view = build(ids, current: atLimit + [hidden], shared: atLimit, heads: [])
        XCTAssertFalse(view.sharedProjectsTruncated)
        XCTAssertEqual(view.projects.count, 500)
    }

    func testChatCapsApplyToTheNewestEligibleRowsAcrossBothGroups() throws {
        let ids = try makeIDs()
        let projects = try (0..<14).map { try project("group-\($0)", name: "Group \($0)") }
        let groups = projects.enumerated().map { index, source in
            (0..<22).map { item in
                chat("Chat \(index)-\(item)", project: source.reference, updatedAt: Int64(1_000 + index * 100 + item))
            }
        }
        let projectless = (0..<55).map { chat("Loose \($0)", updatedAt: Int64(10_000 + $0)) }
        let heads = Array((groups.flatMap { $0 } + projectless).reversed())
        let view = build(ids, current: projects, shared: projects, heads: heads)
        let expected = Array(projectless.suffix(50).reversed()) +
            groups.reversed().flatMap { $0.suffix(20).reversed() }
        XCTAssertEqual(view.chats.count, 300)
        XCTAssertEqual(view.chats.map(\.threadID), expected.prefix(300).map(\.id))
        XCTAssertEqual(view.chats.filter { $0.projectID == nil }.count, 50)
        XCTAssertEqual(view.chats.filter { $0.projectID == ids.projectID(projects[13].reference, profile: profile) }.count, 20)
    }

    func testEqualRecencyIsStableAndConflictingSourceIDsStayOut() throws {
        let ids = try makeIDs()
        let first = try project("one", name: "Same")
        let second = try project("two", name: "Same")
        let sameFolder = try project("one", name: "Shared again", usedAt: 2)
        let conflict = try project("third", name: "One grant in two folders", grantID: first.grant.id)
        let lowID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let highID = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
        let tied = [chat("High", id: highID), chat("Low", id: lowID)]
        let duplicateID = UUID()
        let conflictingHeads = [chat("Local previous version", id: duplicateID),
                                chat("Received snapshot", id: duplicateID, madeElsewhere: true)]

        let view = build(ids, current: [second, first], shared: [first, second], heads: tied)
        XCTAssertEqual(view.projects.map(\.projectID), [first, second].map {
            ids.projectID($0.reference, profile: profile)
        }.sorted())
        XCTAssertEqual(view.chats.map(\.threadID), [lowID, highID])
        XCTAssertEqual(view, build(ids, current: [first, second], shared: [first, second],
                                   heads: Array(tied.reversed())))

        let duplicateFolder = build(ids, current: [first, sameFolder], shared: [first, sameFolder], heads: [])
        XCTAssertEqual(duplicateFolder.projects.map(\.legacyProjectID), [legacyID(sameFolder)])
        let ambiguous = build(ids, current: [first, conflict, second], shared: [first, second], heads: conflictingHeads)
        XCTAssertEqual(ambiguous.projects.map(\.legacyProjectID), [legacyID(second)])
        XCTAssertTrue(ambiguous.chats.isEmpty)
    }

    func testUnicodeLabelsFitWithoutSplittingAGrapheme() throws {
        let ids = try makeIDs()
        let namePrefix = String(repeating: "界", count: 32)
        let titlePrefix = String(repeating: "界", count: 65) + "e\u{0301}"
        let folder = try project("unicode", name: namePrefix + "🦉")
        let record = chat(titlePrefix + "🦉", project: folder.reference, updatedAt: 2)
        let longGrapheme = chat("a" + String(repeating: "\u{0301}", count: 100))
        let view = build(ids, current: [folder], shared: [folder], heads: [longGrapheme, record])
        let project = try XCTUnwrap(view.projects.first)
        let title = try XCTUnwrap(view.chats.first?.title)
        XCTAssertEqual(Array(project.name.utf8), Array(namePrefix.utf8))
        XCTAssertEqual(project.name.utf8.count, 96)
        XCTAssertEqual(Array(title.utf8), Array(titlePrefix.utf8))
        XCTAssertEqual(title.utf8.count, 198)
        XCTAssertEqual(view.chats.last?.title, "Untitled chat")
    }

    private func makeIDs() throws -> NativeLinkedLibraryIDs {
        try .init(installIdentity: Data(repeating: 7, count: 32))
    }

    private func legacyID(_ source: Catalog.ProjectSource) -> String {
        source.grant.id.rawValue.uuidString.lowercased()
    }

    private func project(_ relative: String, name: String, usedAt: Int64? = nil, owner: LocalProfileID? = nil,
                         grantID: ProjectGrantID = ProjectGrantID(), allowsAgentReading: Bool = true,
                         mode: ProjectAccessMode = .readWrite) throws -> Catalog.ProjectSource {
        let date = Date(timeIntervalSince1970: 1)
        let grant = try ProjectGrantRecord(id: grantID, ownerID: owner ?? profile, revision: 1,
                                           mode: mode, bookmark: Data([1]), displayName: name,
                                           allowsAgentReading: allowsAgentReading, createdAt: date, updatedAt: date)
        let reference = try XCTUnwrap(NativeChatProjectReference.forFolder(
            URL(fileURLWithPath: "/fixture-projects/" + relative, isDirectory: true), displayName: name))
        return .init(grant: grant, reference: reference, lastUsedAtMilliseconds: usedAt)
    }

    private func chat(_ title: String, id: UUID = UUID(), project: NativeChatProjectReference? = nil,
                      updatedAt: Int64 = 1, madeElsewhere: Bool? = false, archived: Bool = false,
                      owner: LocalProfileID? = nil) -> NativeChatFolderMetadata {
        var head = NativeChatFolderMetadata(ownerID: owner ?? profile, id: id, title: title, archived: archived,
                                           createdAtMilliseconds: 0, updatedAtMilliseconds: updatedAt, project: project)
        head.madeElsewhere = madeElsewhere
        return head
    }

    private func build(_ ids: NativeLinkedLibraryIDs, current: [Catalog.ProjectSource],
                       shared: [Catalog.ProjectSource], heads: [NativeChatFolderMetadata],
                       activity: [UUID: Catalog.Activity] = [:]) -> Catalog {
        Catalog.build(ids: ids, profile: profile, currentProjects: current,
                      sharedProjectIDs: Set(shared.map(legacyID)), chatHeads: heads, activityByThreadID: activity)
    }
}
