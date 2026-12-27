import Foundation

/// What one linked device was told about the library, and what it has to be told next. It keeps rows in
/// memory only. After a restart the device asks with an unknown epoch and gets the whole list.
struct NativeLinkedLibraryFeed {
    typealias Message = NativeLinkedCatalogMessage

    struct Rows {
        var projects: [Message.Project] = []
        var chats: [Message.Chat] = []

        init() {}

        /// A row that the message format does not allow is left out. It must not end the link.
        init(_ catalog: NativeLinkedLibraryCatalog, linkedChatIDs: [UUID: String]) {
            projects = catalog.projects.map {
                .init(projectID: $0.projectID, legacyProjectID: $0.legacyProjectID, name: $0.name)
            }.filter { (try? $0.json()) != nil }
            let listed = Set(projects.map(\.projectID))
            chats = Self.chats(catalog.chats, linkedChatIDs: linkedChatIDs)
                .filter { $0.projectID.map(listed.contains) ?? true }
        }

        static func chats(_ rows: [NativeLinkedLibraryCatalog.ChatRow], linkedChatIDs: [UUID: String]) -> [Message.Chat] {
            rows.map {
                .init(threadID: $0.threadID.uuidString.lowercased(), projectID: $0.projectID, title: $0.title,
                      updatedAt: $0.updatedAtMilliseconds, activity: $0.activity, linkedChatID: linkedChatIDs[$0.threadID])
            }.filter { (try? $0.json()) != nil }
        }

        /// The order has no meaning for a device.
        fileprivate func says(theSameAs other: Rows) -> Bool {
            projects.count == other.projects.count && chats.count == other.chats.count &&
                projectsByID == other.projectsByID && chatsByID == other.chatsByID
        }

        fileprivate var projectsByID: [String: Message.Project] {
            Dictionary(projects.map { ($0.projectID, $0) }, uniquingKeysWith: { first, _ in first })
        }
        fileprivate var chatsByID: [String: Message.Chat] {
            Dictionary(chats.map { ($0.threadID, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }

    static let changeInterval: Int64 = 30_000
    private static let pageLifetime: Int64 = 30_000
    private static let subscription: Int64 = 30 * 60_000
    /// Room for the fields around the rows of a page or a change.
    private static let rowBytes = Message.maximumBodyBytes - 600

    let epoch: String
    private(set) var revision: UInt64 = 0
    /// The rows at `revision`.
    private var told = Rows()
    private var prepared: (pages: [Rows], readyUntil: Int64)?
    private var lastRequest: Int64?
    private var lastChange: Int64?
    private(set) var isOpen = false
    /// Projects that are not shared any more, until the device shows that it knows.
    private var unconfirmed: (projects: Set<String>, revision: UInt64)?
    /// The device was away when a removal was made. It gets it with its next message, without a wait.
    private var owesRemoval = false

    init(epoch: String = UUID().uuidString.lowercased()) { self.epoch = epoch }

    var version: Message.Version { .init(epoch: epoch, revision: revision) }
    var hasUnconfirmedRemoval: Bool { unconfirmed != nil }

    /// Changes end some time after the last request, also when the device could not say that its list was closed.
    func isSubscribed(at now: Int64) -> Bool {
        lastRequest.map { now - $0 <= Self.subscription } ?? false
    }

    /// How long the next change has to wait. Nil when none may be sent.
    func changeDelay(at now: Int64) -> Int64? {
        guard isOpen, revision > 0, isSubscribed(at: now) else { return nil }
        let pages = prepared.map { $0.readyUntil - now } ?? 0
        return max(0, pages, lastChange.map { $0 + Self.changeInterval - now } ?? 0)
    }

    /// The answer to a request for a page. A version that is gone is answered with page 0 of the present list.
    mutating func answer(requestID: String, known: Message.Version?, page: Int, rows: Rows, hostID: String,
                         now: Int64) -> Message {
        lastRequest = now
        isOpen = true
        if let known, known.epoch == epoch, let removal = unconfirmed, known.revision >= removal.revision, known.revision <= revision {
            unconfirmed = nil
        }
        if page > 0, known == version, let prepared, now < prepared.readyUntil, page < prepared.pages.count {
            return send(page, of: prepared.pages, requestID: requestID, hostID: hostID, now: now)
        }
        if revision == 0 || !rows.says(theSameAs: told) {
            revision += 1
            told = rows
        }
        if page == 0, known == version {
            prepared = nil
            return .same(requestID: requestID, version: version)
        }
        return send(0, of: Self.pages(rows), requestID: requestID, hostID: hostID, now: now)
    }

    private mutating func send(_ page: Int, of pages: [Rows], requestID: String, hostID: String, now: Int64) -> Message {
        let last = page == pages.count - 1
        prepared = last ? nil : (pages, now + Self.pageLifetime)
        // The list that is now complete does not contain the removed projects.
        if last { unconfirmed = nil }
        return .page(.init(requestID: requestID, hostID: hostID, version: version, page: page, last: last,
                           projects: pages[page].projects, chats: pages[page].chats))
    }

    func isUpToDate(with rows: Rows) -> Bool { rows.says(theSameAs: told) }

    mutating func close() {
        isOpen = false
        prepared = nil
    }

    /// The difference to what the device was told. What does not fit follows in the next change.
    mutating func change(to rows: Rows, now: Int64) -> Message? {
        guard changeDelay(at: now) == 0 else { return nil }
        let toldProjects = told.projectsByID, toldChats = told.chatsByID
        let projects = rows.projectsByID, chats = rows.chatsByID
        var change = Message.Change(epoch: epoch, from: revision, revision: revision + 1)
        change.removedProjects = toldProjects.keys.filter { projects[$0] == nil }.sorted()
        change.removedChats = toldChats.keys.filter { chats[$0] == nil }.sorted()
        var room = Self.rowBytes - change.removedProjects.count * 46 - change.removedChats.count * 39
        func fits(_ json: String?) -> Bool {
            guard let bytes = json?.utf8.count, bytes < room else { return false }
            room -= bytes + 1
            return true
        }
        var complete = true
        for row in rows.projects where toldProjects[row.projectID] != row {
            guard fits(try? row.json()) else { complete = false; break }
            change.projects.append(row)
        }
        if complete {
            for row in rows.chats where toldChats[row.threadID] != row {
                guard fits(try? row.json()) else { break }
                change.chats.append(row)
            }
        }
        guard !change.removedProjects.isEmpty || !change.removedChats.isEmpty ||
                !change.projects.isEmpty || !change.chats.isEmpty else { return nil }
        apply(change)
        lastChange = now
        if !change.removedProjects.isEmpty { expectConfirmation(of: change.removedProjects) }
        return .changed(change)
    }

    /// Takes projects out at once, before anything else is read again. Nil when nothing can be sent now.
    /// The device then holds an older revision and gets the whole list when it asks.
    mutating func unshare(legacyProjectIDs: Set<String>, deviceIsThere: Bool, now: Int64) -> Message? {
        prepared = nil
        let removed = told.projects.filter { legacyProjectIDs.contains($0.legacyProjectID) }.map(\.projectID)
        guard revision > 0, !removed.isEmpty else { return nil }
        let removal = remove(removed, now: now)
        owesRemoval = !deviceIsThere
        return deviceIsThere && isSubscribed(at: now) ? removal : nil
    }

    /// Repeats a removal that the device has not confirmed. It is safe to apply twice.
    mutating func repeatedRemoval(now: Int64) -> Message? {
        guard let unconfirmed, isSubscribed(at: now),
              owesRemoval || now - (lastChange ?? 0) >= Self.changeInterval else { return nil }
        let still = unconfirmed.projects.subtracting(told.projects.map(\.projectID))
        guard !still.isEmpty else { self.unconfirmed = nil; return nil }
        return remove(still.sorted(), now: now)
    }

    private mutating func remove(_ projects: [String], now: Int64) -> Message {
        let ids = Set(projects)
        let change = Message.Change(epoch: epoch, from: revision, revision: revision + 1, removedProjects: ids.sorted(),
            removedChats: told.chats.filter { $0.projectID.map(ids.contains) ?? false }.map(\.threadID).sorted())
        apply(change)
        lastChange = now
        owesRemoval = false
        expectConfirmation(of: change.removedProjects)
        return .changed(change)
    }

    private mutating func expectConfirmation(of projects: [String]) {
        unconfirmed = ((unconfirmed?.projects ?? []).union(projects), revision)
    }

    private mutating func apply(_ change: Message.Change) {
        let projects = Set(change.removedProjects + change.projects.map(\.projectID))
        let chats = Set(change.removedChats + change.chats.map(\.threadID))
        told.projects = told.projects.filter { !projects.contains($0.projectID) } + change.projects
        told.chats = told.chats.filter { !chats.contains($0.threadID) } + change.chats
        revision = change.revision
        prepared = nil
    }

    private static func pages(_ rows: Rows) -> [Rows] {
        var pages = [Rows()], room = rowBytes
        func turn(for json: String?) {
            let bytes = (json?.utf8.count ?? 0) + 1
            if bytes > room { pages.append(Rows()); room = rowBytes }
            room -= bytes
        }
        for row in rows.projects { turn(for: try? row.json()); pages[pages.count - 1].projects.append(row) }
        for row in rows.chats { turn(for: try? row.json()); pages[pages.count - 1].chats.append(row) }
        return pages
    }
}
