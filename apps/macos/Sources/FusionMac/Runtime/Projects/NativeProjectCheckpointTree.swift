import Darwin
import Foundation
import FusionCore

/// The root's metadata belongs to NativeProjectCheckpointFile. Its children are
/// encoded in raw-name order so two observations can be compared byte for byte.
enum NativeProjectCheckpointTree {
    private typealias Files = NativeProjectCheckpointFiles
    private typealias Failure = NativeProjectCheckpointFiles.Failure
    private static let fs = ProjectContentPOSIXFileSystem()
    private static let maximumChildren = NativeProjectCheckpointStore.maximumFileCount - 1

    private struct Node: Codable {
        let path: [Data]
        let mode: UInt16
        let group: UInt32
        let provenance: Data?
        let bytes: Data? // nil for directories, including empty ones
    }

    static func empty() throws -> Data { try encode([]) }

    static func capture(directory: Int32, stripRootPickerMarker: Bool = false, check: () throws -> Void) throws -> Data {
        try check()
        let root = try fs.metadata(of: directory)
        guard root.identity.isDirectory, try fs.isLocalAPFS(directory) else { throw Failure.unsupportedMetadata }
        _ = try NativeAgentFileMetadata.requirePlainMetadata(directory, stripPickerMarker: stripRootPickerMarker)
        var nodes: [Node] = []
        var witnesses: [ProjectRelativePath: ProjectContentMetadata] = [:]
        var total = 0

        func walk(_ parent: Int32, _ path: ProjectRelativePath, verifying: Bool,
                  validateParent: () throws -> Void) throws {
            try validateParent()
            for name in try names(in: parent, check: validateParent) {
                try validateParent()
                let child = try path.appending(name)
                try Files.validate(child)
                let named = try fs.metadata(at: name.bytes, in: parent)
                let isDirectory = named.identity.isDirectory
                guard named.identity.device == root.identity.device,
                      isDirectory || (named.identity.fileType == mode_t(S_IFREG) && named.linkCount == 1)
                else { throw Failure.unsupportedMetadata }
                if verifying {
                    guard witnesses.removeValue(forKey: child) == named else { throw Failure.changed }
                } else {
                    guard nodes.count < maximumChildren else { throw Failure.tooLarge }
                    guard witnesses.updateValue(named, forKey: child) == nil else { throw Failure.changed }
                }
                let fd = try isDirectory ? fs.openDirectory(at: name.bytes, in: parent) : fs.openFile(at: name.bytes, in: parent)
                defer { fs.close(fd) }
                func validateChild() throws {
                    try validateParent()
                    guard try fs.metadata(of: fd) == named, try fs.metadata(at: name.bytes, in: parent) == named else {
                        throw Failure.changed
                    }
                }
                try validateChild()
                if !verifying {
                    _ = try NativeAgentFileMetadata.requirePlainMetadata(fd)
                    var attributes = stat()
                    guard fstat(fd, &attributes) == 0 else { throw Failure.unavailable }
                    var bytes: Data?
                    if !isDirectory {
                        guard named.byteCount >= 0, named.byteCount <= Files.maximumFileBytes - total else {
                            throw Failure.tooLarge
                        }
                        total += Int(named.byteCount)
                        var content = Data()
                        while content.count < Int(named.byteCount) {
                            try validateChild()
                            let chunk = try fs.read(fd, offset: content.count, count: min(16_384, Int(named.byteCount) - content.count))
                            guard !chunk.isEmpty else { throw Failure.changed }
                            content.append(chunk)
                        }
                        bytes = content
                    }
                    nodes.append(Node(path: child.components.map(\.bytes), mode: UInt16(named.mode & 0o777),
                                      group: attributes.st_gid, provenance: nil, bytes: bytes))
                }
                if isDirectory { try walk(fd, child, verifying: verifying, validateParent: validateChild) }
                try validateChild()
            }
            try validateParent()
        }

        func validateRoot() throws {
            try check()
            guard try fs.metadata(of: directory) == root else { throw Failure.changed }
        }
        try walk(directory, .root, verifying: false, validateParent: validateRoot)
        // Editing an already-scanned leaf need not change its parent's stamps.
        try walk(directory, .root, verifying: true, validateParent: validateRoot)
        guard witnesses.isEmpty else { throw Failure.changed }
        return try encode(nodes)
    }

    static func metrics(_ data: Data) throws -> (entries: Int, bytes: Int) {
        let nodes = try decode(data)
        return (nodes.count + 1, nodes.reduce(0) { $0 + ($1.node.bytes?.count ?? 0) })
    }

    static func valid(_ data: Data) -> Bool { (try? decode(data)) != nil }

    static func hasSameContents(_ first: Data, _ second: Data) -> Bool {
        guard let lhs = try? decode(first), let rhs = try? decode(second), lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { left, right in
            left.path == right.path && left.node.mode == right.node.mode && left.node.group == right.node.group &&
                left.node.bytes == right.node.bytes
        }
    }

    /// Only populate an empty staging directory. Publication and recovery are
    /// owned by the checkpoint writer, which reobserves the stage before rename.
    static func populate(_ data: Data, directory: Int32, check: () throws -> Void) throws {
        try check()
        let nodes = try decode(data)
        let children = Dictionary(grouping: nodes, by: { $0.path.parent! })
        let root = try fs.metadata(of: directory)
        guard root.identity.isDirectory, try fs.isLocalAPFS(directory) else { throw Failure.unsupportedMetadata }

        func fill(_ parent: Int32, _ path: ProjectRelativePath, validateParent: () throws -> Void) throws {
            try validateParent()
            _ = try NativeAgentFileMetadata.requirePlainMetadata(parent)
            guard try names(in: parent, check: validateParent).isEmpty else { throw Failure.changed }
            for (child, node) in children[path, default: []] {
                try validateParent()
                let name = child.components.last!.bytes
                let fd: Int32
                if node.bytes == nil {
                    guard try Files.withName(name, { mkdirat(parent, $0, 0o700) }) == 0 else {
                        throw Files.systemFailure(otherwise: .changed)
                    }
                    fd = try Files.withName(name) { openat(parent, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
                } else {
                    fd = try Files.withName(name) { openat(parent, $0, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) }
                }
                guard fd >= 0 else { throw Files.systemFailure(otherwise: .changed) }
                defer { fs.close(fd) }
                let created = try fs.metadata(of: fd).identity
                guard created.device == root.identity.device else { throw Failure.changed }
                func validateChild() throws {
                    try validateParent()
                    let held = try fs.metadata(of: fd)
                    guard try fs.metadata(at: name, in: parent) == held, held.identity == created,
                          node.bytes == nil ? created.isDirectory : (created.fileType == mode_t(S_IFREG) && held.linkCount == 1)
                    else { throw Failure.changed }
                }
                try validateChild()
                if let bytes = node.bytes {
                    try Files.write(bytes, descriptor: fd, check: validateChild)
                } else {
                    try fill(fd, child, validateParent: validateChild)
                }
                try validateChild()
                guard fchown(fd, geteuid(), node.group) == 0, fchmod(fd, node.mode) == 0 else { throw Files.systemFailure() }
                guard fsync(fd) == 0 else { throw Files.systemFailure() }
                try validateChild()
            }
        }
        try fill(directory, .root, validateParent: check)
        guard fsync(directory) == 0 else { throw Files.systemFailure() }
        guard hasSameContents(try capture(directory: directory, check: check), data) else { throw Failure.changed }
    }

    private static func encode(_ nodes: [Node]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(nodes)
        guard data.count <= Files.maximumFileBytes else { throw Failure.tooLarge }
        return data
    }

    private static func decode(_ data: Data) throws -> [(path: ProjectRelativePath, node: Node)] {
        guard data.count <= Files.maximumFileBytes, let nodes = try? JSONDecoder().decode([Node].self, from: data),
              nodes.count <= maximumChildren else { throw Failure.invalidSnapshot }
        var directories: Set<ProjectRelativePath> = [.root]
        var previous: [Data] = []
        let validated = try nodes.map { node in
            let path = try ProjectRelativePath(components: node.path.map { try ProjectRawName(bytes: $0) })
            try Files.validate(path)
            guard let parent = path.parent, directories.contains(parent), node.mode & ~UInt16(0o777) == 0,
                  (node.provenance?.count ?? 0) <= 256,
                  previous.lexicographicallyPrecedes(node.path, by: { $0.lexicographicallyPrecedes($1) }) else {
                throw Failure.invalidSnapshot
            }
            previous = node.path
            if node.bytes == nil { directories.insert(path) }
            return (path: path, node: node)
        }
        guard try encode(nodes) == data else { throw Failure.invalidSnapshot }
        return validated
    }

    private static func names(in directory: Int32, check: () throws -> Void) throws -> [ProjectRawName] {
        let fd = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unavailable }
        guard let stream = fdopendir(fd) else { Darwin.close(fd); throw Failure.unavailable }
        defer { closedir(stream) }
        var result: [ProjectRawName] = []
        while true {
            try check()
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw Failure.unavailable }
                break
            }
            let count = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { Data($0.prefix(count)) }
            if name == Data([46]) || name == Data([46, 46]) { continue }
            guard result.count < maximumChildren else { throw Failure.tooLarge }
            result.append(try ProjectRawName(bytes: name))
        }
        return result.sorted { $0.bytes.lexicographicallyPrecedes($1.bytes) }
    }
}
