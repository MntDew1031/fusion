import Darwin
import Foundation
import XCTest

/// A private root for XCTest writes. Only the directory minted by mkdtemp is removed.
final class DisposableTestRoot {
    enum Failure: Error { case creation, invalidFixtureName }
    let url: URL
    private var removed = false

    init() throws {
        guard let base = Self.physicalTemporaryDirectory() else { throw Failure.creation }
        var template = Array((base.path + "/fusion-test-XXXXXX").utf8CString)
        let path = template.withUnsafeMutableBufferPointer { buffer in
            buffer.baseAddress.flatMap { mkdtemp($0) }.map { String(cString: $0) }
        }
        guard let path else { throw Failure.creation }
        url = URL(fileURLWithPath: path, isDirectory: true)
    }

    func remove() throws {
        guard !removed else { return }
        try FileManager.default.removeItem(at: url)
        removed = true
    }

    deinit { try? remove() }

    /// Capture evidence intentionally survives the test. The caller creates a
    /// unique directory under the system temporary root before opting in.
    static func isCapturePath(_ raw: String, prefix: String) -> Bool {
        guard let base = physicalTemporaryDirectory() else { return false }
        // Foundation standardization can rewrite /private/var and /private/tmp
        // to symlink spellings. Compare physical directories and require the
        // caller's raw path to match the physical child exactly.
        guard let root = physicalDirectory(raw), root.path == raw,
              physicalDirectory(root.deletingLastPathComponent().path)?.path == base.path,
              root.lastPathComponent.hasPrefix(prefix),
              UUID(uuidString: String(root.lastPathComponent.dropFirst(prefix.count))) != nil,
              !root.lastPathComponent.contains("/") else { return false }
        var info = stat()
        guard lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
            return false
        }
        return true
    }

    private static func physicalTemporaryDirectory() -> URL? {
        validatedTemporaryDirectory(FileManager.default.temporaryDirectory)
    }

    static func validatedTemporaryDirectory(_ candidate: URL) -> URL? {
        guard candidate.isFileURL, let physical = physicalDirectory(candidate.path) else { return nil }
        // The configured temporary directory may be an override or a symlink.
        // Resolve it before checking against roots supplied by macOS.
        let size = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        guard size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) == size else { return nil }
        let roots = [String(cString: buffer), "/private/tmp", "/private/var/tmp"].compactMap(physicalDirectory)
        guard roots.contains(where: { physical.path == $0.path || physical.path.hasPrefix($0.path + "/") })
        else { return nil }
        return physical
    }

    private static func physicalDirectory(_ candidate: String) -> URL? {
        guard let path = realpath(candidate, nil) else { return nil }
        defer { free(path) }
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }
}

extension XCTestCase {
    /// A fresh, nonexistent child of a test-owned root, removed at teardown.
    func disposablePath(_ name: String = "state") throws -> URL {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            throw DisposableTestRoot.Failure.invalidFixtureName
        }
        let owner = try DisposableTestRoot()
        addTeardownBlock { try owner.remove() }
        return owner.url.appendingPathComponent(name + "-" + UUID().uuidString)
    }
}
