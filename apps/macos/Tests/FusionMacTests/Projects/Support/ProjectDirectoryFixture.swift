import Darwin
import Foundation

/// Empty files and directory names only, under a unique test-owned temporary
/// directory. Never points at an existing checkout or needs user folder access.
final class ProjectDirectoryFixture {
    enum Failure: Error { case creation, invalidCount, invalidRelativePath }
    let root: URL
    private var isRemoved = false

    init(parentPath: String = NSTemporaryDirectory()) throws {
        // Canonicalize only the caller-selected fixture base during setup.
        // Production descriptor traversal must not use realpath as containment.
        guard let resolved = Darwin.realpath(parentPath, nil) else { throw Failure.creation }
        let temporaryBase = String(cString: resolved)
        Darwin.free(resolved)
        var template = Array((temporaryBase + "/fusion-project-fixture-XXXXXX").utf8CString)
        guard let path = mkdtemp(&template) else { throw Failure.creation }
        root = URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    /// Generates a directory with many entries without reading their contents.
    /// visibleTail is created last, but filesystem enumeration order is not
    /// promised. Use an injected ordered stream for last-raw-entry reader tests.
    @discardableResult
    func flat(count: Int = 10_000, hidden: Bool = false, visibleTail: Bool = false) throws -> URL {
        guard (0...20_000).contains(count) else { throw Failure.invalidCount }
        let directory = try makeDirectory("flat-\(UUID().uuidString)")
        for index in 0..<count {
            try emptyFile(directory.appendingPathComponent(String(format: "%@entry-%05d.swift", hidden ? "." : "", index)))
        }
        if visibleTail { try emptyFile(directory.appendingPathComponent("visible-tail.swift")) }
        return directory
    }

    /// A deterministic 100 x 100 shape for proving unopened descendants stay lazy.
    @discardableResult
    func nested() throws -> URL {
        let directory = try makeDirectory("nested-\(UUID().uuidString)")
        for group in 0..<100 {
            let child = directory.appendingPathComponent(String(format: "group-%03d", group), isDirectory: true)
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            for index in 0..<100 {
                try emptyFile(child.appendingPathComponent(String(format: "entry-%03d.swift", index)))
            }
        }
        return directory
    }

    @discardableResult
    func makeDirectory(_ component: String) throws -> URL {
        guard !component.isEmpty, component != ".", component != "..",
              !component.contains("/"), !component.contains("\0") else { throw Failure.invalidRelativePath }
        let url = root.appendingPathComponent(component, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    func remove() throws {
        guard !isRemoved else { return }
        // Only the private URL minted by mkdtemp is ever passed to removal.
        try FileManager.default.removeItem(at: root)
        isRemoved = true
    }

    deinit { try? remove() }

    private func emptyFile(_ url: URL) throws {
        let fd = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600) } ?? -1
        }
        guard fd >= 0 else { throw Failure.creation }
        Darwin.close(fd)
    }
}
