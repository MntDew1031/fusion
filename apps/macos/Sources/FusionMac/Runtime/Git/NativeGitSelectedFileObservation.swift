import CryptoKit
import Darwin
import Foundation
import FusionCore

/// Borrowed-descriptor worker, called only while the Git operation owns its
/// claimed lease. Observations confer no authority and contain no open handles.
/// Before/after checks detect observed changes, not an atomic filesystem view.
struct NativeGitSelectedFileObservation: Sendable {
    static let maximumBytes = 1_048_576
    enum Failure: Error, Equatable { case unsupportedPath, unsupportedFile, changed, tooLarge, readFailed }
    struct Snapshot: Equatable, Sendable {
        let path: Data
        let root: ProjectFileIdentity
        let chain: [ProjectContentMetadata]
        /// Index of the first missing component, including a missing directory.
        let missingComponent: Int?
        let file: ProjectContentMetadata?
        let bytes: Data?
        let sha256: Data?
    }

    let fileSystem: any ProjectContentFileSystem
    let budget: ProjectResourceBudget

    init(fileSystem: any ProjectContentFileSystem = ProjectContentPOSIXFileSystem(), budget: ProjectResourceBudget) {
        self.fileSystem = fileSystem; self.budget = budget
    }

    func capture(root: Int32, expectedRoot: ProjectFileIdentity, path: Data, allowAbsent: Bool,
                 check: () throws -> Void) throws -> Snapshot {
        let names = try components(path)
        try check()
        let before = try walk(root: root, expectedRoot: expectedRoot, names: names, allowAbsent: allowAbsent, check: check)
        defer { before.ownedParent?.close() }
        if let missing = before.missingComponent {
            let after = try walk(root: root, expectedRoot: expectedRoot, names: names, allowAbsent: true, check: check)
            defer { after.ownedParent?.close() }
            guard before.chain == after.chain, after.missingComponent == missing else { throw Failure.changed }
            try check()
            return Snapshot(path: path, root: expectedRoot, chain: before.chain,
                missingComponent: missing, file: nil, bytes: nil, sha256: nil)
        }
        let opened = try Descriptor(parent: before.parent, name: names.last!, directory: false, fileSystem: fileSystem, budget: budget)
        defer { opened.close() }
        try check()
        let initial = try fileSystem.metadata(of: opened.value)
        try requireFile(initial, device: before.chain[0].identity.device)
        guard initial == before.file else { throw Failure.changed }
        before.ownedParent?.close()
        try compare(walk(root: root, expectedRoot: expectedRoot, names: names, allowAbsent: false, check: check), to: before)
        var bytes = Data()
        bytes.reserveCapacity(Int(initial.byteCount))
        while true {
            try check()
            let count = min(ProjectFileContentWorker.chunkBytes, Self.maximumBytes + 1 - bytes.count)
            let chunk = try fileSystem.read(opened.value, offset: bytes.count, count: count)
            try check()
            guard chunk.count <= count else { throw Failure.readFailed }
            if chunk.isEmpty { break }
            bytes.append(chunk)
            guard bytes.count <= Self.maximumBytes else { throw Failure.tooLarge }
        }
        let final = try fileSystem.metadata(of: opened.value)
        try requireFile(final, device: before.chain[0].identity.device)
        guard final == initial, bytes.count == initial.byteCount else { throw Failure.changed }
        try compare(walk(root: root, expectedRoot: expectedRoot, names: names, allowAbsent: false, check: check), to: before)
        try check()
        let hash = Data(SHA256.hash(data: bytes))
        try check()
        return Snapshot(path: path, root: expectedRoot, chain: before.chain,
            missingComponent: nil, file: initial, bytes: bytes, sha256: hash)
    }

    func revalidate(_ observation: Snapshot, root: Int32, check: () throws -> Void) throws {
        let current = try capture(root: root, expectedRoot: observation.root, path: observation.path,
            allowAbsent: observation.missingComponent != nil, check: check)
        guard current == observation else { throw Failure.changed }
    }

    private func components(_ path: Data) throws -> [Data] {
        guard !path.isEmpty, path.count <= 4096, !path.contains(0), path.first != 47 else { throw Failure.unsupportedPath }
        let names = path.split(separator: 47, omittingEmptySubsequences: false).map { Data($0) }
        let raw: [ProjectRawName]
        do { raw = try names.map { try ProjectRawName(bytes: $0) }; _ = try ProjectRelativePath(components: raw) }
        catch { throw Failure.unsupportedPath }
        guard !names.contains(where: { name in
            Data(name.map { (65...90).contains($0) ? $0 + 32 : $0 }) == Data(".git".utf8)
        }) else { throw Failure.unsupportedPath }
        return names
    }

    private struct Walk {
        let parent: Int32
        let ownedParent: Descriptor?
        let chain: [ProjectContentMetadata]
        let file: ProjectContentMetadata?
        let missingComponent: Int?
    }

    private func walk(root: Int32, expectedRoot: ProjectFileIdentity, names: [Data], allowAbsent: Bool,
                      check: () throws -> Void) throws -> Walk {
        try check()
        let base = try fileSystem.metadata(of: root)
        guard base.identity.isDirectory, base.identity.fileIdentity == expectedRoot else { throw Failure.changed }
        guard try fileSystem.isLocalAPFS(root) else { throw Failure.unsupportedFile }
        try requireAvailable(base)
        var chain = [base], parent = root
        var owned: Descriptor?
        for (index, name) in names.enumerated() {
            try check()
            guard let linked = try fileSystem.metadataIfPresent(at: name, in: parent) else {
                guard allowAbsent else { throw Failure.changed }
                return Walk(parent: parent, ownedParent: owned, chain: chain, file: nil, missingComponent: index)
            }
            if index == names.count - 1 {
                try requireFile(linked, device: base.identity.device)
                return Walk(parent: parent, ownedParent: owned, chain: chain, file: linked, missingComponent: nil)
            }
            guard linked.identity.isDirectory, linked.identity.device == base.identity.device else { throw Failure.unsupportedFile }
            try requireAvailable(linked)
            let next = try Descriptor(parent: parent, name: name, directory: true, fileSystem: fileSystem, budget: budget)
            try check()
            guard try fileSystem.metadata(of: next.value) == linked else { throw Failure.changed }
            chain.append(linked)
            owned = next; parent = next.value
        }
        throw Failure.unsupportedPath
    }

    private func compare(_ current: Walk, to before: Walk) throws {
        defer { current.ownedParent?.close() }
        guard current.chain == before.chain, current.file == before.file,
              current.missingComponent == before.missingComponent else { throw Failure.changed }
    }

    private func requireAvailable(_ metadata: ProjectContentMetadata) throws {
        guard metadata.flags & UInt32(SF_DATALESS) == 0 else { throw Failure.unsupportedFile }
    }
    private func requireFile(_ metadata: ProjectContentMetadata, device: dev_t) throws {
        guard metadata.identity.fileType == mode_t(S_IFREG), metadata.identity.device == device,
              metadata.linkCount == 1 else { throw Failure.unsupportedFile }
        try requireAvailable(metadata)
        guard metadata.byteCount >= 0 else { throw Failure.readFailed }
        guard metadata.byteCount <= Self.maximumBytes else { throw Failure.tooLarge }
    }

    private final class Descriptor {
        let value: Int32
        private let fileSystem: any ProjectContentFileSystem
        private var reservation: ProjectResourceBudget.Reservation?
        init(parent: Int32, name: Data, directory: Bool, fileSystem: any ProjectContentFileSystem, budget: ProjectResourceBudget) throws {
            self.fileSystem = fileSystem
            reservation = try budget.reserve([.init(.fileDescriptor)])
            do { value = try directory ? fileSystem.openDirectory(at: name, in: parent) : fileSystem.openFile(at: name, in: parent) }
            catch { reservation?.release(); throw error }
        }
        func close() {
            guard let reservation else { return }
            fileSystem.close(value); self.reservation = nil; reservation.release()
        }
        deinit { close() }
    }
}
