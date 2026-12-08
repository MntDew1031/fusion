import Combine
import Darwin
import Foundation

@MainActor
final class NativeSSHStore: ObservableObject {
    static let shared = NativeSSHStore()
    @Published private(set) var hosts: [NativeSSHHost] = []
    @Published private(set) var error: String?
    private let directory: URL
    private var loadFailed = false
    private let settingsCheckParticipant = UUID()
    private weak var settingsQuitCoordinator: NativeQuitCoordinator?
    private var settingsCheckTask: Task<Void, Never>?

    init(directory: URL? = nil) {
        self.directory = directory ?? NativeSSHPrivateStorage.applicationRoot
        do {
            let storage = try NativeSSHPrivateStorage(directory: self.directory)
            if let data = try storage.read("hosts.json") {
                let decoded = try JSONDecoder().decode([NativeSSHHost].self, from: data)
                guard decoded.count <= 128, Set(decoded.map(\.id)).count == decoded.count else { throw NativeSSHFailure.storageUnavailable }
                try decoded.forEach { try $0.validate() }
                hosts = decoded
            }
        } catch {
            loadFailed = true
            self.error = NativeSSHFailure.storageUnavailable.localizedDescription
        }
    }

    static func keyFile(_ url: URL) throws -> NativeSSHAuthentication {
        try NativeSSHTransport.validateKeyURL(url)
        let started = url.startAccessingSecurityScopedResource()
        defer { if started { url.stopAccessingSecurityScopedResource() } }
        do { return .keyFile(bookmark: try SecurityScopedBookmarks().createReadOnly(url)) }
        catch { throw NativeSSHFailure.keyUnavailable }
    }

    @discardableResult
    func add(name: String, hostname: String, port: Int, user: String,
             authentication: NativeSSHAuthentication) throws -> NativeSSHHost {
        guard hosts.count < 128 else { throw NativeSSHFailure.storageUnavailable }
        let host = NativeSSHHost(name: name, hostname: hostname, port: port, user: user, authentication: authentication)
        try host.validate()
        try save(hosts + [host])
        return host
    }

    func rename(_ reviewed: NativeSSHHost, to name: String) throws {
        let index = try indexOfReviewedHost(reviewed)
        var updated = hosts
        updated[index].name = name
        try updated[index].validate()
        try save(updated)
    }

    func remove(_ reviewed: NativeSSHHost) throws {
        let index = try indexOfReviewedHost(reviewed)
        var updated = hosts
        updated.remove(at: index)
        try save(updated)
    }

    @discardableResult
    func recordCheck(_ result: NativeSSHCheckResult, for reviewed: NativeSSHHost) throws -> NativeSSHHost {
        let index = try indexOfReviewedHost(reviewed)
        guard hosts[index].lastCheck != result else { return hosts[index] }
        var updated = hosts
        updated[index].lastCheck = result
        try save(updated)
        return updated[index]
    }

    private func indexOfReviewedHost(_ reviewed: NativeSSHHost) throws -> Int {
        guard let index = hosts.firstIndex(where: { reviewed.matchesEnrollment($0) }) else {
            throw NativeSSHFailure.enrollmentChanged
        }
        return index
    }

    func beginSettingsCheck(quitCoordinator: NativeQuitCoordinator,
                            operation: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        guard !quitCoordinator.isQuitting, settingsCheckTask == nil else { return nil }
        if settingsQuitCoordinator == nil {
            settingsQuitCoordinator = quitCoordinator
            quitCoordinator.register(
                id: settingsCheckParticipant, owner: self,
                refusalReason: { [weak self] in
                    self?.settingsCheckTask == nil ? nil : "Fusion is stopping an SSH connection check. Try Quit once it finishes."
                },
                prepare: { [weak self] in self?.prepareSettingsCheckForQuit() }
            )
        }
        guard settingsQuitCoordinator === quitCoordinator else { return nil }
        let task = Task { [self] in
            defer { settingsCheckTask = nil }
            await operation()
        }
        settingsCheckTask = task
        return task
    }

    private func prepareSettingsCheckForQuit() -> NativeQuitPreparation? {
        if let settingsCheckTask {
            settingsCheckTask.cancel()
            return nil
        }
        return NativeQuitPreparation(hasUnsavedChanges: false,
            isCurrent: { [weak self] in self?.settingsCheckTask == nil },
            freeze: { true }, cancel: {}, drain: { true })
    }

    /// `replacing` is the exact pin shown in the separate confirmation. A stale
    /// confirmation cannot replace a newer decision or recreate a removed host.
    func trust(key: NativeSSHHostKey, for id: UUID, replacing: NativeSSHHostKey? = nil) throws {
        try key.validate()
        guard let index = hosts.firstIndex(where: { $0.id == id }), hosts[index].pin == replacing else {
            throw NativeSSHFailure.hostKeyChanged
        }
        var updated = hosts
        updated[index].pin = key
        try save(updated)
    }

    private func save(_ updated: [NativeSSHHost]) throws {
        guard !loadFailed else { throw NativeSSHFailure.storageUnavailable }
        do {
            let storage = try NativeSSHPrivateStorage(directory: directory)
            let data = try JSONEncoder().encode(updated)
            // hosts.json is authoritative; launch snapshots are made only from
            // its validated pin. The conventional file is a private projection.
            let knownHosts = updated.compactMap { host -> String? in
                guard let pin = host.pin else { return nil }
                return "\(host.knownHostsName) \(pin.algorithm) \(pin.key)\n"
            }.joined()
            try storage.write(Data(knownHosts.utf8), to: "known_hosts")
            try storage.write(data, to: "hosts.json")
            hosts = updated; error = nil
        } catch {
            self.error = NativeSSHFailure.storageUnavailable.localizedDescription
            throw NativeSSHFailure.storageUnavailable
        }
    }
}

/// No symlink traversal, ambient file permissions, or user SSH files. All
/// operations below are relative to the opened private directory.
final class NativeSSHPrivateStorage: @unchecked Sendable {
    static var applicationRoot: URL {
#if FUSION_SSH_RECONNECT_QA_PROFILE
        NativeQAProfile.configuration.root.appendingPathComponent("SSH", isDirectory: true)
#else
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.obsidian-raven.fusion.mac.dev/SSH", isDirectory: true)
#endif
    }
    let descriptor: Int32
    init(directory: URL, create: Bool = true) throws {
        guard directory.isFileURL, directory.path.hasPrefix("/"), !directory.path.contains("\0") else {
            throw NativeSSHFailure.storageUnavailable
        }
        var current = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard current >= 0 else { throw NativeSSHFailure.storageUnavailable }
        do {
            for component in directory.pathComponents.dropFirst() {
                guard component != ".", component != "..", !component.isEmpty else { throw NativeSSHFailure.storageUnavailable }
                var next = openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if next < 0, errno == ENOENT, create {
                    guard mkdirat(current, component, 0o700) == 0 || errno == EEXIST else { throw NativeSSHFailure.storageUnavailable }
                    next = openat(current, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                guard next >= 0 else { throw NativeSSHFailure.storageUnavailable }
                close(current); current = next
            }
            var info = stat()
            guard fstat(current, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o777 == 0o700 else {
                throw NativeSSHFailure.storageUnavailable
            }
            descriptor = current
        } catch { close(current); throw error }
    }
    deinit { close(descriptor) }

    func read(_ name: String, maximumBytes: Int = 12 * 1024 * 1024) throws -> Data? {
        let fd = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw NativeSSHFailure.storageUnavailable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o777 == 0o600, info.st_nlink == 1, info.st_size >= 0, info.st_size <= maximumBytes else {
            throw NativeSSHFailure.storageUnavailable
        }
        var data = Data(count: Int(info.st_size))
        let size = data.count
        let count = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, size) }
        guard count == size else { throw NativeSSHFailure.storageUnavailable }
        return data
    }
    func write(_ data: Data, to name: String) throws {
        let temporary = UUID().uuidString + ".tmp"
        let fd = openat(descriptor, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw NativeSSHFailure.storageUnavailable }
        defer { close(fd); _ = unlinkat(descriptor, temporary, 0) }
        guard fchmod(fd, 0o600) == 0 else { throw NativeSSHFailure.storageUnavailable }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw NativeSSHFailure.storageUnavailable }
                offset += count
            }
        }
        guard fsync(fd) == 0, renameat(descriptor, temporary, descriptor, name) == 0, fsync(descriptor) == 0 else {
            throw NativeSSHFailure.storageUnavailable
        }
    }
}
