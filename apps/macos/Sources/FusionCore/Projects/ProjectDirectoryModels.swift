import Foundation

/// Runtime-only comparison bytes supplied by the filesystem adapter, not a boot-stable ID.
public struct ProjectFileIdentity: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let bytes: Data
    public init(bytes: Data) throws {
        guard !bytes.isEmpty else { throw ProjectError.invalidEntry }
        guard bytes.count <= ProjectLimits.maximumFileIdentityBytes else { throw ProjectError.identityByteLimit }
        self.bytes = bytes.withUnsafeBytes { Data($0) }
    }
    public var description: String { "ProjectFileIdentity([redacted])" }
    public var debugDescription: String { description }
}

public struct ProjectNodeID: Hashable, Sendable {
    public let grantID: ProjectGrantID
    public let relativePath: ProjectRelativePath
    public init(grantID: ProjectGrantID, relativePath: ProjectRelativePath) {
        self.grantID = grantID; self.relativePath = relativePath
    }
}

public enum ProjectEntryKind: String, Sendable { case directory, regularFile, symbolicLink, finderAlias, special, unknown }

/// Immediate-child metadata only: no URL, file contents or bookmark authority.
public struct ProjectEntry: Identifiable, Hashable, Sendable {
    public let id: ProjectNodeID
    public let kind: ProjectEntryKind
    public let fileIdentity: ProjectFileIdentity?
    public var name: ProjectRawName { id.relativePath.components.last! }
    public var displayName: String { name.displayName }
    public var isExcludedDirectory: Bool { kind == .directory && name.isExcludedDirectoryName }

    public init(id: ProjectNodeID, kind: ProjectEntryKind, fileIdentity: ProjectFileIdentity? = nil) throws {
        guard !id.relativePath.components.isEmpty else { throw ProjectError.invalidEntry }
        self.id = id; self.kind = kind; self.fileIdentity = fileIdentity
    }
}

public struct ProjectDirectoryFilter: Hashable, Sendable {
    public let showHidden: Bool
    public let expandExcludedDirectories: Bool
    public init(showHidden: Bool = false, expandExcludedDirectories: Bool = false) {
        self.showHidden = showHidden; self.expandExcludedDirectories = expandExcludedDirectories
    }
    public func includes(_ name: ProjectRawName) -> Bool { showHidden || !name.isHidden }
}

/// A request/publication identity, not a lease. Runtime must also verify live authority.
public struct ProjectCursorBinding: Hashable, Sendable {
    public let profileID: LocalProfileID
    public let windowID: UUID
    public let paneID: UUID
    public let grantID: ProjectGrantID
    public let grantRevision: UInt64
    public let relativePath: ProjectRelativePath
    public let directoryIdentity: ProjectFileIdentity
    public let filter: ProjectDirectoryFilter
    public let generation: UInt64

    public init(profileID: LocalProfileID, windowID: UUID, paneID: UUID, grantID: ProjectGrantID,
                grantRevision: UInt64, relativePath: ProjectRelativePath, directoryIdentity: ProjectFileIdentity,
                filter: ProjectDirectoryFilter = ProjectDirectoryFilter(), generation: UInt64) throws {
        guard grantRevision > 0 else { throw ProjectError.invalidRevision }
        self.profileID = profileID; self.windowID = windowID; self.paneID = paneID
        self.grantID = grantID; self.grantRevision = grantRevision; self.relativePath = relativePath
        self.directoryIdentity = directoryIdentity; self.filter = filter; self.generation = generation
    }
}

/// Opaque registry key and expected binding. Public construction confers no access:
/// readers must look up a live registry entry and compare the entire binding.
public struct DirectoryCursor: Hashable, Sendable {
    public let id: UUID
    public let binding: ProjectCursorBinding
    public init(id: UUID = UUID(), binding: ProjectCursorBinding) { self.id = id; self.binding = binding }
}

public enum DirectoryCompleteness: Equatable, Sendable { case partial, complete }

public struct DirectoryPage: Equatable, Sendable {
    public let binding: ProjectCursorBinding
    public let entries: [ProjectEntry]
    public let nextCursor: DirectoryCursor?
    public let completeness: DirectoryCompleteness
    /// Page-local only. An empty terminal continuation may follow earlier nonempty pages.
    public var isEmptyPage: Bool { entries.isEmpty }

    public init(binding: ProjectCursorBinding, entries: [ProjectEntry], nextCursor: DirectoryCursor?,
                completeness: DirectoryCompleteness) throws {
        guard entries.count <= ProjectLimits.maximumPageEntries else { throw ProjectError.pageEntryLimit }
        guard (completeness == .complete && nextCursor == nil) ||
              (completeness == .partial && nextCursor?.binding == binding) else { throw ProjectError.invalidPage }
        guard Set(entries.map(\.id)).count == entries.count, entries.allSatisfy({
            $0.id.grantID == binding.grantID && $0.id.relativePath.parent == binding.relativePath && binding.filter.includes($0.name)
        }) else { throw ProjectError.invalidPage }
        self.binding = binding; self.entries = entries; self.nextCursor = nextCursor; self.completeness = completeness
    }
}
