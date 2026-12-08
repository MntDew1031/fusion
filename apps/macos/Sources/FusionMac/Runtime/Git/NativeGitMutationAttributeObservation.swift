import Darwin
import Foundation
import FusionCore

/// Synchronous borrowed-descriptor worker. The caller keeps its exact claimed
/// root lease alive through every syscall and enforces the original deadline
/// through check. This observes attribute absence, not repository/write authority.
struct NativeGitMutationAttributeObservation: Sendable {
    enum Failure: Error, Equatable {
        case unsupportedPath, attributesPresent, indexAttributesPresent
        case unsupportedDirectory, changed
    }

    /// Inert identity/absence observations, with no open handles or leaf content.
    /// Full index bytes, selected source and repository-control currentness remain
    /// caller-owned. In particular an unchanged snapshot is not an atomic view.
    struct Snapshot: Equatable, Sendable {
        fileprivate let selectedPath: Data
        fileprivate let root: ProjectFileIdentity
        fileprivate let indexWasPresent: Bool
        fileprivate let targets: [Absence]
    }

    fileprivate struct Absence: Equatable, Sendable {
        let path: Data
        let ancestors: [ProjectDescriptorIdentity]
        let missingComponent: Int
    }
    private struct Walk: Equatable {
        let chain: [ProjectContentMetadata]
        let missingComponent: Int
    }

    static let maximumPathBytes = GitIndexValidation.maximumPathBytes
    static let maximumDepth = ProjectLimits.maximumPathDepth
    static let maximumTargets = maximumDepth + 1
    private static let attributes = Data(".gitattributes".utf8)
    private static let git = Data(".git".utf8)
    private static let infoAttributes = [git, Data("info".utf8), Data("attributes".utf8)]

    let fileSystem: any ProjectContentFileSystem
    let budget: ProjectResourceBudget

    init(fileSystem: any ProjectContentFileSystem = ProjectContentPOSIXFileSystem(), budget: ProjectResourceBudget) {
        self.fileSystem = fileSystem; self.budget = budget
    }

    func capture(root: Int32, expectedRoot: ProjectFileIdentity, selectedPath: Data,
                 index: GitIndexValidation.Projection?, linkedCommon: Int32? = nil,
                 check: () throws -> Void) throws -> Snapshot {
        try check()
        let targets = try attributePaths(selectedPath)
        let rawTargets = targets.map(Self.join)
        let relevant = Set(rawTargets)
        // Actual Git with core.precomposeunicode=true can read NFC index
        // attributes for an NFD selected path. Canonical keys ONLY reject that
        // ambiguity; raw targets, snapshots and filesystem lookup never change.
        // Do not case-fold: case-only index fallback is a different Git domain.
        let canonicalTargets = Set(rawTargets.compactMap(Self.canonicalRejectionKey))
        // The complete original index must come from GitIndexValidation.project;
        // nil means observed absent, never failed/partial index acquisition. A
        // relevant entry refuses regardless of content, mode, stage or flags.
        if let index {
            for entry in index.entries {
                try check()
                if relevant.contains(entry.rawPath) { throw Failure.indexAttributesPresent }
                if let key = Self.canonicalRejectionKey(entry.rawPath), canonicalTargets.contains(key) {
                    throw Failure.indexAttributesPresent
                }
                try check()
            }
        }
        var before: [Walk] = []
        before.reserveCapacity(targets.count)
        func probe(_ names: [Data]) throws -> Walk {
            if let linkedCommon, names == Self.infoAttributes {
                return try walk(root: linkedCommon, expectedRoot: ProjectDescriptorIdentity.read(linkedCommon).fileIdentity,
                    names: Array(names.dropFirst()), check: check)
            }
            return try walk(root: root, expectedRoot: expectedRoot, names: names, check: check)
        }
        for names in targets {
            try check()
            before.append(try probe(names))
        }
        // Compare complete metadata within one capture to detect observed races.
        // No check sequence can exclude adversarial ABA or freeze the filesystem.
        for (offset, names) in targets.enumerated() {
            try check()
            guard try probe(names) == before[offset] else {
                throw Failure.changed
            }
        }
        try check()
        let observations = zip(rawTargets, before).map { path, walk in
            Absence(path: path, ancestors: walk.chain.map(\.identity), missingComponent: walk.missingComponent)
        }
        return Snapshot(selectedPath: Data(selectedPath), root: expectedRoot,
                        indexWasPresent: index != nil, targets: observations)
    }

    func revalidate(_ snapshot: Snapshot, root: Int32, index: GitIndexValidation.Projection?,
                    linkedCommon: Int32? = nil, check: () throws -> Void) throws {
        let current = try capture(root: root, expectedRoot: snapshot.root, selectedPath: snapshot.selectedPath,
                                  index: index, linkedCommon: linkedCommon, check: check)
        // Across captures compare stable identities, not directory times/size or
        // link count: our later index.lock creation legitimately changes .git.
        // Fresh captures still require local APFS, same device and no dataless
        // ancestors. Unrelated directory contents are not a currentness signal.
        guard current == snapshot else { throw Failure.changed }
    }

    private func attributePaths(_ path: Data) throws -> [[Data]] {
        guard !path.isEmpty, path.count <= Self.maximumPathBytes, !path.contains(0) else { throw Failure.unsupportedPath }
        let names = path.split(separator: 47, omittingEmptySubsequences: false).map { Data($0) }
        do {
            _ = try ProjectRelativePath(components: names.map { try ProjectRawName(bytes: $0) })
        } catch { throw Failure.unsupportedPath }
        guard !names.contains(where: { name in
            Data(name.map { (65...90).contains($0) ? $0 + 32 : $0 }) == Self.git
        }) else { throw Failure.unsupportedPath }
        var targets: [[Data]] = []
        for count in 0..<names.count {
            let target = Array(names.prefix(count)) + [Self.attributes]
            guard target.count <= Self.maximumDepth, Self.join(target).count <= Self.maximumPathBytes else {
                throw Failure.unsupportedPath
            }
            targets.append(target)
        }
        // Only this native literal is allowed to traverse .git. A missing .git
        // is recorded absence here, not a declaration that a repository is valid.
        targets.append(Self.infoAttributes)
        guard targets.count <= Self.maximumTargets else { throw Failure.unsupportedPath }
        return targets
    }

    private static func canonicalRejectionKey(_ path: Data) -> Data? {
        // Both selected/generated paths and index projection paths are bounded
        // to 4096 bytes by their admission. Retain no index-key collection.
        // Strict round-trip keeps invalid UTF-8 opaque and preserves a BOM as
        // filename data; String(data:encoding:) can consume that leading BOM.
        guard path.count <= maximumPathBytes else { return nil }
        let text = String(decoding: path, as: UTF8.self)
        guard text.utf8.elementsEqual(path) else { return nil }
        return Data(text.precomposedStringWithCanonicalMapping.utf8)
    }

    private static func join(_ names: [Data]) -> Data {
        var bytes = Data()
        for (offset, name) in names.enumerated() {
            if offset > 0 { bytes.append(47) }
            bytes.append(name)
        }
        return bytes
    }

    private func walk(root: Int32, expectedRoot: ProjectFileIdentity, names: [Data],
                      check: () throws -> Void) throws -> Walk {
        try check()
        let base = try fileSystem.metadata(of: root)
        guard base.identity.fileIdentity == expectedRoot else { throw Failure.changed }
        try requireDirectory(base, device: base.identity.device)
        guard try fileSystem.isLocalAPFS(root) else { throw Failure.unsupportedDirectory }
        var chain = [base], parent = root
        var owned: Descriptor?
        defer { owned?.close() }
        for (offset, name) in names.enumerated() {
            try check()
            guard let linked = try fileSystem.metadataIfPresent(at: name, in: parent) else {
                // Only the filesystem's confirmed ENOENT is absence. Error,
                // ENOTDIR, unreadable parent or a symlink must never become nil.
                try check()
                // The held parent can change without changing the root (for
                // example .git/info/attributes appears during the final lookup).
                guard try fileSystem.metadata(of: parent) == chain.last,
                      try fileSystem.metadata(of: root) == base else { throw Failure.changed }
                return Walk(chain: chain, missingComponent: offset)
            }
            // Any type of existing leaf refuses WITHOUT openFile/read: this
            // includes empty files, symlinks, FIFOs, hardlinks and directories.
            guard offset < names.count - 1 else { throw Failure.attributesPresent }
            try requireDirectory(linked, device: base.identity.device)
            let next = try Descriptor(parent: parent, name: name, fileSystem: fileSystem, budget: budget)
            try check()
            guard try fileSystem.metadata(of: next.value) == linked else { throw Failure.changed }
            chain.append(linked)
            owned = next; parent = next.value
        }
        throw Failure.unsupportedPath
    }

    private func requireDirectory(_ metadata: ProjectContentMetadata, device: dev_t) throws {
        guard metadata.identity.isDirectory, metadata.identity.device == device,
              metadata.flags & UInt32(SF_DATALESS) == 0 else { throw Failure.unsupportedDirectory }
    }

    private final class Descriptor {
        let value: Int32
        private let fileSystem: any ProjectContentFileSystem
        private var reservation: ProjectResourceBudget.Reservation?
        init(parent: Int32, name: Data, fileSystem: any ProjectContentFileSystem, budget: ProjectResourceBudget) throws {
            self.fileSystem = fileSystem
            reservation = try budget.reserve([.init(.fileDescriptor)])
            do { value = try fileSystem.openDirectory(at: name, in: parent) }
            catch { reservation?.release(); throw error }
        }
        func close() {
            guard let reservation else { return }
            fileSystem.close(value); self.reservation = nil; reservation.release()
        }
        deinit { close() }
    }
}
