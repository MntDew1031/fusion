import Foundation

enum FixtureFailure: Error { case invalidSetup, wrongSelection, denied, changedRoot, operation(Int32) }

/// A host-minted allowlist, not a sandbox grant. Never infer ownership from a
/// user-supplied folder name alone. Only the exact bundled input is eligible.
struct FixtureInput: Equatable, Sendable {
    static let parentPrefix = "FusionProjectAccessFixture-"
    let fixtureID: UUID
    let selectedPath: String
    let selectedDevice: UInt64
    let selectedInode: UInt64

    init(fixtureID: UUID, selectedPath: String, selectedDevice: UInt64, selectedInode: UInt64) throws {
        let pieces = selectedPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let suffix = ["apps", "macos", ".build", "project-access-fixture-inputs",
                      Self.parentPrefix + fixtureID.uuidString, "selected"]
        guard selectedPath.utf8.count <= 16_384, pieces.first == "", pieces.count > suffix.count,
              Array(pieces.suffix(suffix.count)) == suffix,
              !pieces.dropFirst().contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
              !selectedPath.utf8.contains(0), selectedDevice > 0, selectedInode > 0,
              !selectedPath.hasPrefix("/tmp/"), !selectedPath.hasPrefix("/private/tmp/"),
              !selectedPath.hasPrefix("/var/folders/"), !selectedPath.hasPrefix("/private/var/folders/"),
              !selectedPath.contains("/Library/Containers/"),
              !selectedPath.contains("/Library/Group Containers/") else { throw FixtureFailure.invalidSetup }
        self.fixtureID = fixtureID; self.selectedPath = selectedPath
        self.selectedDevice = selectedDevice; self.selectedInode = selectedInode
    }

    init(data: Data) throws {
        guard data.count <= 32_768,
              let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String],
              Set(values.keys) == ["fixtureID", "selectedPath", "selectedDevice", "selectedInode"],
              let id = UUID(uuidString: values["fixtureID"]!),
              let device = UInt64(values["selectedDevice"]!), let inode = UInt64(values["selectedInode"]!) else {
            throw FixtureFailure.invalidSetup
        }
        try self.init(fixtureID: id, selectedPath: values["selectedPath"]!, selectedDevice: device, selectedInode: inode)
    }

    func validateSelection(_ url: URL) throws {
        guard url.isFileURL, url.host == nil || url.host == "", url.query == nil, url.fragment == nil else {
            throw FixtureFailure.wrongSelection
        }
        let exact = url.withUnsafeFileSystemRepresentation { pointer -> Bool in
            guard let pointer else { return false }
            return Data(bytes: pointer, count: strlen(pointer)) == Data(selectedPath.utf8)
        }
        guard exact else { throw FixtureFailure.wrongSelection }
    }

    var selectedURL: URL { URL(fileURLWithPath: selectedPath, isDirectory: true) }
    var siblingPath: String { String(selectedPath.dropLast("selected".count)) + "unselected" }
    var redactedSelection: String { Self.parentPrefix + fixtureID.uuidString + "/selected" }
}

struct FixtureCounters: Equatable, Sendable {
    var attempts = 0
    var starts = 0
    var failedStarts = 0
    var stops = 0
    var active: Int { starts - stops }
}

protocol FixtureBookmarking {
    func start(_ url: URL) -> Bool
    func stop(_ url: URL)
    func create(_ url: URL) throws -> Data
    func resolve(_ data: Data) throws -> (URL, Bool)
}

/// Options intentionally match the production SecurityScopedBookmarks adapter.
/// The fixture target does not link production identity, networking or services.
struct FixtureBookmarks: FixtureBookmarking {
    func start(_ url: URL) -> Bool { url.startAccessingSecurityScopedResource() }
    func stop(_ url: URL) { url.stopAccessingSecurityScopedResource() }
    func create(_ url: URL) throws -> Data {
        try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                             includingResourceValuesForKeys: nil, relativeTo: nil)
    }
    func resolve(_ data: Data) throws -> (URL, Bool) {
        guard !data.isEmpty, data.count <= 65_536 else { throw FixtureFailure.invalidSetup }
        var stale = false
        let url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        return (url, stale)
    }
}

/// Confined to the session's serial executor. Successful starts get unique
/// tokens so duplicate close calls cannot stop another scope or a failed start.
final class FixtureScopeTracker {
    private let bookmarks: any FixtureBookmarking
    private var live: [UUID: URL] = [:]
    private(set) var counters = FixtureCounters()
    init(bookmarks: any FixtureBookmarking) { self.bookmarks = bookmarks }
    func start(_ url: URL) -> UUID? {
        counters.attempts += 1
        guard bookmarks.start(url) else { counters.failedStarts += 1; return nil }
        let token = UUID(); live[token] = url; counters.starts += 1; return token
    }
    func stop(_ token: UUID) {
        guard let url = live.removeValue(forKey: token) else { return }
        bookmarks.stop(url); counters.stops += 1
    }
    func stopAll() { for token in Array(live.keys) { stop(token) } }
}
