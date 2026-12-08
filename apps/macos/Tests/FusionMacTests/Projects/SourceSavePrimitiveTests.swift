import Darwin
import Foundation
import XCTest

/// Real-disk observations for selecting a future primitive. These tests grant
/// no application authority and are not a crash, sandbox or universal CAS proof.
final class SourceSavePrimitiveTests: XCTestCase {
    func testCoordinatedReplacementCommitsExactBoundedTextAndRetainsOriginalBackup() throws {
        let fixture = try SourceSaveFixture(); defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()
        let bom = Data([0xEF, 0xBB, 0xBF])
        let cases: [(Data, Data)] = [
            (Data("old\n".utf8), Data("new\r\nlast\r".utf8)),
            (bom + Data("old\r\n".utf8), bom + Data("new\nnext\r\n".utf8)),
            (Data("é\n".utf8), Data("e\u{301}".utf8)),
            (Data("nonempty".utf8), Data()),
        ]
        for (index, bytes) in cases.enumerated() {
            let source = try fixture.createSource(name: "source-\(index).txt", bytes: bytes.0)
            let original = try descriptor(source)
            let backupName = "fusion-retained-\(UUID().uuidString).backup"
            let observation = try fixture.replace(source: source, proposed: bytes.1,
                backupName: backupName, options: [.withoutDeletingBackupItem])
            XCTAssertEqual(observation.coordinatedURL.standardizedFileURL, source.standardizedFileURL)
            XCTAssertEqual(try Data(contentsOf: source), bytes.1)
            XCTAssertEqual(try Data(contentsOf: observation.backupURL), bytes.0)
            XCTAssertTrue(try descriptor(source).isRegular)
            XCTAssertTrue(try descriptor(observation.backupURL).isRegular)
            XCTAssertEqual(try descriptor(source).identity, observation.stagedIdentity,
                "The actual staged object must now occupy the source namespace")
            XCTAssertEqual(try descriptor(observation.backupURL).identity, original.identity,
                "The retained backup must be the displaced original object")
            XCTAssertFalse(FileManager.default.fileExists(atPath: observation.stagedURL.path))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: observation.replacementDirectory.path), [])
        }
    }

    func testObservedDefaultMetadataUsesOriginalModeButNewItemExtendedAttributesAndResourceFork() throws {
        let fixture = try SourceSaveFixture(); defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()
        let source = try fixture.createSource(name: "executable.swift", bytes: Data("old\n".utf8))
        XCTAssertEqual(Darwin.chmod(source.path, 0o755), 0)
        try setExtendedAttribute(Data("old-xattr".utf8), name: SourceSaveFixture.syntheticXattr, at: source)
        try setExtendedAttribute(Data("old-resource-fork".utf8), name: SourceSaveFixture.resourceForkXattr, at: source)
        let original = try descriptor(source)
        let observation = try fixture.replace(source: source, proposed: Data("new\r\n".utf8),
            backupName: "fusion-metadata-\(UUID().uuidString).backup", options: [.withoutDeletingBackupItem]) { staged in
                guard Darwin.chmod(staged.path, 0o600) == 0 else { throw POSIXError.current }
                try setExtendedAttribute(Data("new-xattr".utf8), name: SourceSaveFixture.syntheticXattr, at: staged)
                try setExtendedAttribute(Data("new-resource-fork".utf8), name: SourceSaveFixture.resourceForkXattr, at: staged)
            }
        let replaced = try descriptor(source), backup = try descriptor(observation.backupURL)
        XCTAssertEqual(replaced.permissions, 0o755, "Observed on this host: default replacement adjusted the new item to the original executable mode")
        XCTAssertEqual(backup.permissions, original.permissions)
        XCTAssertEqual(try extendedAttribute(SourceSaveFixture.syntheticXattr, at: source), Data("new-xattr".utf8),
            "Observed on this host: the result kept the staged item's ordinary xattr")
        XCTAssertEqual(try extendedAttribute(SourceSaveFixture.resourceForkXattr, at: source), Data("new-resource-fork".utf8),
            "Observed on this host: the result kept the staged item's resource fork")
        XCTAssertEqual(try extendedAttribute(SourceSaveFixture.syntheticXattr, at: observation.backupURL), Data("old-xattr".utf8))
        XCTAssertEqual(try extendedAttribute(SourceSaveFixture.resourceForkXattr, at: observation.backupURL), Data("old-resource-fork".utf8))
        XCTAssertEqual(replaced.identity, observation.stagedIdentity)
        XCTAssertEqual(backup.identity, original.identity)
    }

    func testDefaultSuccessfulReplacementDeletesItsTemporaryBackup() throws {
        let fixture = try SourceSaveFixture(); defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()
        let source = try fixture.createSource(name: "default-cleanup.txt", bytes: Data("original".utf8))
        let original = try descriptor(source)
        let observation = try fixture.replace(source: source, proposed: Data("replacement".utf8),
            backupName: "fusion-default-\(UUID().uuidString).backup", options: [])
        XCTAssertEqual(try Data(contentsOf: source), Data("replacement".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: observation.backupURL.path),
            "The API's successful default behavior removes its backup")
        XCTAssertNotEqual(try descriptor(source).identity, original.identity)
        XCTAssertEqual(try descriptor(source).identity, observation.stagedIdentity)
    }

    func testExistingBackupNameIsActuallyRemovedAndReplacedByOriginal() throws {
        let fixture = try SourceSaveFixture(); defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()
        let originalBytes = Data("original".utf8), sentinelBytes = Data("preexisting-backup-sentinel".utf8)
        let source = try fixture.createSource(name: "collision-source.txt", bytes: originalBytes)
        let original = try descriptor(source)
        let backupName = "fusion-deliberate-collision.backup"
        let preexisting = try fixture.createSource(name: backupName, bytes: sentinelBytes)
        let preexistingIdentity = try descriptor(preexisting).identity
        let observation = try fixture.replace(source: source, proposed: Data("replacement".utf8),
            backupName: backupName, options: [.withoutDeletingBackupItem])
        XCTAssertEqual(observation.backupURL, preexisting)
        XCTAssertEqual(try Data(contentsOf: source), Data("replacement".utf8))
        XCTAssertEqual(try Data(contentsOf: preexisting), originalBytes)
        XCTAssertEqual(try descriptor(preexisting).identity, original.identity)
        XCTAssertNotEqual(try descriptor(preexisting).identity, preexistingIdentity,
            "This demonstrates why a reusable backup name would destroy an existing item")
    }

    func testMissingSourceIsActuallyCreatedByReplacementWithoutARecoverableOriginal() throws {
        let fixture = try SourceSaveFixture(); defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()
        let source = fixture.root.appendingPathComponent("missing-source.txt", isDirectory: false)
        let backupName = "fusion-missing-\(UUID().uuidString).backup"
        let observation = try fixture.replace(source: source, proposed: Data("replacement".utf8),
            backupName: backupName, options: [.withoutDeletingBackupItem])
        // Critical negative evidence: this candidate primitive does not enforce
        // source existence. A future writer must not interpret replacement
        // success as proof that it displaced the observed source object.
        XCTAssertEqual(try Data(contentsOf: source), Data("replacement".utf8))
        XCTAssertTrue(try descriptor(source).isRegular)
        XCTAssertEqual(try descriptor(source).identity, observation.stagedIdentity)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(backupName).path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path), ["missing-source.txt"])
    }

    func testVanishedStagedCandidateProducesRealReplacementErrorAndLeavesSourceObjectUnchanged() throws {
        let fixture = try SourceSaveFixture(); defer { XCTAssertNoThrow(try fixture.cleanup()) }
        try fixture.assertLocalAPFS()
        let originalBytes = Data("original\r\n".utf8)
        let source = try fixture.createSource(name: "candidate-vanishes.txt", bytes: originalBytes)
        let original = try descriptor(source), backupName = "fusion-no-candidate-\(UUID().uuidString).backup"
        XCTAssertThrowsError(try fixture.replace(source: source, proposed: Data("replacement\n".utf8),
            backupName: backupName, options: [.withoutDeletingBackupItem], removeStagedBeforeReplacement: true)) { error in
                XCTAssertNotEqual((error as NSError).code, 0)
            }
        XCTAssertEqual(try Data(contentsOf: source), originalBytes)
        XCTAssertEqual(try descriptor(source).identity, original.identity)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(backupName).path))
    }
}

private final class SourceSaveFixture {
    static let syntheticXattr = "com.fusion.test.metadata"
    static let resourceForkXattr = "com.apple.ResourceFork"

    let root: URL
    private let manager = FileManager.default
    private var replacementDirectories: [URL: Set<String>] = [:]
    private var cleaned = false

    init() throws {
        let base = manager.temporaryDirectory.resolvingSymlinksInPath()
        var template = Array(base.appendingPathComponent("fusion-source-save-probe.XXXXXX").path.utf8CString)
        guard let created = Darwin.mkdtemp(&template) else { throw POSIXError.current }
        root = URL(fileURLWithPath: String(cString: created), isDirectory: true)
    }

    func assertLocalAPFS(file: StaticString = #filePath, line: UInt = #line) throws {
        let values = try root.resourceValues(forKeys: [.volumeIsLocalKey, .volumeLocalizedFormatDescriptionKey])
        guard values.volumeLocalizedFormatDescription?.lowercased().contains("apfs") == true,
              values.volumeIsLocal == true else {
            throw XCTSkip("Real replacement evidence requires local APFS")
        }
    }

    func createSource(name: String, bytes: Data) throws -> URL {
        precondition(!name.contains("/"))
        let url = root.appendingPathComponent(name, isDirectory: false)
        try bytes.write(to: url, options: .withoutOverwriting)
        return url
    }

    func replace(source: URL, proposed: Data, backupName: String,
                 options: FileManager.ItemReplacementOptions,
                 removeStagedBeforeReplacement: Bool = false,
                 configureStaged: (URL) throws -> Void = { _ in }) throws -> ReplacementObservation {
        precondition(!backupName.contains("/"))
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinatorError: NSError?
        var accessorResult: Result<ReplacementObservation, Error>?
        coordinator.coordinate(writingItemAt: source, options: [], error: &coordinatorError) { coordinatedURL in
            accessorResult = Result {
                let replacementDirectory = try replacementDirectory(appropriateFor: coordinatedURL)
                let stagedName = "fusion-stage-\(UUID().uuidString).item"
                let stagedURL = replacementDirectory.appendingPathComponent(stagedName, isDirectory: false)
                replacementDirectories[replacementDirectory, default: []].insert(stagedName)
                try proposed.write(to: stagedURL, options: .withoutOverwriting)
                try synchronize(stagedURL)
                try configureStaged(stagedURL)
                let stagedIdentity = try descriptor(stagedURL).identity
                if removeStagedBeforeReplacement { try manager.removeItem(at: stagedURL) }
                let backupURL = coordinatedURL.deletingLastPathComponent().appendingPathComponent(backupName, isDirectory: false)
                _ = try manager.replaceItemAt(coordinatedURL, withItemAt: stagedURL,
                    backupItemName: backupName, options: options)
                return ReplacementObservation(coordinatedURL: coordinatedURL, stagedURL: stagedURL,
                    replacementDirectory: replacementDirectory, backupURL: backupURL, stagedIdentity: stagedIdentity)
            }
        }
        if let coordinatorError { throw coordinatorError }
        guard let accessorResult else { throw SourceSaveProbeError.accessorNotInvoked }
        return try accessorResult.get()
    }

    func cleanup() throws {
        guard !cleaned else { return }
        cleaned = true
        for (directory, ownedNames) in replacementDirectories {
            guard manager.fileExists(atPath: directory.path) else { continue }
            let actual = Set(try manager.contentsOfDirectory(atPath: directory.path))
            guard actual.isSubset(of: ownedNames) else { throw SourceSaveProbeError.unownedReplacementArtifact }
            try manager.removeItem(at: directory)
        }
        if manager.fileExists(atPath: root.path) { try manager.removeItem(at: root) }
    }

    private func replacementDirectory(appropriateFor source: URL) throws -> URL {
        let directory = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
            appropriateFor: source, create: true)
        guard replacementDirectories[directory] == nil else { return directory }
        guard (try manager.contentsOfDirectory(atPath: directory.path)).isEmpty else {
            throw SourceSaveProbeError.unownedReplacementArtifact
        }
        // From here the freshly created empty directory is an exact owned
        // cleanup target even if the subsequent volume check fails.
        replacementDirectories[directory] = []
        var sourceStatus = Darwin.stat(), directoryStatus = Darwin.stat()
        guard Darwin.lstat(source.deletingLastPathComponent().path, &sourceStatus) == 0,
              Darwin.lstat(directory.path, &directoryStatus) == 0,
              sourceStatus.st_dev == directoryStatus.st_dev else { throw SourceSaveProbeError.wrongReplacementVolume }
        return directory
    }
}

private struct ReplacementObservation {
    let coordinatedURL: URL
    let stagedURL: URL
    let replacementDirectory: URL
    let backupURL: URL
    let stagedIdentity: FileObjectIdentity
}

private struct FileObjectObservation {
    let identity: FileObjectIdentity
    let permissions: mode_t
    let isRegular: Bool
}

private struct FileObjectIdentity: Equatable {
    let device: UInt64
    let inode: UInt64
}

private enum SourceSaveProbeError: Error {
    case accessorNotInvoked, unownedReplacementArtifact, wrongReplacementVolume
}

private extension POSIXError {
    static var current: POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

private func descriptor(_ url: URL) throws -> FileObjectObservation {
    var status = Darwin.stat()
    guard Darwin.lstat(url.path, &status) == 0 else { throw POSIXError.current }
    return FileObjectObservation(identity: FileObjectIdentity(device: UInt64(status.st_dev), inode: UInt64(status.st_ino)),
        permissions: status.st_mode & 0o7777, isRegular: status.st_mode & S_IFMT == S_IFREG)
}

private func synchronize(_ url: URL) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.synchronize()
}

private func setExtendedAttribute(_ value: Data, name: String, at url: URL) throws {
    let result = value.withUnsafeBytes { bytes in
        Darwin.setxattr(url.path, name, bytes.baseAddress, bytes.count, 0, 0)
    }
    guard result == 0 else { throw POSIXError.current }
}

private func extendedAttribute(_ name: String, at url: URL) throws -> Data {
    let count = Darwin.getxattr(url.path, name, nil, 0, 0, 0)
    guard count >= 0 else { throw POSIXError.current }
    var value = Data(count: count)
    let read = value.withUnsafeMutableBytes { bytes in
        Darwin.getxattr(url.path, name, bytes.baseAddress, count, 0, 0)
    }
    guard read == count else { throw POSIXError.current }
    return value
}
