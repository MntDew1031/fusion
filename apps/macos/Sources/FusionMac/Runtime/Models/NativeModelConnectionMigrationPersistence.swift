import Darwin
import Foundation
import FusionCore

/// Separate from defaults and every old app's storage. Uses the existing
/// owner-only, no-symlink descriptor operations and durable atomic replacement.
actor FileNativeNamedModelPersistence: NativeNamedModelPersisting {
    private static let namespace = "model-connections-v2"
    private static let documentName = "connections.json"
    private static let lockName = ".connections.lock"
    private static let maximumBytes = 64 * 1_024 * 1_024

    private let rootURL: URL

    init(rootURL: URL) { self.rootURL = rootURL }

    func load() throws -> NativeNamedModelDocument? {
        try transaction(create: false) { directory in
            guard let directory else { return nil }
            return try read(in: directory)
        }
    }

    func replace(_ replacement: NativeNamedModelDocument, expecting prior: NativeNamedModelDocument?) throws -> Bool {
        guard replacement.version == 2 else { throw NativeModelConnectionError.preferencesUnavailable }
        let data = try JSONEncoder().encode(replacement)
        guard data.count <= Self.maximumBytes else { throw NativeModelConnectionError.preferencesUnavailable }
        return try transaction(create: true) { directory in
            guard let directory else { throw NativeModelConnectionError.preferencesUnavailable }
            guard try read(in: directory) == prior else { return false }
            try Task.checkCancellation()
            try NativeChatFolderIO.atomic(directory, name: Self.documentName, data: data)
            guard try read(in: directory) == replacement else {
                throw NativeModelConnectionError.preferencesUnavailable
            }
            return true
        }
    }

    private func transaction<Result>(create: Bool, _ body: (Int32?) throws -> Result) throws -> Result {
        do {
            try Task.checkCancellation()
            if !create {
                var root = stat()
                if lstat(rootURL.path, &root) != 0, errno == ENOENT { return try body(nil) }
            }
            let root = try NativeChatFolderIO.parent(rootURL, create: create)
            defer { Darwin.close(root) }
            if !create, try !entryExists(in: root, name: Self.namespace) { return try body(nil) }
            let directory = try NativeChatFolderIO.directory(root, Self.namespace, create: create)
            defer { Darwin.close(directory) }
            if !create, try !entryExists(in: directory, name: Self.lockName) {
                guard try !entryExists(in: directory, name: Self.documentName) else {
                    throw NativeModelConnectionError.preferencesUnavailable
                }
                return try body(nil)
            }
            let lock = try NativeChatFolderIO.file(directory, Self.lockName, create: create)
            defer { Darwin.close(lock) }
            try NativeChatFolderIO.lock(lock)
            defer { _ = flock(lock, LOCK_UN) }
            let state = try NativeChatFolderIO.info(lock)
            guard state.st_size == 0 else { throw NativeModelConnectionError.preferencesUnavailable }
            try NativeChatFolderIO.matches(lock, directory, Self.lockName)
            try NativeChatFolderIO.matches(directory, root, Self.namespace)
            return try body(directory)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw NativeModelConnectionError.preferencesUnavailable
        }
    }

    private func entryExists(in directory: Int32, name: String) throws -> Bool {
        var value = stat()
        if fstatat(directory, name, &value, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        guard errno == ENOENT else { throw NativeModelConnectionError.preferencesUnavailable }
        return false
    }

    private func read(in directory: Int32) throws -> NativeNamedModelDocument? {
        guard try entryExists(in: directory, name: Self.documentName) else { return nil }
        let file = try NativeChatFolderIO.file(directory, Self.documentName)
        defer { Darwin.close(file) }
        let before = try NativeChatFolderIO.info(file)
        guard (1...Int64(Self.maximumBytes)).contains(before.st_size) else {
            throw NativeModelConnectionError.preferencesUnavailable
        }
        let data = try NativeChatFolderIO.read(file, offset: 0, count: Int(before.st_size))
        let after = try NativeChatFolderIO.info(file)
        guard before.st_size == after.st_size, before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else {
            throw NativeModelConnectionError.preferencesUnavailable
        }
        try NativeChatFolderIO.matches(file, directory, Self.documentName)
        try StrictLocalJSONDocument.validate(data)
        let state = try JSONDecoder().decode(NativeNamedModelDocument.self, from: data)
        guard state.version == 2, Set(state.records.map(\.id)).count == state.records.count else {
            throw NativeModelConnectionError.preferencesUnavailable
        }
        return state
    }
}
