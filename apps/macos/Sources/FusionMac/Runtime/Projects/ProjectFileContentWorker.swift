import Darwin
import Foundation
import FusionCore

/// Observed-change detection, NOT an atomic/coherent snapshot or a guarantee
/// of zero outside-root bytes during a hostile rename. The live lease checks
/// the selected root relation; raw descriptor walks check its descendant chain.
struct ProjectFileContentWorker: Sendable {
    static let chunkBytes = 65_536
    let fileSystem: any ProjectContentFileSystem
    let budget: ProjectResourceBudget

    func read(root: Int32, source: EditorSourceBinding, cancellation: ProjectContentCancellation) throws -> EditorTextSnapshot {
        try cancellation.check()
        let before = try walk(root: root, source: source, cancellation: cancellation)
        let name = source.relativePath.components.last!.bytes // Core rejects a root file binding.
        let opened = try OwnedDescriptor(parent: before.parent, name: name, directory: false, fileSystem: fileSystem, budget: budget)
        defer { opened.close() }
        let initial = try fileSystem.metadata(of: opened.descriptor)
        try requireFile(initial, source: source, rootDevice: before.chain[0].identity.device)
        guard initial == before.file else { throw ProjectFileContentError.changed }
        // Retain only the file FD during bytes; fresh walks validate relationships.
        before.ownedParent?.close()
        try compare(walk(root: root, source: source, cancellation: cancellation), to: before)

        var bytes = Data()
        bytes.reserveCapacity(Int(initial.byteCount))
        let ceiling = EditorTextLimits.maximumFileBytes
        while true {
            try cancellation.check()
            let count = min(Self.chunkBytes, ceiling + 1 - bytes.count)
            let chunk = try fileSystem.read(opened.descriptor, offset: bytes.count, count: count)
            guard chunk.count <= count else { throw ProjectFileContentError.readFailed }
            try cancellation.check()
            if chunk.isEmpty { break }
            bytes.append(chunk)
            guard bytes.count <= ceiling else { throw EditorTextError.byteLimit }
        }
        let final = try fileSystem.metadata(of: opened.descriptor)
        try requireFile(final, source: source, rootDevice: before.chain[0].identity.device)
        guard final == initial, bytes.count == initial.byteCount else { throw ProjectFileContentError.changed }
        try compare(walk(root: root, source: source, cancellation: cancellation), to: before)
        try cancellation.check()
        let snapshot = try EditorTextCodec.decode(bytes)
        try cancellation.check()
        return snapshot
    }

    private struct Walk {
        let parent: Int32
        let ownedParent: OwnedDescriptor?
        let chain: [ProjectContentMetadata]
        let file: ProjectContentMetadata
    }

    private func walk(root: Int32, source: EditorSourceBinding, cancellation: ProjectContentCancellation) throws -> Walk {
        try cancellation.check()
        let rootMetadata = try fileSystem.metadata(of: root)
        guard rootMetadata.identity.isDirectory, rootMetadata.identity.fileIdentity == source.rootIdentity else {
            throw ProjectFileContentError.changed
        }
        guard try fileSystem.isLocalAPFS(root) else { throw ProjectFileContentError.unsupportedVolume }
        try requireAvailable(rootMetadata)
        var chain = [rootMetadata]
        var current: OwnedDescriptor?
        var parent = root
        for name in source.relativePath.components.dropLast() {
            try cancellation.check()
            let linked = try fileSystem.metadata(at: name.bytes, in: parent)
            guard linked.identity.isDirectory else { throw ProjectFileContentError.changed }
            guard linked.identity.device == rootMetadata.identity.device else { throw ProjectFileContentError.unsupportedVolume }
            try requireAvailable(linked)
            let opened = try OwnedDescriptor(parent: parent, name: name.bytes, directory: true, fileSystem: fileSystem, budget: budget)
            let actual = try fileSystem.metadata(of: opened.descriptor)
            guard actual == linked else { throw ProjectFileContentError.changed }
            chain.append(actual)
            current = opened
            parent = opened.descriptor
        }
        let linkedFile = try fileSystem.metadata(at: source.relativePath.components.last!.bytes, in: parent)
        try requireFile(linkedFile, source: source, rootDevice: rootMetadata.identity.device)
        return Walk(parent: parent, ownedParent: current, chain: chain, file: linkedFile)
    }

    private func compare(_ current: Walk, to initial: Walk) throws {
        defer { current.ownedParent?.close() }
        guard current.chain == initial.chain, current.file == initial.file else { throw ProjectFileContentError.changed }
    }

    private func requireAvailable(_ metadata: ProjectContentMetadata) throws {
        // Known dataless placeholders are rejected. APFS is not proof against
        // every FileProvider implementation or a universal no-hydration promise.
        guard metadata.flags & UInt32(SF_DATALESS) == 0 else { throw ProjectFileContentError.unavailableContent }
    }

    private func requireFile(_ metadata: ProjectContentMetadata, source: EditorSourceBinding, rootDevice: dev_t) throws {
        guard metadata.identity.fileType == mode_t(S_IFREG) else { throw ProjectFileContentError.notRegularFile }
        guard metadata.identity.device == rootDevice else { throw ProjectFileContentError.unsupportedVolume }
        guard metadata.linkCount == 1 else { throw ProjectFileContentError.hardLink }
        try requireAvailable(metadata)
        guard metadata.identity.fileIdentity == source.fileIdentity else { throw ProjectFileContentError.changed }
        guard metadata.byteCount >= 0 else { throw ProjectFileContentError.readFailed }
        guard metadata.byteCount <= EditorTextLimits.maximumFileBytes else { throw EditorTextError.byteLimit }
    }

    private final class OwnedDescriptor {
        let descriptor: Int32
        private let fileSystem: any ProjectContentFileSystem
        private var reservation: ProjectResourceBudget.Reservation?

        init(parent: Int32, name: Data, directory: Bool, fileSystem: any ProjectContentFileSystem, budget: ProjectResourceBudget) throws {
            self.fileSystem = fileSystem
            do { reservation = try budget.reserve([.init(.fileDescriptor)]) }
            catch { throw ProjectFileContentError.fileDescriptorLimit }
            do {
                descriptor = try directory ? fileSystem.openDirectory(at: name, in: parent) : fileSystem.openFile(at: name, in: parent)
            } catch { reservation?.release(); throw error }
        }

        func close() {
            guard let reservation else { return }
            fileSystem.close(descriptor)
            self.reservation = nil
            reservation.release()
        }
        deinit { close() }
    }
}
