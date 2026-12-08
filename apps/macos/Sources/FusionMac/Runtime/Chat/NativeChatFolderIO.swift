import Darwin
import Foundation
import FusionCore

/// Descriptor-relative operations for the independent v2 chat namespace.
/// Callers hold the root flock for every operation below.
enum NativeChatFolderIO {
    static func fail() -> NativeChatLibraryError {
        [ELOOP, EACCES, ENOTDIR].contains(errno) ? .unsafeStorage : .unavailable
    }

    private static func requireEmptyACL(_ fd: Int32) throws {
        do { try NativeAgentFileMetadata.requireEmptyACL(fd) }
        catch { throw NativeChatLibraryError.unsafeStorage }
    }

    static func directory(_ parent: Int32, _ name: String, create: Bool = false) throws -> Int32 {
        if create {
            if mkdirat(parent, name, 0o700) == 0 { try sync(parent) }
            else if errno != EEXIST { throw fail() }
        }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw fail() }
        do {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else {
                throw NativeChatLibraryError.unsafeStorage
            }
            try requireEmptyACL(fd)
            return fd
        } catch { Darwin.close(fd); throw error }
    }

    static func parent(_ url: URL, create: Bool = true) throws -> Int32 {
        guard url.isFileURL, (url.host ?? "").isEmpty, url.path.hasPrefix("/"),
              url.query == nil, url.fragment == nil else { throw NativeChatLibraryError.unsafeStorage }
        let components = url.path.split(separator: "/").map(String.init)
        guard !components.isEmpty, components.count <= 64,
              components.allSatisfy({ $0 != "." && $0 != ".." && !$0.contains("\0") }) else {
            throw NativeChatLibraryError.unsafeStorage
        }
        var fd = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw fail() }
        do {
            for (index, component) in components.enumerated() {
                var next = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if next < 0, errno == ENOENT, create, index == components.count - 1 {
                    guard mkdirat(fd, component, 0o700) == 0 || errno == EEXIST else { throw fail() }
                    try sync(fd)
                    next = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                guard next >= 0 else { throw fail() }
                Darwin.close(fd); fd = next
            }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
                throw NativeChatLibraryError.unsafeStorage
            }
            try requireEmptyACL(fd)
            return fd
        } catch { Darwin.close(fd); throw error }
    }

    static func file(_ directory: Int32, _ name: String, create: Bool = false) throws -> Int32 {
        var fd = openat(directory, name, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT, create {
            fd = openat(directory, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
            if fd < 0, errno == EEXIST {
                fd = openat(directory, name, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            } else if fd >= 0 {
                guard fchmod(fd, 0o600) == 0 else { Darwin.close(fd); throw fail() }
            }
        }
        guard fd >= 0 else { throw fail() }
        do { _ = try info(fd); try matches(fd, directory, name); return fd }
        catch { Darwin.close(fd); throw error }
    }

    static func info(_ fd: Int32) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o600,
              info.st_nlink == 1, info.st_size >= 0 else { throw NativeChatLibraryError.unsafeStorage }
        try requireEmptyACL(fd)
        return info
    }

    static func matches(_ fd: Int32, _ directory: Int32, _ name: String) throws {
        var opened = stat(), named = stat()
        guard fstat(fd, &opened) == 0, fstatat(directory, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              opened.st_dev == named.st_dev, opened.st_ino == named.st_ino else {
            throw NativeChatLibraryError.unsafeStorage
        }
    }

    static func lock(_ fd: Int32) throws {
        let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw fail() }
            guard DispatchTime.now().uptimeNanoseconds < deadline else { throw NativeChatLibraryError.lockTimedOut }
            usleep(10_000)
        }
    }

    static func sync(_ fd: Int32) throws {
        while fsync(fd) != 0 { if errno != EINTR { throw fail() } }
    }

    static func durableFile(_ fd: Int32) throws {
        try sync(fd)
        // FULLFSYNC pushes through the device cache on supported macOS volumes.
        if fcntl(fd, F_FULLFSYNC) != 0, errno != ENOTSUP, errno != EINVAL { throw fail() }
    }

    static func read(_ fd: Int32, offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, count >= 0 else { throw NativeChatLibraryError.corrupt }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { raw in
            var consumed = 0
            while consumed < count {
                let n = pread(fd, raw.baseAddress!.advanced(by: consumed), count - consumed, off_t(offset + Int64(consumed)))
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { throw NativeChatLibraryError.corrupt }
                consumed += n
            }
        }
        return data
    }

    static func write(_ fd: Int32, _ data: Data, offset: Int64) throws {
        try data.withUnsafeBytes { raw in
            var written = 0
            while written < data.count {
                let n = pwrite(fd, raw.baseAddress!.advanced(by: written), data.count - written, off_t(offset + Int64(written)))
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { throw fail() }
                written += n
            }
        }
    }

    static func atomic(_ directory: Int32, name: String, data: Data) throws {
        // Validate an existing destination before replacement; never repair unsafe links or modes.
        var existing = stat()
        if fstatat(directory, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
            let current = try file(directory, name); Darwin.close(current)
        } else if errno != ENOENT { throw fail() }
        let temp = ".meta-\(UUID().uuidString).tmp"
        let fd = openat(directory, temp, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw fail() }
        defer { Darwin.close(fd); _ = unlinkat(directory, temp, 0) }
        guard fchmod(fd, 0o600) == 0 else { throw fail() }
        _ = try info(fd)
        try write(fd, data, offset: 0)
        try durableFile(fd)
        try matches(fd, directory, temp)
        guard renameat(directory, temp, directory, name) == 0 else { throw fail() }
        try sync(directory)
    }

    static func names(_ directory: Int32) throws -> [String] {
        let duplicate = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard duplicate >= 0 else { throw fail() }
        guard let stream = fdopendir(duplicate) else { Darwin.close(duplicate); throw fail() }
        defer { closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw fail() }
                return names
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != ".", name != ".." { names.append(name) }
        }
    }

    static func removeChat(_ parent: Int32, name: String) throws {
        let chat = try directory(parent, name)
        defer { Darwin.close(chat) }
        for child in try names(chat) {
            guard child == "meta.json" || child == "messages.jsonl" || child == "context.json" ||
                    child == "sync.json" || child == "tombstone.json" ||
                    (child.hasPrefix(".meta-") && child.hasSuffix(".tmp")) else {
                throw NativeChatLibraryError.unsafeStorage
            }
            let fd = try file(chat, child)
            defer { Darwin.close(fd) }
            try matches(fd, chat, child)
            guard unlinkat(chat, child, 0) == 0 else { throw fail() }
        }
        try sync(chat)
        try matches(chat, parent, name)
        guard unlinkat(parent, name, AT_REMOVEDIR) == 0 else { throw fail() }
        try sync(parent)
    }
}
