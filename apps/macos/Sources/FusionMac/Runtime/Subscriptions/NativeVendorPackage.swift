import CryptoKit
import Darwin
import Foundation

/// A descriptor-derived snapshot binds every copied byte to one verified installation.
struct NativeVendorPackage: Equatable, Sendable {
    struct File: Equatable, Sendable {
        let path: String
        let byteCount: Int
        let digest: String
        let signed: Bool
    }

    let name: String
    let version: String
    let team: String
    let executable: String
    let installCommand: String
    let singleFileSource: Bool
    let files: [File]

    var missingMessage: String { "Fusion needs \(name) \(version). Run: \(installCommand)" }

    func inspect(from source: URL, version: String,
                 signature: (URL, String) throws -> Bool) throws -> NativeVendorPackage {
        guard NativeVendorPrograms.versionParts(version) != nil else { throw NativeVendorPrograms.Failure.incompatible }
        var result: [File] = [], totalBytes = 0, entries = 0
        func record(_ parent: AgentWorkspaceDescriptor, name: String, path: String, url: URL, device: dev_t) throws {
            let descriptor: AgentWorkspaceDescriptor
            do {
                descriptor = try withExtendedLifetime(parent) {
                    try AgentWorkspaceDescriptor(openat(parent.value, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK))
                }
            } catch { throw Self.rejection(path, .unsafeMetadata) }
            var before = stat()
            guard fstat(descriptor.value, &before) == 0, before.st_dev == device,
                  before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1,
                  before.st_mode & 0o7022 == 0, before.st_size >= 0, before.st_size <= 512 * 1024 * 1024,
                  result.count < 1024 else { throw Self.rejection(path, .unsafeMetadata) }
            totalBytes += Int(before.st_size)
            guard totalBytes <= 2 * 1024 * 1024 * 1024 else { throw NativeVendorPrograms.Failure.incompatible }
            let architectures: [(cpu: UInt32, subtype: UInt32, executable: Bool)]?
            do { architectures = try Self.machArchitectures(descriptor) }
            catch { throw Self.rejection(path, .invalidImage) }
            let signed = architectures != nil
            guard path != executable || architectures?.allSatisfy({ $0.executable }) == true else {
                throw Self.rejection(path, .invalidImage)
            }
            let pin = File(path: path, byteCount: Int(before.st_size),
                           digest: try Self.digest(of: descriptor, count: Int(before.st_size)), signed: signed)
            guard lseek(descriptor.value, 0, SEEK_SET) == 0 else { throw NativeVendorPrograms.Failure.incompatible }
            try checkFile(descriptor, pin: pin, url: url, parent: parent,
                allowSourceResourceExecuteMode: true, signature: signature)
            var after = stat()
            guard fstat(descriptor.value, &after) == 0, Self.sameFile(before, after) else {
                throw Self.rejection(path, .contentChanged)
            }
            result.append(pin)
        }
        if singleFileSource {
            let parent = try AgentWorkspaceRoot.openAbsoluteDirectory(source.deletingLastPathComponent().path)
            var info = stat()
            guard fstat(parent.value, &info) == 0 else { throw NativeVendorPrograms.Failure.incompatible }
            try record(parent, name: source.lastPathComponent, path: executable, url: source, device: info.st_dev)
        } else {
            let root = try AgentWorkspaceRoot.openAbsoluteDirectory(source.path)
            var info = stat()
            guard fstat(root.value, &info) == 0, info.st_mode & 0o7022 == 0 else {
                throw NativeVendorPrograms.Failure.incompatible
            }
            func walk(_ directory: AgentWorkspaceDescriptor, prefix: String, depth: Int) throws {
                guard depth < 16 else { throw NativeVendorPrograms.Failure.incompatible }
                for name in try Self.names(directory.value).sorted() {
                    entries += 1
                    let path = prefix + name
                    var child = stat()
                    guard entries <= 4096, path.utf8.count <= 1024,
                          fstatat(directory.value, name, &child, AT_SYMLINK_NOFOLLOW) == 0,
                          child.st_dev == info.st_dev, child.st_mode & 0o7022 == 0 else {
                        throw Self.rejection(path, .unsafeMetadata)
                    }
                    if child.st_mode & S_IFMT == S_IFDIR {
                        let opened: AgentWorkspaceDescriptor
                        do { opened = try openDirectory(directory.value, name: name) }
                        catch { throw Self.rejection(path, .unsafeMetadata) }
                        var actual = stat()
                        guard fstat(opened.value, &actual) == 0, Self.sameNode(child, actual) else {
                            throw Self.rejection(path, .unsafeMetadata)
                        }
                        try walk(opened, prefix: path + "/", depth: depth + 1)
                    } else {
                        try record(directory, name: name, path: path, url: source.appendingPathComponent(path), device: info.st_dev)
                    }
                }
            }
            try walk(root, prefix: "", depth: 0)
            try verifyDirectoryPath(source, identity: info)
        }
        let package = NativeVendorPackage(name: name, version: version, team: team, executable: executable,
            installCommand: installCommand, singleFileSource: singleFileSource, files: result)
        try package.validateManifest()
        return package
    }

    /// Parses bounded Mach-O headers; Security validates the signatures and slice contents.
    static func machArchitectures(_ file: AgentWorkspaceDescriptor) throws -> [(cpu: UInt32, subtype: UInt32, executable: Bool)]? {
        var info = stat()
        guard fstat(file.value, &info) == 0, info.st_size >= 0, info.st_size <= 512 * 1024 * 1024 else {
            throw NativeVendorPrograms.Failure.incompatible
        }
        func bytes(at offset: Int64, count: Int) throws -> [UInt8] {
            var buffer = [UInt8](repeating: 0, count: count)
            guard offset >= 0, offset <= info.st_size, count <= info.st_size - offset,
                  pread(file.value, &buffer, count, offset) == count else { throw NativeVendorPrograms.Failure.incompatible }
            return buffer
        }
        func word(_ bytes: [UInt8], _ offset: Int, little: Bool = false) -> UInt32 {
            let slice = bytes[offset..<(offset + 4)]
            return (little ? Array(slice.reversed()) : Array(slice)).reduce(0) { ($0 << 8) | UInt32($1) }
        }
        func header(at offset: Int64) throws -> (cpu: UInt32, subtype: UInt32, executable: Bool) {
            let data = try bytes(at: offset, count: 28), magic = word(data, 0)
            guard [UInt32(0xfeedface), 0xcefaedfe, 0xfeedfacf, 0xcffaedfe].contains(magic) else {
                throw NativeVendorPrograms.Failure.incompatible
            }
            let little = magic == 0xcefaedfe || magic == 0xcffaedfe
            let type = word(data, 12, little: little)
            // Only launchable images, dylibs and loadable bundles can enter the verified tree.
            guard [UInt32(2), 6, 8].contains(type) else { throw NativeVendorPrograms.Failure.incompatible }
            return (word(data, 4, little: little), word(data, 8, little: little), type == 2)
        }
        guard info.st_size >= 4 else { return nil }
        let magic = word(try bytes(at: 0, count: 4), 0)
        if [UInt32(0xfeedface), 0xcefaedfe, 0xfeedfacf, 0xcffaedfe].contains(magic) {
            return [try header(at: 0)]
        }
        guard [UInt32(0xcafebabe), 0xbebafeca, 0xcafebabf, 0xbfbafeca].contains(magic) else { return nil }
        let little = magic == 0xbebafeca || magic == 0xbfbafeca
        let wide = magic == 0xcafebabf || magic == 0xbfbafeca
        let count = Int(word(try bytes(at: 0, count: 8), 4, little: little)), stride = wide ? 32 : 20
        guard count > 0, count <= 16 else { throw NativeVendorPrograms.Failure.incompatible }
        let tableSize = 8 + count * stride, table = try bytes(at: 0, count: tableSize)
        var result: [(cpu: UInt32, subtype: UInt32, executable: Bool)] = [], regions: [Range<UInt64>] = []
        func field(_ offset: Int) -> UInt64 {
            guard wide else { return UInt64(word(table, offset, little: little)) }
            let first = UInt64(word(table, offset, little: little)), second = UInt64(word(table, offset + 4, little: little))
            return little ? (second << 32) | first : (first << 32) | second
        }
        for index in 0..<count {
            let cursor = 8 + index * stride, offset = field(cursor + 8), size = field(cursor + (wide ? 16 : 12))
            guard offset >= UInt64(tableSize), offset <= UInt64(info.st_size), size >= 28,
                  size <= UInt64(info.st_size) - offset else { throw NativeVendorPrograms.Failure.incompatible }
            let region = offset..<(offset + size)
            guard !regions.contains(where: { $0.overlaps(region) }) else { throw NativeVendorPrograms.Failure.incompatible }
            regions.append(region)
            let slice = try header(at: Int64(offset))
            guard slice.cpu == word(table, cursor, little: little), slice.subtype == word(table, cursor + 4, little: little),
                  !result.contains(where: { $0.cpu == slice.cpu && $0.subtype == slice.subtype }) else {
                throw NativeVendorPrograms.Failure.incompatible
            }
            result.append(slice)
        }
        return result
    }

    func prepare(from source: URL, under directory: URL,
                 signature: (URL, String) throws -> Bool) throws -> URL {
        try validateManifest()
        let owner = try AgentWorkspaceRoot.openAbsoluteDirectory(directory.path)
        var metadata = stat()
        guard fstat(owner.value, &metadata) == 0, metadata.st_uid == getuid(),
              metadata.st_mode & 0o777 == 0o700,
              flock(owner.value, LOCK_EX | LOCK_NB) == 0 else { throw NativeVendorPrograms.Failure.incompatible }
        let root = directory.appendingPathComponent(version, isDirectory: true)
        let selected = root.appendingPathComponent(executable)

        // Retain older copies: an admitted client may still be using them.
        if let existing = try? openDirectory(owner.value, name: version),
           (try? checkedFiles(at: root, directory: existing, single: false, signature: signature)) != nil {
            try verifyDirectoryPath(directory, identity: metadata)
            return selected
        }
        var occupied = stat()
        guard fstatat(owner.value, version, &occupied, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
            // Replacing resources under an active CLI would invalidate its admitted snapshot.
            throw NativeVendorPrograms.Failure.incompatible
        }
        let checked = try checkedFiles(at: source, single: singleFileSource,
            allowSourceResourceExecuteMode: true, signature: signature)
        let stageName = ".stage-" + UUID().uuidString
        let stage = directory.appendingPathComponent(stageName, isDirectory: true)
        guard mkdirat(owner.value, stageName, 0o700) == 0 else { throw NativeVendorPrograms.Failure.incompatible }
        defer {
            var remaining = 4096
            try? removeDirectory(owner.value, name: stageName, device: metadata.st_dev, depth: 0, remaining: &remaining)
        }
        let staging = try openDirectory(owner.value, name: stageName)

        for (pin, input) in zip(files, checked) {
            let path = pin.path.split(separator: "/").map(String.init)
            let parent = try openParents(staging, components: path.dropLast(), create: true)
            let target = try withExtendedLifetime(parent) {
                try AgentWorkspaceDescriptor(openat(parent.value, path.last!,
                    O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, pin.signed ? 0o500 : 0o400))
            }
            try copy(input, to: target, count: pin.byteCount)
            guard fsync(target.value) == 0 else { throw NativeVendorPrograms.Failure.incompatible }
            withExtendedLifetime(target) {}
        }
        _ = try checkedFiles(at: stage, directory: staging, single: false, signature: signature)
        try verifyDirectoryPath(directory, identity: metadata)
        let flags = UInt32(RENAME_NOFOLLOW_ANY | RENAME_RESOLVE_BENEATH)
        guard renameatx_np(owner.value, stageName, owner.value, version, flags | UInt32(RENAME_EXCL)) == 0 else {
            throw NativeVendorPrograms.Failure.incompatible
        }
        try verifyDirectoryPath(directory, identity: metadata)
        return selected
    }

    private func checkedFiles(at root: URL, directory: AgentWorkspaceDescriptor? = nil, single: Bool,
                              allowSourceResourceExecuteMode: Bool = false,
                              signature: (URL, String) throws -> Bool) throws -> [AgentWorkspaceDescriptor] {
        var rootInfo = stat()
        if lstat(root.path, &rootInfo) != 0 {
            throw errno == ENOENT ? NativeVendorPrograms.Failure.missing : .incompatible
        }
        let base: AgentWorkspaceDescriptor
        if single {
            guard rootInfo.st_mode & S_IFMT == S_IFREG else { throw NativeVendorPrograms.Failure.incompatible }
            base = try AgentWorkspaceRoot.openAbsoluteDirectory(root.deletingLastPathComponent().path)
        } else {
            guard rootInfo.st_mode & S_IFMT == S_IFDIR, rootInfo.st_mode & 0o7022 == 0,
                  directory == nil || (rootInfo.st_uid == getuid() && rootInfo.st_mode & 0o777 == 0o700)
            else { throw NativeVendorPrograms.Failure.incompatible }
            base = try directory ?? AgentWorkspaceRoot.openAbsoluteDirectory(root.path)
            var opened = stat()
            guard fstat(base.value, &opened) == 0, Self.sameNode(rootInfo, opened) else {
                throw NativeVendorPrograms.Failure.incompatible
            }
            try checkTree(base, device: opened.st_dev)
        }
        return try files.map { pin in
            let url = single ? root : root.appendingPathComponent(pin.path)
            let path = pin.path.split(separator: "/").map(String.init)
            let parent: AgentWorkspaceDescriptor
            let file: AgentWorkspaceDescriptor
            do {
                parent = try openParents(base, components: single ? [] : path.dropLast(), create: false)
                file = try withExtendedLifetime(parent) {
                    try AgentWorkspaceDescriptor(openat(parent.value, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK))
                }
            } catch { throw Self.rejection(pin.path, .unsafeMetadata) }
            try checkFile(file, pin: pin, url: url, parent: parent,
                allowSourceResourceExecuteMode: allowSourceResourceExecuteMode, signature: signature)
            return file
        }
    }

    func verifyExecutable(at url: URL) throws {
        try validateManifest()
        var root = url
        for _ in executable.split(separator: "/") { root.deleteLastPathComponent() }
        guard root.appendingPathComponent(executable).path == url.path else {
            throw NativeVendorPrograms.Failure.incompatible
        }
        var info = stat()
        guard lstat(root.path, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o777 == 0o700 else {
            throw NativeVendorPrograms.Failure.incompatible
        }
        _ = try checkedFiles(at: root, single: false, signature: NativeVendorPrograms.verifySignature)
    }

    /// Metadata is read from the same covered private snapshot, never from a version-name hint.
    func resource(_ path: String, beside executableURL: URL, maximum: Int) throws -> Data {
        guard let pin = files.first(where: { $0.path == path }), !pin.signed,
              pin.byteCount <= maximum else { throw NativeVendorPrograms.Failure.incompatible }
        var root = executableURL
        for _ in executable.split(separator: "/") { root.deleteLastPathComponent() }
        let parent = try AgentWorkspaceRoot.openAbsoluteDirectory(root.path)
        let components = path.split(separator: "/").map(String.init)
        let directory = try openParents(parent, components: components.dropLast(), create: false)
        let file = try withExtendedLifetime(directory) {
            try AgentWorkspaceDescriptor(openat(directory.value, components.last!, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK))
        }
        let url = root.appendingPathComponent(path)
        try checkFile(file, pin: pin, url: url, parent: directory, signature: NativeVendorPrograms.verifySignature)
        guard lseek(file.value, 0, SEEK_SET) == 0 else { throw NativeVendorPrograms.Failure.incompatible }
        let data = try FileHandle(fileDescriptor: file.value, closeOnDealloc: false).read(upToCount: maximum + 1) ?? Data()
        guard data.count == pin.byteCount,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == pin.digest else {
            throw NativeVendorPrograms.Failure.incompatible
        }
        return data
    }

    private func validateManifest() throws {
        guard NativeVendorPrograms.versionParts(version) != nil,
              !files.isEmpty, files.count <= 1024, Set(files.map(\.path)).count == files.count,
              files.contains(where: { $0.path == executable && $0.signed }) else {
            throw NativeVendorPrograms.Failure.incompatible
        }
        var bytes = 0
        for file in files {
            guard Self.safeRelativePath(file.path) != nil,
                  file.byteCount >= 0, file.byteCount <= 512 * 1024 * 1024,
                  file.digest.count == 64 else { throw NativeVendorPrograms.Failure.incompatible }
            bytes += file.byteCount
            guard bytes <= 2 * 1024 * 1024 * 1024 else { throw NativeVendorPrograms.Failure.incompatible }
        }
    }

    private func copy(_ source: AgentWorkspaceDescriptor, to target: AgentWorkspaceDescriptor, count: Int) throws {
        var before = stat(), after = stat()
        guard fstat(source.value, &before) == 0, before.st_size == count,
              lseek(source.value, 0, SEEK_SET) == 0 else { throw NativeVendorPrograms.Failure.incompatible }
        var buffer = [UInt8](repeating: 0, count: min(max(count, 1), 262_144))
        var remaining = count
        while remaining > 0 {
            let want = min(remaining, buffer.count)
            let got = buffer.withUnsafeMutableBytes { raw -> Int in
                while true {
                    let n = Darwin.read(source.value, raw.baseAddress, want)
                    if n < 0 && errno == EINTR { continue }
                    return n
                }
            }
            guard got > 0 else { throw NativeVendorPrograms.Failure.incompatible }
            var written = 0
            while written < got {
                let n = buffer.withUnsafeBytes { raw -> Int in
                    while true {
                        let w = Darwin.write(target.value, raw.baseAddress?.advanced(by: written), got - written)
                        if w < 0 && errno == EINTR { continue }
                        return w
                    }
                }
                guard n > 0 else { throw NativeVendorPrograms.Failure.incompatible }
                written += n
            }
            remaining -= got
        }
        guard fstat(source.value, &after) == 0, Self.sameFile(before, after) else {
            throw NativeVendorPrograms.Failure.incompatible
        }
    }

    private func checkFile(_ file: AgentWorkspaceDescriptor, pin: File, url: URL,
                           parent: AgentWorkspaceDescriptor, allowSourceResourceExecuteMode: Bool = false,
                           signature: (URL, String) throws -> Bool) throws {
        var before = stat(), after = stat(), named = stat(), absolute = stat()
        guard fstat(file.value, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_nlink == 1, before.st_mode & 0o7022 == 0, before.st_size == pin.byteCount else {
            throw Self.rejection(pin.path, .unsafeMetadata)
        }
        if !pin.signed {
            // Some vendor resources arrive with 0755 metadata. They remain
            // unsigned data, are copied as 0400, and never enter the map-exec list.
            // Only original-source inspection/copy can tolerate those mode bits.
            guard pin.path != executable,
                  !["dylib", "so", "bundle"].contains(url.pathExtension.lowercased()),
                  allowSourceResourceExecuteMode || before.st_mode & 0o111 == 0 else {
                throw Self.rejection(pin.path, .unsignedExecutableContent)
            }
            let architectures: [(cpu: UInt32, subtype: UInt32, executable: Bool)]?
            do { architectures = try Self.machArchitectures(file) }
            catch { throw Self.rejection(pin.path, .invalidImage) }
            guard architectures == nil else { throw Self.rejection(pin.path, .unsignedExecutableContent) }
            if allowSourceResourceExecuteMode, before.st_mode & 0o111 != 0 {
                let prefixCount = min(2, pin.byteCount)
                var prefix = [UInt8](repeating: 0, count: prefixCount)
                guard pread(file.value, &prefix, prefixCount, 0) == prefixCount,
                      prefix != [0x23, 0x21] else {
                    throw Self.rejection(pin.path, .unsignedExecutableContent)
                }
            }
        }
        guard (try Self.digest(of: file, count: pin.byteCount)) == pin.digest,
              lstat(url.path, &absolute) == 0, Self.sameFile(before, absolute) else {
            throw Self.rejection(pin.path, .contentChanged)
        }
        if pin.signed {
            do {
                guard try autoreleasepool(invoking: { try signature(url, team) }) else { throw NativeVendorPrograms.VerificationReason.signatureRejected }
            } catch let reason as NativeVendorPrograms.VerificationReason {
                throw Self.rejection(pin.path, reason)
            } catch {
                throw Self.rejection(pin.path, .signatureRejected)
            }
        }
        guard fstat(file.value, &after) == 0, Self.sameFile(before, after),
              fstatat(parent.value, url.lastPathComponent, &named, AT_SYMLINK_NOFOLLOW) == 0,
              Self.sameFile(before, named) else { throw Self.rejection(pin.path, .contentChanged) }
    }

    static func safeRelativePath(_ path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 16, path.utf8.count <= 1024,
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.allSatisfy {
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
              } }) else { return nil }
        return path
    }

    private static func rejection(_ path: String, _ reason: NativeVendorPrograms.VerificationReason) -> NativeVendorPrograms.PackageRejection {
        .init(relativePath: safeRelativePath(path), reason: reason)
    }

    private func checkTree(_ root: AgentWorkspaceDescriptor, device: dev_t) throws {
        var pendingFiles = Set(files.map(\.path))
        var directories = Set<String>()
        for file in pendingFiles {
            var parent = file.split(separator: "/").dropLast()
            while !parent.isEmpty {
                directories.insert(parent.joined(separator: "/"))
                parent = parent.dropLast()
            }
        }
        var remaining = 4096
        func walk(_ fd: Int32, prefix: String, depth: Int) throws {
            guard depth < 16 else { throw NativeVendorPrograms.Failure.incompatible }
            for name in try Self.names(fd) {
                remaining -= 1
                guard remaining >= 0 else { throw NativeVendorPrograms.Failure.incompatible }
                let path = prefix + name
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      info.st_dev == device, info.st_mode & 0o7022 == 0 else {
                    throw Self.rejection(path, .unsafeMetadata)
                }
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    guard directories.remove(path) != nil else { throw Self.rejection(path, .unsafeMetadata) }
                    let child: AgentWorkspaceDescriptor
                    do { child = try openDirectory(fd, name: name) }
                    catch { throw Self.rejection(path, .unsafeMetadata) }
                    var opened = stat()
                    guard fstat(child.value, &opened) == 0, Self.sameNode(info, opened) else {
                        throw Self.rejection(path, .unsafeMetadata)
                    }
                    try walk(child.value, prefix: path + "/", depth: depth + 1)
                case S_IFREG:
                    guard pendingFiles.remove(path) != nil else { throw Self.rejection(path, .unsafeMetadata) }
                default:
                    throw Self.rejection(path, .unsafeMetadata)
                }
            }
        }
        try walk(root.value, prefix: "", depth: 0)
        guard pendingFiles.isEmpty, directories.isEmpty else { throw NativeVendorPrograms.Failure.incompatible }
    }

    private func openDirectory(_ parent: Int32, name: String) throws -> AgentWorkspaceDescriptor {
        try AgentWorkspaceDescriptor(openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
    }

    private func openParents(_ base: AgentWorkspaceDescriptor, components: ArraySlice<String>,
                             create: Bool) throws -> AgentWorkspaceDescriptor {
        var parent = base
        for name in components {
            if create {
                guard mkdirat(parent.value, name, 0o700) == 0 || errno == EEXIST else {
                    throw NativeVendorPrograms.Failure.incompatible
                }
            }
            parent = try openDirectory(parent.value, name: name)
        }
        return parent
    }

    private func verifyDirectoryPath(_ url: URL, identity: stat) throws {
        let descriptor = try AgentWorkspaceRoot.openAbsoluteDirectory(url.path)
        var current = stat()
        guard fstat(descriptor.value, &current) == 0, Self.sameNode(identity, current) else {
            throw NativeVendorPrograms.Failure.incompatible
        }
    }

    static func names(_ directory: Int32) throws -> [String] {
        let fd = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw NativeVendorPrograms.Failure.incompatible }
        guard let stream = fdopendir(fd) else {
            Darwin.close(fd)
            throw NativeVendorPrograms.Failure.incompatible
        }
        defer { closedir(stream) }
        var result: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw NativeVendorPrograms.Failure.incompatible }
                return result
            }
            let count = Int(entry.pointee.d_namlen)
            guard let name = withUnsafeBytes(of: entry.pointee.d_name, {
                String(bytes: $0.prefix(count), encoding: .utf8)
            }), !name.contains("/"), !name.contains("\0") else { throw NativeVendorPrograms.Failure.incompatible }
            if name == "." || name == ".." { continue }
            guard result.count < 4096 else { throw NativeVendorPrograms.Failure.incompatible }
            result.append(name)
        }
    }

    private func removeDirectory(_ parent: Int32, name: String, device: dev_t, depth: Int,
                                 remaining: inout Int) throws {
        let descriptor = try openDirectory(parent, name: name)
        var original = stat()
        guard depth < 16, fstat(descriptor.value, &original) == 0, original.st_dev == device,
              original.st_uid == getuid(), original.st_mode & 0o777 == 0o700 else {
            throw NativeVendorPrograms.Failure.incompatible
        }
        for child in try Self.names(descriptor.value) {
            var info = stat()
            guard remaining > 0, fstatat(descriptor.value, child, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_dev == device, info.st_uid == getuid() else { throw NativeVendorPrograms.Failure.incompatible }
            remaining -= 1
            if info.st_mode & S_IFMT == S_IFDIR {
                try removeDirectory(descriptor.value, name: child, device: device, depth: depth + 1, remaining: &remaining)
            } else {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                      unlinkat(descriptor.value, child, 0) == 0 else { throw NativeVendorPrograms.Failure.incompatible }
            }
        }
        var current = stat()
        guard fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0, Self.sameNode(original, current),
              unlinkat(parent, name, AT_REMOVEDIR) == 0 else { throw NativeVendorPrograms.Failure.incompatible }
    }

    static func digest(of file: AgentWorkspaceDescriptor, count: Int) throws -> String {
        var hash = SHA256()
        var buffer = [UInt8](repeating: 0, count: min(max(count, 1), 262_144))
        var offset: Int64 = 0
        var remaining = count
        while remaining > 0 {
            let want = min(remaining, buffer.count)
            let got = buffer.withUnsafeMutableBytes { raw -> Int in
                while true {
                    let n = pread(file.value, raw.baseAddress, want, offset)
                    if n < 0 && errno == EINTR { continue }
                    return n
                }
            }
            guard got > 0 else { throw NativeVendorPrograms.Failure.incompatible }
            buffer.withUnsafeBytes { raw in
                hash.update(bufferPointer: UnsafeRawBufferPointer(start: raw.baseAddress, count: got))
            }
            offset += Int64(got)
            remaining -= got
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func sameNode(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_gen == b.st_gen
    }

    private static func sameFile(_ a: stat, _ b: stat) -> Bool {
        sameNode(a, b) && a.st_size == b.st_size &&
            a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }
}
