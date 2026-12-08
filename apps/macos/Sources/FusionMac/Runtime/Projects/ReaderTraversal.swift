import Darwin
import Foundation
import FusionCore

final class ReaderCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    func check() throws {
        lock.lock(); let value = cancelled; lock.unlock()
        if value { throw ProjectError.cancelled }
    }
}

/// Worker-exclusive state, handed back to the actor only after all synchronous
/// filesystem work has returned. The lease outlives every owned descriptor.
final class ReaderListing: @unchecked Sendable {
    let root: any ProjectReaderRootLease
    let binding: ProjectCursorBinding
    var stream: (any ReaderDirectoryStream)?
    var descriptorReservation: ProjectResourceBudget.Reservation?
    var cursorReservation: ProjectResourceBudget.Reservation?
    var chain: [ProjectDescriptorIdentity]?
    var version: ReaderMetadata?

    init(root: any ProjectReaderRootLease, binding: ProjectCursorBinding) {
        self.root = root
        self.binding = binding
    }

    func closeDescriptors() {
        // No worker remains when called. close precedes releasing its budget.
        stream?.close()
        stream = nil
        descriptorReservation?.release()
        descriptorReservation = nil
        cursorReservation?.release()
        cursorReservation = nil
    }
}

private final class ReaderOwnedDescriptor {
    let descriptor: Int32
    private let fileSystem: any ReaderFileSystem
    private var reservation: ProjectResourceBudget.Reservation?
    private var owned = true

    init(parent: Int32, name: Data, fileSystem: any ReaderFileSystem,
         budget: ProjectResourceBudget) throws {
        self.fileSystem = fileSystem
        do { reservation = try budget.reserve([.init(.fileDescriptor)]) }
        catch { throw ProjectError.fileDescriptorLimit }
        do { descriptor = try fileSystem.openDirectory(at: name, in: parent) }
        catch { reservation?.release(); throw error }
    }

    func transfer(to listing: ReaderListing) throws {
        listing.stream = try fileSystem.makeStream(owning: descriptor)
        listing.descriptorReservation = reservation
        reservation = nil
        owned = false
    }

    deinit {
        if owned { fileSystem.close(descriptor) }
        reservation?.release()
    }
}

struct ReaderBatch: Sendable {
    let entries: [ProjectEntry]
    let complete: Bool
}

struct ReaderTraversal: Sendable {
    let fileSystem: any ReaderFileSystem
    let budget: ProjectResourceBudget
    let clock: any ReaderClock

    func read(_ listing: ReaderListing, cancellation: ReaderCancellation) throws -> ReaderBatch {
        try cancellation.check()
        let began = clock.now()
        let before = try prepare(listing, cancellation: cancellation)
        guard let stream = listing.stream else { throw ProjectError.invalidCursor }
        guard try fileSystem.metadata(of: stream.descriptor) == before.metadata else {
            throw ProjectError.directoryChanged
        }

        let nanoseconds = UInt64(ProjectLimits.pageWorkBudgetMilliseconds) * 1_000_000
        var entries: [ProjectEntry] = []
        var scanned = 0
        var complete = false
        while entries.count < ProjectLimits.maximumPageEntries,
              scanned < ProjectLimits.maximumRawEntriesPerPage {
            if scanned % ProjectLimits.cancellationCheckStride == 0 {
                try cancellation.check()
                if scanned > 0, clock.now() &- began >= nanoseconds { break }
            }
            guard let bytes = try stream.nextName() else { complete = true; break }
            scanned += 1
            if bytes == Data([46]) || bytes == Data([46, 46]) { continue }
            let name = try ProjectRawName(bytes: bytes)
            guard listing.binding.filter.includes(name) else { continue }
            let metadata = try fileSystem.metadata(at: bytes, in: stream.descriptor)
            guard metadata.identity.device == before.metadata.identity.device else {
                throw ProjectError.unsupportedVolume
            }
            let kind: ProjectEntryKind
            switch metadata.identity.fileType {
            case mode_t(S_IFDIR): kind = .directory
            case mode_t(S_IFREG): kind = .regularFile
            case mode_t(S_IFLNK): kind = .symbolicLink
            default: kind = .special
            }
            let path = try listing.binding.relativePath.appending(name)
            entries.append(try ProjectEntry(
                id: ProjectNodeID(grantID: listing.binding.grantID, relativePath: path),
                kind: kind, fileIdentity: metadata.identity.fileIdentity
            ))
        }
        try cancellation.check()
        let after = try walk(listing, cancellation: cancellation)
        guard after.chain == before.chain, after.metadata == before.metadata,
              try fileSystem.metadata(of: stream.descriptor) == before.metadata else {
            throw ProjectError.directoryChanged
        }
        try cancellation.check()
        return ReaderBatch(entries: entries, complete: complete)
    }

    private func prepare(_ listing: ReaderListing, cancellation: ReaderCancellation) throws
        -> (chain: [ProjectDescriptorIdentity], metadata: ReaderMetadata) {
        let before = try walk(listing, cancellation: cancellation)
        if let chain = listing.chain, chain != before.chain { throw ProjectError.directoryChanged }
        if let version = listing.version, version != before.metadata { throw ProjectError.directoryChanged }
        if listing.stream == nil {
            try before.descriptor.transfer(to: listing)
            listing.chain = before.chain
            listing.version = before.metadata
        }
        // The temporary verification descriptor closes here, before enumeration
        // or the post-walk; only the cursor stream survives between pages.
        return (before.chain, before.metadata)
    }

    private func walk(_ listing: ReaderListing, cancellation: ReaderCancellation) throws
        -> (descriptor: ReaderOwnedDescriptor, chain: [ProjectDescriptorIdentity], metadata: ReaderMetadata) {
        try cancellation.check()
        let root = try fileSystem.metadata(of: listing.root.descriptor)
        guard root.identity.isDirectory,
              root.identity.fileIdentity == listing.root.rootIdentity else {
            throw ProjectError.rootContinuityUnproven
        }
        var chain = [root.identity]
        var current: ReaderOwnedDescriptor?
        var parent = listing.root.descriptor
        for name in listing.binding.relativePath.components {
            try cancellation.check()
            // This is a navigation policy, not a filesystem permission grant.
            guard listing.binding.filter.includes(name),
                  listing.binding.filter.expandExcludedDirectories || !name.isExcludedDirectoryName else {
                throw ProjectError.invalidPath
            }
            let linked = try fileSystem.metadata(at: name.bytes, in: parent)
            guard linked.identity.isDirectory else { throw ProjectError.invalidPath }
            guard linked.identity.device == root.identity.device else { throw ProjectError.unsupportedVolume }
            let opened = try ReaderOwnedDescriptor(parent: parent, name: name.bytes, fileSystem: fileSystem, budget: budget)
            let actual = try fileSystem.metadata(of: opened.descriptor)
            guard actual.identity == linked.identity else { throw ProjectError.directoryChanged }
            chain.append(actual.identity)
            current = opened // releases the previous temporary descriptor
            parent = opened.descriptor
        }
        if current == nil {
            // openat, NOT dup: each pane needs its own directory stream offset.
            current = try ReaderOwnedDescriptor(parent: parent, name: Data([46]), fileSystem: fileSystem, budget: budget)
        }
        let metadata = try fileSystem.metadata(of: current!.descriptor)
        guard metadata.identity.isDirectory,
              metadata.identity.device == root.identity.device,
              metadata.identity.fileIdentity == listing.binding.directoryIdentity else {
            throw ProjectError.directoryChanged
        }
        return (current!, chain, metadata)
    }
}
