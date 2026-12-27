import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeLinkedLibraryFeedTests: XCTestCase {
    private typealias Message = NativeLinkedCatalogMessage
    private typealias Feed = NativeLinkedLibraryFeed
    private typealias Catalog = NativeLinkedLibraryCatalog

    private let start: Int64 = 1_798_207_200_000
    private let host = String(repeating: "h", count: 43)
    private let epoch = "afc9b31d-9f3f-4645-ae56-3606e1ddbe4b"

    // MARK: - The exact messages

    /// The device lanes read this file. Set FUSION_WRITE_LINKED_EXAMPLES to write it again after a change.
    func testExampleMessagesMatchTheSharedFile() throws {
        let lines = try examples().map { step, from, body in
            let json = try body.json()
            XCTAssertEqual(try NativeDeviceLinkBody.parse(NativeDeviceLinkWire.parseObject(Data(json.utf8))), body, step)
            XCTAssertEqual(body.originatesFromPhone, from == "device", step)
            return try "  {\"step\":\(quoted(step)),\"from\":\"\(from)\",\"json\":\(quoted(json))}"
        }
        let text = "[\n" + lines.joined(separator: ",\n") + "\n]\n"
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/linked-library-messages.json")
        if ProcessInfo.processInfo.environment["FUSION_WRITE_LINKED_EXAMPLES"] != nil {
            try Data(text.utf8).write(to: url)
        }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
    }

    func testWrongShapesAreRefused() throws {
        let project = #"{"projectId":"\#(host)","legacyProjectId":"\#(epoch)","name":"a"}"#
        let chat = #"{"threadId":"\#(epoch)","projectId":null,"title":"a","updatedAt":1,"activity":"idle"}"#
        func page(_ projects: String, _ chats: String, page: String = "0", revision: String = "1") -> String {
            #"{"type":"catalogPage","requestId":"r","hostId":"\#(host)","epoch":"\#(epoch)","revision":"\#(revision)","page":\#(page),"last":true,"projects":[\#(projects)],"chats":[\#(chats)]}"#
        }
        let marker = "catalog-v1_00000000-0000-4000-8000-000000000078"
        let valid = [
            page(project, chat),
            #"{"type":"projects","requestId":"\#(marker)","projects":[],"features":["models"]}"#,
            #"{"type":"projects","requestId":"\#(marker)","projects":[],"features":["models","catalog","later"]}"#,
        ]
        for json in valid { XCTAssertNoThrow(try parse(json), json) }
        let invalid = [
            page(project + "," + project, ""), page("", chat + "," + chat),
            page("", chat, page: "16"), page("", chat, page: "1.5"), page("", chat, page: "true"),
            page("", chat, revision: "0"), page("", chat, revision: "01"), page("", chat, revision: "12345678901234567"),
            page("", chat.replacingOccurrences(of: "idle", with: "asleep")),
            page("", chat.replacingOccurrences(of: #""title":"a""#, with: #""title":"""#)),
            page("", chat.replacingOccurrences(of: "}", with: #","linkedChatId":null}"#)),
            page("", chat.replacingOccurrences(of: epoch, with: epoch.uppercased())),
            #"{"type":"listCatalog","requestId":"r"}"#,
            #"{"type":"listCatalog","requestId":"r","epoch":"\#(epoch)","page":0}"#,
            #"{"type":"listCatalog","requestId":"r","page":0,"other":1}"#,
            #"{"type":"listChats","requestId":"r"}"#,
            #"{"type":"listChats","requestId":"r","projectId":null,"before":null}"#,
            #"{"type":"catalogStop","requestId":"r"}"#,
            #"{"type":"catalogRefused","requestId":"r","code":"chat_unavailable"}"#,
            #"{"type":"catalogSomething","requestId":"r"}"#,
            #"{"type":"start","runId":"r","chatId":"c","projectId":"p","threadId":"no-uuid","mode":"askForApproval","prompt":"Go"}"#,
            #"{"type":"start","runId":"r","chatId":"c","projectId":"p","threadId":null,"mode":"askForApproval","prompt":"Go"}"#,
            // Requests that older devices send keep today's strict answer.
            #"{"type":"projects","requestId":"models-v1_00000000-0000-4000-8000-000000000078","projects":[],"features":["models","catalog"]}"#,
            #"{"type":"projects","requestId":"r","projects":[],"features":["models"]}"#,
            #"{"type":"projects","requestId":"\#(marker)","projects":[],"features":["catalog"]}"#,
            #"{"type":"projects","requestId":"\#(marker)","projects":[],"features":["models","models"]}"#,
        ]
        for json in invalid { XCTAssertThrowsError(try parse(json), json) }
    }

    func testAStartThatNamesAChatExpiresLikeAnyOther() throws {
        let keys = [UInt8(1), 2].map { NativeDeviceLinkCrypto.base64url(Data(repeating: $0, count: 32)) }
        func end(_ own: Int, _ other: Int) -> NativeDeviceLinkMaterial {
            .init(origin: "https://fusion.example", accountBinding: "fdla1_" + keys[0],
                  linkId: NativeDeviceLinkCrypto.base64url(Data(repeating: 3, count: 24)),
                  localPublicKey: keys[own], peerPublicKey: keys[other],
                  sendKey: Data(repeating: UInt8(4 + own), count: 32), receiveKey: Data(repeating: UInt8(4 + other), count: 32))
        }
        let device = end(0, 1), computer = end(1, 0)
        let body = NativeDeviceLinkBody.startInChat(runId: "run", chatId: "chat", projectId: "project", threadId: epoch,
                                                    mode: .askForApproval, prompt: "Go")
        let frame = try NativeDeviceLinkEnvelope.seal(body, counter: 1, timestamp: start, material: device)
        guard case .message(body) = try NativeDeviceLinkEnvelope.open(frame, expectedCounter: 1, now: start + 30_000,
                                                                      material: computer) else { return XCTFail("30 s") }
        guard case .startExpired(runId: "run") = try NativeDeviceLinkEnvelope.open(
            frame, expectedCounter: 1, now: start + 30_001, material: computer) else { return XCTFail("Too old") }
    }

    // MARK: - Pages

    func testAFullListComesInPagesAndIsCompleteOnce() throws {
        var feed = Feed()
        let rows = manyRows(projects: 500, chats: 300)
        let pages = try collect(&feed, rows, at: start)
        XCTAssertGreaterThan(pages.count, 1)
        XCTAssertLessThanOrEqual(pages.count, 16)
        XCTAssertEqual(pages.map(\.last), Array(repeating: false, count: pages.count - 1) + [true])
        XCTAssertEqual(pages.flatMap(\.projects), rows.projects)
        XCTAssertEqual(pages.flatMap(\.chats), rows.chats)
        for page in pages { XCTAssertLessThanOrEqual(try Message.page(page).json().utf8.count, 64_000) }
    }

    func testAPageOfAnOldVersionIsAnsweredWithTheFirstPageOfTheNewList() throws {
        let rows = manyRows(projects: 500, chats: 300)
        // After 30 seconds, after a change, and after a restart of the app.
        var late = Feed()
        let first = try page(late.answer(requestID: "0", known: nil, page: 0, rows: rows, hostID: host, now: start))
        let inTime = try page(late.answer(requestID: "1", known: first.version, page: 1, rows: rows, hostID: host, now: start + 29_999))
        XCTAssertEqual(inTime.page, 1)
        // Each page gives the device 30 more seconds.
        XCTAssertEqual(try page(late.answer(requestID: "2", known: first.version, page: 2, rows: rows, hostID: host,
                                            now: start + 59_998)).page, 2)
        XCTAssertEqual(try page(late.answer(requestID: "3", known: first.version, page: 3, rows: rows, hostID: host,
                                            now: start + 89_998)).page, 0)

        var unshared = Feed()
        let old = try page(unshared.answer(requestID: "0", known: nil, page: 0, rows: rows, hostID: host, now: start))
        XCTAssertNotNil(unshared.unshare(legacyProjectIDs: [rows.projects[0].legacyProjectID], deviceIsThere: true, now: start + 1))
        var fewer = rows
        fewer.projects.removeFirst()
        fewer.chats.removeAll { $0.projectID == rows.projects[0].projectID }
        let again = try page(unshared.answer(requestID: "1", known: old.version, page: 1, rows: fewer, hostID: host, now: start + 2))
        XCTAssertEqual(again.page, 0)
        XCTAssertNotEqual(again.version, old.version)
        XCTAssertFalse(again.projects.contains(rows.projects[0]))

        var restarted = Feed()
        let new = try page(restarted.answer(requestID: "1", known: old.version, page: 1, rows: rows, hostID: host, now: start))
        XCTAssertEqual(new.page, 0)
        XCTAssertNotEqual(new.version.epoch, old.version.epoch)
    }

    func testTheSameVersionIsAnsweredShort() throws {
        var feed = Feed()
        let rows = manyRows(projects: 2, chats: 4)
        let first = try page(feed.answer(requestID: "a", known: nil, page: 0, rows: rows, hostID: host, now: start))
        XCTAssertTrue(first.last)
        var turned = rows
        turned.chats.reverse()
        XCTAssertEqual(feed.answer(requestID: "b", known: first.version, page: 0, rows: turned, hostID: host, now: start),
                       .same(requestID: "b", version: first.version), "The order has no meaning")
        turned.chats.removeFirst()
        let second = try page(feed.answer(requestID: "c", known: first.version, page: 0, rows: turned, hostID: host, now: start))
        XCTAssertEqual(second.version.revision, first.version.revision + 1)
    }

    // MARK: - Changes

    func testChangesBringTheDeviceToTheSameRowsAndWait30Seconds() throws {
        var feed = Feed()
        var rows = manyRows(projects: 3, chats: 9)
        var device = Device(try collect(&feed, rows, at: start))
        XCTAssertNil(feed.change(to: rows, now: start), "Nothing changed")

        rows.chats[0] = chat(0, in: rows.projects[0], title: "Renamed")
        rows.chats.removeLast()
        rows.projects.append(project(9))
        rows.projects.remove(at: 1)
        rows.chats.removeAll { $0.projectID == project(1).projectID }
        try device.apply(XCTUnwrap(feed.change(to: rows, now: start + 1)))
        XCTAssertTrue(device.has(rows))

        rows.chats[0] = chat(0, in: rows.projects[0], title: "Again")
        XCTAssertEqual(feed.changeDelay(at: start + 1), 30_000)
        XCTAssertNil(feed.change(to: rows, now: start + 30_000))
        try device.apply(XCTUnwrap(feed.change(to: rows, now: start + 30_001)))
        XCTAssertTrue(device.has(rows))
        XCTAssertEqual(feed.answer(requestID: "r", known: device.version, page: 0, rows: rows, hostID: host, now: start + 30_002),
                       .same(requestID: "r", version: try XCTUnwrap(device.version)))
    }

    func testALargeChangeContinuesInTheNextMessage() throws {
        var feed = Feed()
        var device = Device(try collect(&feed, manyRows(projects: 1, chats: 0), at: start))
        let rows = manyRows(projects: 500, chats: 300)
        var now = start, messages = 0
        while !feed.isUpToDate(with: rows) {
            now += 30_000
            // The device asks from time to time. Its list stays open.
            let message = try XCTUnwrap(feed.change(to: rows, now: now))
            XCTAssertLessThanOrEqual(try message.json().utf8.count, 64_000)
            try device.apply(message)
            messages += 1
            guard messages < 16 else { return XCTFail("No end") }
        }
        XCTAssertGreaterThan(messages, 1)
        XCTAssertTrue(device.has(rows))
    }

    func testAClosedOrForgottenListGetsNoChange() throws {
        var rows = manyRows(projects: 1, chats: 1)
        var unasked = Feed()
        XCTAssertNil(unasked.change(to: rows, now: start))
        var feed = Feed()
        let version = try page(feed.answer(requestID: "a", known: nil, page: 0, rows: rows, hostID: host, now: start)).version
        rows.chats = []
        feed.close()
        XCTAssertNil(feed.change(to: rows, now: start + 60_000))
        _ = feed.answer(requestID: "b", known: version, page: 0, rows: rows, hostID: host, now: start + 60_000)
        rows.projects = []
        XCTAssertNil(feed.changeDelay(at: start + 60_000 + 30 * 60_000 + 1), "30 minutes after the last request")
        XCTAssertEqual(feed.changeDelay(at: start + 60_000 + 30 * 60_000), 0)
    }

    // MARK: - Unsharing

    func testARemovalRepeatsUntilTheDeviceKnowsItAndEndsAfter30Minutes() throws {
        let rows = manyRows(projects: 2, chats: 4), gone = rows.projects[0]
        var fewer = rows
        fewer.projects.removeFirst()
        fewer.chats.removeAll { $0.projectID == gone.projectID }
        var feed = Feed()
        var device = Device(try collect(&feed, rows, at: start))
        let removal = try XCTUnwrap(feed.unshare(legacyProjectIDs: [gone.legacyProjectID], deviceIsThere: true, now: start + 1))
        guard case .changed(let change) = removal else { return XCTFail("Wrong message") }
        XCTAssertEqual(change.removedProjects, [gone.projectID])
        XCTAssertEqual(change.removedChats.count, 2)
        try device.apply(removal)
        XCTAssertTrue(device.has(fewer))

        XCTAssertNil(feed.repeatedRemoval(now: start + 30_000))
        let repeated = try XCTUnwrap(feed.repeatedRemoval(now: start + 30_001))
        try device.apply(repeated)
        XCTAssertTrue(device.has(fewer), "It is safe to apply twice")
        var confirmed = feed
        _ = confirmed.answer(requestID: "b", known: device.version, page: 0, rows: fewer, hostID: host, now: start + 30_003)
        XCTAssertFalse(confirmed.hasUnconfirmedRemoval)
        XCTAssertNil(confirmed.repeatedRemoval(now: start + 120_000))

        var silent = Feed()
        _ = try collect(&silent, rows, at: start)
        _ = silent.unshare(legacyProjectIDs: [gone.legacyProjectID], deviceIsThere: true, now: start + 1)
        XCTAssertNotNil(silent.repeatedRemoval(now: start + 30 * 60_000))
        XCTAssertNil(silent.repeatedRemoval(now: start + 31 * 60_000))
    }

    func testAnAbsentDeviceGetsTheRemovalWithItsNextMessage() throws {
        let rows = manyRows(projects: 2, chats: 4)
        var feed = Feed()
        var device = Device(try collect(&feed, rows, at: start))
        XCTAssertNil(feed.unshare(legacyProjectIDs: [rows.projects[0].legacyProjectID], deviceIsThere: false, now: start + 1))
        guard case .changed(let owed) = try XCTUnwrap(feed.repeatedRemoval(now: start + 2)) else { return XCTFail("Wrong message") }
        XCTAssertEqual(owed.removedProjects, [rows.projects[0].projectID])
        // It missed one version, so it asks again. It never keeps the project.
        XCTAssertThrowsError(try device.apply(.changed(owed)))
        XCTAssertNil(feed.repeatedRemoval(now: start + 3), "Only the first one is owed")
    }

    // MARK: - More chats of one project

    func testChatsOfOneProjectComeInPagesWithoutGapsOrRepeats() throws {
        let f = try LibraryFixture()
        let heads = (0..<120).map { f.chat("Chat \($0)", in: f.shared, updatedAt: Int64($0 / 3)) }
        let sources = f.sources(heads)
        var before: Catalog.Cursor?, ids: [UUID] = [], sizes: [Int] = []
        repeat {
            let page = try XCTUnwrap(f.chats(f.sharedID, before: before, sources: sources))
            ids += page.rows.map(\.threadID)
            sizes.append(page.rows.count)
            before = page.next
            if let text = before?.text { XCTAssertEqual(Catalog.Cursor(text: text), before) }
        } while before != nil && sizes.count < 5
        XCTAssertEqual(sizes, [50, 50, 20])
        XCTAssertEqual(Set(ids), Set(heads.map(\.id)))
        XCTAssertEqual(ids.count, 120)
    }

    func testAPositionNeverGivesAccess() throws {
        let f = try LibraryFixture()
        let secret = f.chat("Secret", in: f.unshared, updatedAt: 5), open = f.chat("Open", in: f.shared, updatedAt: 4)
        let sources = f.sources([secret, open])
        let position = Catalog.Cursor(chat: f.chat("Any", in: f.unshared, updatedAt: 9))
        let unsharedID = f.ids.projectID(f.unshared.reference, profile: f.profile)
        for before in [nil, position] {
            XCTAssertNil(f.chats(unsharedID, before: before, sources: sources))
            XCTAssertNil(f.chats(host, before: before, sources: sources), "Unknown project")
            XCTAssertEqual(f.chats(f.sharedID, before: before, sources: sources)?.rows.map(\.threadID), [open.id])
        }
        let id = open.id.uuidString.lowercased()
        for text in ["", "_", id, "4_", "_\(id)", "04_\(id)", "+4_\(id)", "-4_\(id)", "4_\(id.uppercased())", "4_\(id)_",
                     "4__\(id)", "99999999999999999999_\(id)", " 4_\(id)"] {
            XCTAssertNil(Catalog.Cursor(text: text), text)
        }
        XCTAssertNotNil(Catalog.Cursor(text: "4_\(id)"))
    }

    func testChatsWithoutAProjectLeaveOutArchivedOnes() throws { try checkProjectless(archived: true, madeElsewhere: false) }
    func testChatsWithoutAProjectLeaveOutSyncedOnes() throws { try checkProjectless(archived: false, madeElsewhere: true) }
    func testChatsWithoutAProjectLeaveOutThoseOfUnknownOrigin() throws { try checkProjectless(archived: false, madeElsewhere: nil) }

    private func checkProjectless(archived: Bool, madeElsewhere: Bool?, line: UInt = #line) throws {
        let f = try LibraryFixture()
        let hidden = f.chat("Hidden", in: nil, updatedAt: 9, archived: archived, madeElsewhere: madeElsewhere)
        let own = f.chat("Own", in: nil, updatedAt: 8)
        let sources = f.sources([hidden, own, f.chat("In a project", in: f.shared, updatedAt: 7),
                                 f.chat("Private", in: f.unshared, updatedAt: 6)])
        XCTAssertEqual(f.chats(nil, before: nil, sources: sources)?.rows.map(\.threadID), [own.id], line: line)
        let list = Catalog.build(ids: f.ids, profile: f.profile, currentProjects: sources.projects,
                                 sharedProjectIDs: f.sharedIDs, chatHeads: sources.chatHeads, activityByThreadID: [:])
        XCTAssertEqual(list.chats.filter { $0.projectID == nil }.map(\.threadID), [own.id], line: line)
    }

    // MARK: - Helpers

    /// A device as the agreement describes it.
    private struct Device {
        var version: Message.Version?
        var projects: [String: Message.Project] = [:]
        var chats: [String: Message.Chat] = [:]

        init(_ pages: [Message.Page]) {
            version = pages.last?.version
            for page in pages {
                for row in page.projects { projects[row.projectID] = row }
                for row in page.chats { chats[row.threadID] = row }
            }
        }

        mutating func apply(_ message: Message) throws {
            guard case .changed(let change) = message, change.epoch == version?.epoch, change.from == version?.revision else {
                throw NativeDeviceLinkWireError.invalidEnvelope
            }
            change.removedProjects.forEach { projects[$0] = nil }
            change.removedChats.forEach { chats[$0] = nil }
            for row in change.projects { projects[row.projectID] = row }
            for row in change.chats { chats[row.threadID] = row }
            version = .init(epoch: change.epoch, revision: change.revision)
        }

        func has(_ rows: Feed.Rows) -> Bool {
            Set(projects.keys) == Set(rows.projects.map(\.projectID)) && Set(chats.keys) == Set(rows.chats.map(\.threadID)) &&
                rows.projects.allSatisfy { projects[$0.projectID] == $0 } && rows.chats.allSatisfy { chats[$0.threadID] == $0 }
        }
    }

    private struct LibraryFixture {
        let profile = LocalProfileID()
        let ids: NativeLinkedLibraryIDs
        let shared: Catalog.ProjectSource
        let unshared: Catalog.ProjectSource
        var sharedID: String { ids.projectID(shared.reference, profile: profile) }
        var sharedIDs: Set<String> { [shared.grant.id.rawValue.uuidString.lowercased()] }

        init() throws {
            ids = try .init(installIdentity: Data(repeating: 7, count: 32))
            let profile = profile
            func project(_ name: String) throws -> Catalog.ProjectSource {
                let date = Date(timeIntervalSince1970: 1)
                return try .init(grant: .init(id: ProjectGrantID(), ownerID: profile, revision: 1, mode: .readWrite,
                                              bookmark: Data([1]), displayName: name, allowsAgentReading: true,
                                              createdAt: date, updatedAt: date),
                                 reference: XCTUnwrap(NativeChatProjectReference.forFolder(
                                    URL(fileURLWithPath: "/fixture-projects/" + name, isDirectory: true), displayName: name)),
                                 lastUsedAtMilliseconds: nil)
            }
            shared = try project("shared")
            unshared = try project("unshared")
        }

        func chat(_ title: String, in project: Catalog.ProjectSource?, updatedAt: Int64, archived: Bool = false,
                  madeElsewhere: Bool? = false) -> NativeChatFolderMetadata {
            var head = NativeChatFolderMetadata(ownerID: profile, id: UUID(), title: title, archived: archived,
                                                createdAtMilliseconds: 0, updatedAtMilliseconds: updatedAt,
                                                project: project?.reference)
            head.madeElsewhere = madeElsewhere
            return head
        }

        func sources(_ heads: [NativeChatFolderMetadata]) -> Catalog.Sources {
            .init(profile: profile, projects: [shared, unshared], chatHeads: heads, activityByThreadID: [:])
        }

        func chats(_ project: String?, before: Catalog.Cursor?, sources: Catalog.Sources)
            -> (rows: [Catalog.ChatRow], next: Catalog.Cursor?)? {
            Catalog.chats(in: project, before: before, limit: Message.maximumChatsPerRequest, ids: ids, sources: sources,
                          sharedProjectIDs: sharedIDs)
        }
    }

    private func parse(_ json: String) throws -> NativeDeviceLinkBody {
        try .parse(NativeDeviceLinkWire.parseObject(Data(json.utf8)))
    }

    private func page(_ message: Message) throws -> Message.Page {
        guard case .page(let page) = message else { throw NativeDeviceLinkWireError.invalidEnvelope }
        return page
    }

    private func collect(_ feed: inout Feed, _ rows: Feed.Rows, at now: Int64) throws -> [Message.Page] {
        var pages = [try page(feed.answer(requestID: "0", known: nil, page: 0, rows: rows, hostID: host, now: now))]
        while pages.last?.last == false, pages.count < 16 {
            pages.append(try page(feed.answer(requestID: "\(pages.count)", known: pages[0].version, page: pages.count,
                                              rows: rows, hostID: host, now: now)))
        }
        return pages
    }

    private func project(_ index: Int) -> Message.Project {
        let text = "p\(index)"
        return .init(projectID: text + String(repeating: "_", count: 43 - text.utf8.count),
                     legacyProjectID: uuid(index), name: "Project \(index) " + String(repeating: "ä", count: 35))
    }

    private func chat(_ index: Int, in project: Message.Project, title: String? = nil) -> Message.Chat {
        .init(threadID: uuid(10_000 + index), projectID: project.projectID,
              title: title ?? "Chat \(index) " + String(repeating: "ö", count: 90),
              updatedAt: start + Int64(index), activity: .idle, linkedChatID: nil)
    }

    private func uuid(_ index: Int) -> String { String(format: "00000000-0000-4000-8000-%012d", index) }

    private func manyRows(projects: Int, chats: Int) -> Feed.Rows {
        var rows = Feed.Rows()
        rows.projects = (0..<projects).map(project)
        rows.chats = (0..<chats).map { chat($0, in: rows.projects[$0 % projects]) }
        return rows
    }

    private func quoted(_ text: String) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes]),
               as: UTF8.self)
    }

    /// Made-up IDs and titles.
    private func examples() throws -> [(String, String, NativeDeviceLinkBody)] {
        let offer = "catalog-v1_988180bf-0c93-48c9-a8bd-082755c64704"
        let computer = "bkkMizb00Okg1EUpeJitEkj3SXsg8AnG506IrlxUVuM"
        let fusion = Message.Project(projectID: "Opo3cXgdWl4XNPX4y3l676yQ-3u7Nyxov6jRR2vb2_I",
                                     legacyProjectID: "3208d9cf-4356-47b4-a0c4-bf002d4c9548", name: "fusion")
        let website = Message.Project(projectID: "qMC-fGh2RzHOzMuMdm-qi7q7dLmPaJQnN1TzWkneR7Q",
                                      legacyProjectID: "6dc7dbbe-6ff9-4f1e-ac01-344930614235", name: "website")
        let projects = [fusion, website].map { NativeDeviceLinkBody.Project(id: $0.legacyProjectID, name: $0.name) }
        let linked = "b2d28dc5-1368-4fea-aad3-135fbcc3ca36"
        func row(_ thread: String, _ project: Message.Project?, _ title: String, _ time: Int64,
                 _ activity: Catalog.Activity = .idle, linked: String? = nil) -> Message.Chat {
            .init(threadID: thread, projectID: project?.projectID, title: title, updatedAt: time, activity: activity,
                  linkedChatID: linked)
        }
        let update = "c79b62dd-75a4-4386-a0f5-ff9c1956edbd", landing = "ec832cd6-7027-474d-a132-59baeffdf157"
        let running = row(update, fusion, "Fix the update check", start, .running, linked: linked)
        let finished = row(update, fusion, "Fix the update check", start + 45_000, linked: linked)
        func version(_ revision: UInt64) -> Message.Version { .init(epoch: epoch, revision: revision) }
        let run = "acba2551-2100-480b-a6fc-3ccd14c65be5"
        func request(_ step: String, _ message: Message) -> (String, String, NativeDeviceLinkBody) { (step, "device", .catalog(message)) }
        func answer(_ step: String, _ message: Message) -> (String, String, NativeDeviceLinkBody) { (step, "computer", .catalog(message)) }
        let last = Catalog.Cursor(chat: {
            NativeChatFolderMetadata(ownerID: LocalProfileID(), id: UUID(uuidString: update)!, title: "", archived: false,
                                     createdAtMilliseconds: 0, updatedAtMilliseconds: start, project: nil)
        }()).text
        return [
            ("1 ask", "device", .listProjects(requestId: offer)),
            ("1 the list is offered", "computer", .catalogOffer(requestId: offer, projects: projects, features: ["models", "catalog"])),
            ("1 the list is not offered now", "computer", .catalogOffer(requestId: offer, projects: projects, features: ["models"])),
            request("2 first list, page 0", .list(requestID: "f162b493-dd9b-456e-a31f-6d9db5dcd9dd", known: nil, page: 0)),
            answer("2 first list, page 0", .page(.init(requestID: "f162b493-dd9b-456e-a31f-6d9db5dcd9dd", hostID: computer,
                version: version(1), page: 0, last: false, projects: [fusion, website], chats: [running]))),
            request("2 first list, page 1", .list(requestID: "c84a0975-7eba-4d3d-adc0-7d455da0b624", known: version(1), page: 1)),
            answer("2 first list, page 1", .page(.init(requestID: "c84a0975-7eba-4d3d-adc0-7d455da0b624", hostID: computer,
                version: version(1), page: 1, last: true, projects: [], chats: [
                    row(landing, website, "New landing page", start - 60_000, .needsApproval),
                    row("006cfb5f-cd1b-4db1-ab75-b44f230b4351", nil, "Trip ideas ✈️ \"Rome\"", start - 120_000)]))),
            request("3 nothing changed", .list(requestID: "0e3cc730-d9c0-4262-a256-b2ba943e34c5", known: version(1), page: 0)),
            answer("3 nothing changed", .same(requestID: "0e3cc730-d9c0-4262-a256-b2ba943e34c5", version: version(1))),
            answer("4 a chat finished", .changed(.init(epoch: epoch, from: 1, revision: 2, chats: [finished]))),
            answer("5 a project is no longer shared", .changed(.init(epoch: epoch, from: 2, revision: 3,
                removedProjects: [website.projectID], removedChats: [landing]))),
            request("5 the device confirms", .list(requestID: "d2be0385-45ec-4e30-ab7e-7d9088b3d68f", known: version(3), page: 0)),
            answer("5 the device confirms", .same(requestID: "d2be0385-45ec-4e30-ab7e-7d9088b3d68f", version: version(3))),
            request("6 more chats", .chats(requestID: "fe53a387-4e0c-4698-a53d-5936aa4a1282", projectID: fusion.projectID, before: nil)),
            answer("6 more chats", .chatsPage(requestID: "fe53a387-4e0c-4698-a53d-5936aa4a1282", projectID: fusion.projectID,
                                              chats: [running], next: last)),
            request("6 the rest", .chats(requestID: "076daa07-749e-4374-acc9-405d2f7d0c7f", projectID: fusion.projectID, before: last)),
            answer("6 the rest", .chatsPage(requestID: "076daa07-749e-4374-acc9-405d2f7d0c7f", projectID: fusion.projectID,
                chats: [row("bc7f3308-2218-4cc3-ab60-706fa27d594f", fusion, "Older chat", start - 9_000_000_000)], next: nil)),
            request("6 chats without a project", .chats(requestID: "5b1c2a0e-52c5-4a0c-9a43-0f0a4e7d3c11", projectID: nil, before: nil)),
            answer("6 chats without a project", .chatsPage(requestID: "5b1c2a0e-52c5-4a0c-9a43-0f0a4e7d3c11", projectID: nil,
                                                           chats: [], next: nil)),
            answer("6 the project is not shared", .refused(requestID: "d49bb2ed-d59e-4d7e-a1e4-8420802a0042", .projectUnavailable)),
            answer("6 the Mac cannot answer now", .refused(requestID: "d49bb2ed-d59e-4d7e-a1e4-8420802a0042", .notReady)),
            ("7 continue a chat", "device", .startInChat(runId: run, chatId: linked, projectId: fusion.legacyProjectID,
                threadId: update, mode: .askForApproval, prompt: "Go on")),
            ("7 continue a chat with a chosen model", "device", .startInChat(runId: run, chatId: linked,
                projectId: fusion.legacyProjectID, threadId: update, mode: .askForApproval, prompt: "Go on", modelId: "fdlm1_example")),
            ("7 the chat cannot be continued", "computer", .error(runId: run, code: .chatUnavailable)),
            ("7 the project is not shared", "computer", .error(runId: run, code: .projectUnavailable)),
            ("7 the chat's model is not offered", "computer", .error(runId: run, code: .modelUnavailable)),
            request("8 the sidebar closes", .stop),
        ]
    }
}
