import Darwin
import Foundation

/// Local draft authority stays independent from the SSH pin and helper process.
struct NativeSSHRemoteDraftStore {
    static let maxBytes = 4 * 1024 * 1024

    struct Key: Equatable {
        let hostID: UUID
        let root: String
        let path: String

        init(hostID: UUID, root: String, path: String) throws {
            guard NativeSSHHelperWire.validRoot(root),
                  NativeSSHHelperWire.validRelative(path, allowEmpty: false) else {
                throw Failure.invalid
            }
            self.hostID = hostID
            self.root = root
            self.path = path
        }

        var filename: String {
            NativeSSHHelperRelease.digest(Data((hostID.uuidString + "\0" + root + "\0" + path).utf8)) + ".json"
        }
    }

    struct Draft: Codable, Equatable {
        let id: UUID
        let expected: String
        let bytes: Data

        var text: String { String(decoding: bytes, as: UTF8.self) }

        fileprivate func validate() throws {
            guard Self.isRevision(expected), bytes.count <= NativeSSHRemoteDraftStore.maxBytes,
                  String(data: bytes, encoding: .utf8) != nil else { throw Failure.invalid }
        }

        private static func isRevision(_ value: String) -> Bool {
            value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
    }

    enum Failure: LocalizedError, Equatable {
        case invalid, busy, changed, unavailable

        var errorDescription: String? {
            switch self {
            case .invalid: "This remote draft cannot be saved. Fusion supports UTF-8 text up to 4 MiB."
            case .busy: "Another Fusion editor is saving a draft. Try this edit again."
            case .changed: "This draft changed in another editor. Reopen the file to use the latest draft."
            case .unavailable: "Fusion could not write the private draft. The last stored draft was kept."
            }
        }
    }

    let directory: URL

    init(directory: URL = NativeSSHPrivateStorage.applicationRoot.appendingPathComponent("EditorDrafts", isDirectory: true)) {
        self.directory = directory
    }

    func load(_ key: Key) throws -> Draft? {
        try locked { try Self.read(key, from: $0) }
    }

    func requireCurrent(_ key: Key, id: UUID) throws {
        try locked { storage in
            guard try Self.read(key, from: storage)?.id == id else { throw Failure.changed }
        }
    }

    func save(_ key: Key, expected: String, bytes: Data, replacing id: UUID?) throws -> Draft {
        let draft = Draft(id: UUID(), expected: expected, bytes: bytes)
        try draft.validate()
        return try locked { storage in
            guard try Self.read(key, from: storage)?.id == id else { throw Failure.changed }
            try storage.write(JSONEncoder().encode(draft), to: key.filename)
            return draft
        }
    }

    func remove(_ key: Key, id: UUID) throws {
        try locked { storage in
            guard try Self.read(key, from: storage)?.id == id else { throw Failure.changed }
            guard unlinkat(storage.descriptor, key.filename, 0) == 0, fsync(storage.descriptor) == 0 else {
                throw Failure.unavailable
            }
        }
    }

    private static func read(_ key: Key, from storage: NativeSSHPrivateStorage) throws -> Draft? {
        guard let data = try storage.read(key.filename) else { return nil }
        let draft = try JSONDecoder().decode(Draft.self, from: data)
        try draft.validate()
        return draft
    }

    private func locked<T>(_ action: (NativeSSHPrivateStorage) throws -> T) throws -> T {
        do {
            let storage = try NativeSSHPrivateStorage(directory: directory)
            let lock = openat(storage.descriptor, ".lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
            guard lock >= 0 else { throw Failure.unavailable }
            defer { close(lock) }
            var info = stat()
            guard fstat(lock, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o777 == 0o600 else {
                throw Failure.unavailable
            }
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
                throw errno == EWOULDBLOCK ? Failure.busy : Failure.unavailable
            }
            return try action(storage)
        } catch let error as Failure {
            throw error
        } catch {
            throw Failure.unavailable
        }
    }
}
