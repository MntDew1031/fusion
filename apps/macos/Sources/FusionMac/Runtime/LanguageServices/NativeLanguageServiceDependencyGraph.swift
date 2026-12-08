import Darwin
import Foundation
import MachO

/// Resolves a bounded native dependency manifest without loading any image.
/// A snapshot is an observation for later validation; it grants no authority
/// to map, execute, or trust the paths it contains.
enum NativeLanguageServiceDependencyGraph {
    enum Failure: Error, Equatable {
        case invalidPath
        case invalidFileType
        case unreadablePath(Int32)
        case changedResolution
        case escapedLibraryRoot
        case unsupportedInstallName
        case unresolvedRequiredDependency
        case ambiguousRunpathContext
        case resourceLimitExceeded
    }

    struct Snapshot: Sendable, Equatable {
        let images: [URL]
        let searchDirectories: [URL]
        let resolutionIdentity: ResolutionIdentity
    }

    struct ResolutionIdentity: Sendable, Equatable {
        let metadataPaths: [Data]
        let pathObservations: [PathObservation]
        let sharedCacheObservations: [SharedCacheObservation]
        let missingWeakImports: [Data]
    }

    struct PathObservation: Sendable, Equatable {
        enum Purpose: UInt8, Sendable, Equatable { case libraryRoot, rootImage, runpath, candidate, candidateParent }
        let purpose: Purpose
        let requestedPath: Data
        let canonicalPath: Data?
        let requestedIdentity: FileObservation?
        let canonicalIdentity: FileObservation?
    }

    struct SharedCacheObservation: Sendable, Equatable {
        let path: Data
        let containsImage: Bool
    }

    struct FileObservation: Sendable, Equatable {
        let device: UInt64
        let inode: UInt64
        let generation: UInt32
        let size: Int64
        let owner: UInt32
        let group: UInt32
        let mode: UInt32
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
        let changedSeconds: Int64
        let changedNanoseconds: Int64
        let symbolicLinkTarget: Data?
    }

    static func inspect(library: URL, libraries: URL) throws -> Snapshot {
        try inspect(library: library, libraries: libraries) { path in
            path.withCString { _dyld_shared_cache_contains_path($0) }
        }
    }

    /// Pure shared-cache seam for graph fixtures. It does not bypass filesystem,
    /// containment, format, or graph bounds.
    static func inspectForTesting(
        library: URL,
        libraries: URL,
        systemCacheContains: @escaping (String) -> Bool
    ) throws -> Snapshot {
        try inspect(library: library, libraries: libraries, systemCacheContains: systemCacheContains)
    }

    private static func inspect(
        library: URL,
        libraries: URL,
        systemCacheContains: @escaping (String) -> Bool
    ) throws -> Snapshot {
        var resolver = Resolver(systemCacheContains: systemCacheContains)
        return try resolver.inspect(library: library, libraries: libraries)
    }

    private struct Resolver {
        private static let maximumPathBytes = 4_096
        private static let maximumImages = 64
        private static let maximumAggregate = 4_096
        private static let maximumInheritedDepth = 32

        private let systemCacheContains: (String) -> Bool
        private var libraryRoot: URL?
        private var images: [URL] = []
        private var searchDirectories: [URL] = []
        private var searchDirectoryKeys: Set<Data> = []
        private var metadataPaths: [Data] = []
        private var pathObservations: [PathObservation] = []
        private var sharedCacheObservations: [SharedCacheObservation] = []
        private var missingWeakImports: [Data] = []
        private var metadata: [Data: NativeLanguageServiceMachO.Image] = [:]
        private var localRunpaths: [Data: [SearchPath]] = [:]
        private var inspectedContexts: [Data: [SearchPath]] = [:]
        private var aggregateCount = 0

        init(systemCacheContains: @escaping (String) -> Bool) {
            self.systemCacheContains = systemCacheContains
        }

        mutating func inspect(library: URL, libraries: URL) throws -> Snapshot {
            try validate(library)
            try validate(libraries)
            let rootResolution = try resolveExisting(libraries.path, purpose: .libraryRoot)
            guard case let .existing(root, rootIdentity) = rootResolution,
                  rootIdentity.mode & UInt32(S_IFMT) == UInt32(S_IFDIR) else {
                throw Failure.invalidFileType
            }
            libraryRoot = root

            let imageResolution = try resolveExisting(library.path, purpose: .rootImage)
            guard case let .existing(rootImage, rootImageIdentity) = imageResolution,
                  rootImageIdentity.mode & UInt32(S_IFMT) == UInt32(S_IFREG) else {
                throw Failure.invalidFileType
            }
            try requireInsideLibraryRoot(rootImage)

            var queue = [Node(image: rootImage, inheritedRunpaths: [], depth: 0)]
            var queueIndex = 0
            while queueIndex < queue.count {
                let node = queue[queueIndex]
                queueIndex += 1
                guard node.depth <= Self.maximumInheritedDepth else { throw Failure.resourceLimitExceeded }

                let imageKey = exact(node.image)
                let imageMetadata: NativeLanguageServiceMachO.Image
                if let cached = metadata[imageKey] {
                    imageMetadata = cached
                } else {
                    imageMetadata = try NativeLanguageServiceMachO.read(node.image)
                    metadata[imageKey] = imageMetadata
                }

                let local: [SearchPath]
                if let cached = localRunpaths[imageKey] {
                    local = cached
                } else {
                    var expanded: [SearchPath] = []
                    for value in imageMetadata.rpaths {
                        try consume()
                        try recordMetadataPath(value)
                        expanded.append(try expandRunpath(value, image: node.image))
                    }
                    local = deduplicated(expanded)
                    localRunpaths[imageKey] = local
                }
                let effective = deduplicated(local + node.inheritedRunpaths)

                if let prior = inspectedContexts[imageKey] {
                    guard prior == effective else { throw Failure.ambiguousRunpathContext }
                    continue
                }
                inspectedContexts[imageKey] = effective
                images.append(node.image)
                guard images.count <= Self.maximumImages else { throw Failure.resourceLimitExceeded }

                for dependency in imageMetadata.dependencies {
                    try consume()
                    try recordMetadataPath(dependency.path)
                    if let child = try resolve(dependency, from: node.image, runpaths: effective) {
                        queue.append(Node(image: child, inheritedRunpaths: effective, depth: node.depth + 1))
                    }
                }
            }

            return Snapshot(
                images: images,
                searchDirectories: searchDirectories,
                resolutionIdentity: ResolutionIdentity(
                    metadataPaths: metadataPaths,
                    pathObservations: pathObservations,
                    sharedCacheObservations: sharedCacheObservations,
                    missingWeakImports: missingWeakImports
                )
            )
        }

        private mutating func expandRunpath(_ value: String, image: URL) throws -> SearchPath {
            let raw: String
            if value == "@loader_path" {
                raw = image.deletingLastPathComponent().path
            } else if value.hasPrefix("@loader_path/") {
                raw = image.deletingLastPathComponent().path + String(value.dropFirst("@loader_path".count))
            } else if value.hasPrefix("/") {
                raw = value
            } else {
                throw Failure.unsupportedInstallName
            }

            switch try resolveExisting(raw, purpose: .runpath) {
            case let .existing(canonical, identity):
                guard identity.mode & UInt32(S_IFMT) == UInt32(S_IFDIR) else { throw Failure.invalidFileType }
                let system = isSystem(canonical.path)
                if !system {
                    try requireInsideLibraryRoot(canonical)
                    recordSearchDirectory(canonical)
                }
                return SearchPath(requested: exact(raw), canonical: exact(canonical), system: system)
            case .missing:
                guard try missingRunpathIsAllowed(raw) else { throw Failure.unresolvedRequiredDependency }
                return SearchPath(requested: exact(raw), canonical: nil, system: true)
            }
        }

        private mutating func resolve(
            _ dependency: NativeLanguageServiceMachO.Dependency,
            from image: URL,
            runpaths: [SearchPath]
        ) throws -> URL? {
            let installName = dependency.path
            var candidates: [(path: String, traversal: (base: String, suffix: String)?)] = []
            if installName.hasPrefix("@rpath/") {
                let suffix = String(installName.dropFirst("@rpath".count))
                for runpath in runpaths {
                    let base = runpath.canonical.map { String(decoding: $0, as: UTF8.self) }
                        ?? String(decoding: runpath.requested, as: UTF8.self)
                    candidates.append((base + suffix, (base, suffix)))
                }
            } else if installName == "@loader_path" || installName.hasPrefix("@loader_path/") {
                let directory = image.deletingLastPathComponent()
                try recordSearchDirectoryIfAllowed(directory)
                let suffix = String(installName.dropFirst("@loader_path".count))
                candidates.append((directory.path + suffix, (directory.path, suffix)))
            } else if installName.hasPrefix("/") {
                candidates.append((installName, nil))
            } else {
                throw Failure.unsupportedInstallName
            }

            var attemptedMissingContext = false
            var allMissingContextsAllowed = true
            for candidate in candidates {
                try consume()
                let allowedMissing: Bool
                if let traversal = candidate.traversal {
                    allowedMissing = try observeTraversedDirectories(
                        base: traversal.base, suffix: traversal.suffix
                    )
                } else {
                    allowedMissing = try absoluteMissingIsAllowed(candidate.path)
                }
                switch try resolveExisting(candidate.path, purpose: .candidate) {
                case let .existing(canonical, identity):
                    guard identity.mode & UInt32(S_IFMT) == UInt32(S_IFREG) else {
                        throw Failure.invalidFileType
                    }
                    if isSystem(canonical.path) { return nil }
                    try requireInsideLibraryRoot(canonical)
                    try recordSearchDirectoryIfAllowed(canonical.deletingLastPathComponent())
                    return canonical
                case .missing:
                    attemptedMissingContext = true
                    allMissingContextsAllowed = allMissingContextsAllowed && allowedMissing
                    if allowedMissing, isSystem(candidate.path) {
                        let contains = systemCacheContains(candidate.path)
                        sharedCacheObservations.append(.init(path: exact(candidate.path), containsImage: contains))
                        if contains { return nil }
                    }
                }
            }

            if dependency.weak, attemptedMissingContext, allMissingContextsAllowed {
                missingWeakImports.append(exact(installName))
                return nil
            }
            throw Failure.unresolvedRequiredDependency
        }

        private mutating func absoluteMissingIsAllowed(_ path: String) throws -> Bool {
            if path == "/usr/lib" || path.hasPrefix("/usr/lib/") {
                return try observeTraversedDirectories(
                    base: "/usr/lib", suffix: String(path.dropFirst("/usr/lib".count))
                )
            }
            if path == "/System/Library" || path.hasPrefix("/System/Library/") {
                return try observeTraversedDirectories(
                    base: "/System/Library", suffix: String(path.dropFirst("/System/Library".count))
                )
            }
            let parentPath = (path as NSString).deletingLastPathComponent
            switch try resolveExisting(parentPath, purpose: .candidateParent) {
            case let .existing(parent, identity):
                guard identity.mode & UInt32(S_IFMT) == UInt32(S_IFDIR) else {
                    throw Failure.invalidFileType
                }
                try requireInsideLibraryRoot(parent)
                recordSearchDirectory(parent)
                return true
            case .missing:
                throw Failure.unresolvedRequiredDependency
            }
        }

        private mutating func missingRunpathIsAllowed(_ path: String) throws -> Bool {
            if path == "/usr/lib" || path.hasPrefix("/usr/lib/") {
                return try observeTraversedDirectories(
                    base: "/usr/lib",
                    suffix: String(path.dropFirst("/usr/lib".count)) + "/.fusion-runpath-leaf"
                )
            }
            if path == "/System/Library" || path.hasPrefix("/System/Library/") {
                return try observeTraversedDirectories(
                    base: "/System/Library",
                    suffix: String(path.dropFirst("/System/Library".count)) + "/.fusion-runpath-leaf"
                )
            }
            return false
        }

        /// Observes each directory that POSIX traversal reaches before the
        /// candidate leaf. The raw `..` path is passed to realpath unchanged;
        /// containment is checked only after the kernel traversal resolves it.
        private mutating func observeTraversedDirectories(base: String, suffix: String) throws -> Bool {
            let components = suffix.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard components.count > 1 else { return true }
            var current = base
            for (index, component) in components.dropLast().enumerated() {
                if component == "." { continue }
                current += "/" + component
                try consume()
                switch try resolveExisting(current, purpose: .candidateParent) {
                case let .existing(directory, identity):
                    guard identity.mode & UInt32(S_IFMT) == UInt32(S_IFDIR) else {
                        throw Failure.invalidFileType
                    }
                    if !isSystem(directory.path) {
                        guard isInsideLibraryRoot(directory) else { return false }
                        recordSearchDirectory(directory)
                    }
                case .missing:
                    // Once a component is absent, a later parent traversal
                    // cannot be proven to remain in the permitted context.
                    let remaining = components.dropLast().dropFirst(index + 1)
                    return !remaining.contains("..") && component != ".."
                }
            }
            return true
        }

        private mutating func resolveExisting(_ path: String, purpose: PathObservation.Purpose) throws -> PathResult {
            try validate(path)
            var namedBefore = stat()
            guard Darwin.lstat(path, &namedBefore) == 0 else {
                let failure = errno
                if failure == ENOENT {
                    pathObservations.append(.init(
                        purpose: purpose, requestedPath: exact(path), canonicalPath: nil,
                        requestedIdentity: nil, canonicalIdentity: nil
                    ))
                    return .missing
                }
                if failure == ENOTDIR { throw Failure.invalidFileType }
                throw Failure.unreadablePath(failure)
            }
            let beforeIdentity = try observe(namedBefore, path: path)

            errno = 0
            guard let resolvedBytes = Darwin.realpath(path, nil) else {
                throw Failure.unreadablePath(errno)
            }
            defer { Darwin.free(resolvedBytes) }
            guard let resolvedPath = String(validatingUTF8: resolvedBytes) else { throw Failure.invalidPath }
            try validate(resolvedPath)

            var namedAfter = stat()
            guard Darwin.lstat(path, &namedAfter) == 0,
                  try observe(namedAfter, path: path) == beforeIdentity else {
                throw Failure.changedResolution
            }
            var target = stat()
            guard Darwin.lstat(resolvedPath, &target) == 0 else { throw Failure.changedResolution }
            let targetIdentity = try observe(target, path: resolvedPath)
            let canonical = URL(fileURLWithPath: resolvedPath)
            pathObservations.append(.init(
                purpose: purpose,
                requestedPath: exact(path),
                canonicalPath: exact(canonical),
                requestedIdentity: beforeIdentity,
                canonicalIdentity: targetIdentity
            ))
            return .existing(canonical, targetIdentity)
        }

        private func observe(_ value: stat, path: String) throws -> FileObservation {
            var linkTarget: Data?
            if value.st_mode & S_IFMT == S_IFLNK {
                var bytes = [UInt8](repeating: 0, count: Self.maximumPathBytes + 1)
                let count = path.withCString { Darwin.readlink($0, &bytes, bytes.count) }
                guard count >= 0 else { throw Failure.unreadablePath(errno) }
                guard count <= Self.maximumPathBytes else { throw Failure.resourceLimitExceeded }
                linkTarget = Data(bytes.prefix(count))
            }
            return FileObservation(
                device: UInt64(bitPattern: Int64(value.st_dev)),
                inode: UInt64(value.st_ino),
                generation: value.st_gen,
                size: Int64(value.st_size),
                owner: UInt32(value.st_uid),
                group: UInt32(value.st_gid),
                mode: UInt32(value.st_mode),
                modifiedSeconds: Int64(value.st_mtimespec.tv_sec),
                modifiedNanoseconds: Int64(value.st_mtimespec.tv_nsec),
                changedSeconds: Int64(value.st_ctimespec.tv_sec),
                changedNanoseconds: Int64(value.st_ctimespec.tv_nsec),
                symbolicLinkTarget: linkTarget
            )
        }

        private mutating func recordSearchDirectoryIfAllowed(_ directory: URL) throws {
            if isSystem(directory.path) { return }
            try requireInsideLibraryRoot(directory)
            recordSearchDirectory(directory)
        }

        private mutating func recordSearchDirectory(_ directory: URL) {
            let key = exact(directory)
            if searchDirectoryKeys.insert(key).inserted { searchDirectories.append(directory) }
        }

        private func requireInsideLibraryRoot(_ url: URL) throws {
            guard isInsideLibraryRoot(url) else { throw Failure.escapedLibraryRoot }
        }

        private func isInsideLibraryRoot(_ url: URL) -> Bool {
            guard let libraryRoot else { return false }
            let root = exact(libraryRoot)
            let path = exact(url)
            return path == root || path.starts(with: root + Data([0x2f]))
        }

        private mutating func recordMetadataPath(_ value: String) throws {
            try validateMetadata(value)
            metadataPaths.append(exact(value))
        }

        private mutating func consume() throws {
            aggregateCount += 1
            guard aggregateCount <= Self.maximumAggregate else { throw Failure.resourceLimitExceeded }
        }

        private func validate(_ path: String) throws {
            guard path.hasPrefix("/"), !path.utf8.contains(0), path.utf8.count <= Self.maximumPathBytes else {
                throw Failure.invalidPath
            }
        }

        private func validate(_ url: URL) throws {
            guard url.isFileURL, url.host == nil || url.host == "", url.query == nil, url.fragment == nil else {
                throw Failure.invalidPath
            }
            try validate(url.path)
        }

        private func validateMetadata(_ value: String) throws {
            guard !value.isEmpty, !value.utf8.contains(0), value.utf8.count <= Self.maximumPathBytes else {
                throw Failure.invalidPath
            }
        }

        private func isSystem(_ path: String) -> Bool {
            path == "/usr/lib" || path.hasPrefix("/usr/lib/")
                || path == "/System/Library" || path.hasPrefix("/System/Library/")
        }

        private func exact(_ url: URL) -> Data { exact(url.path) }
        private func exact(_ value: String) -> Data { Data(value.utf8) }

        private func deduplicated(_ values: [SearchPath]) -> [SearchPath] {
            var seen: Set<Data> = []
            return values.filter { seen.insert($0.canonical ?? $0.requested).inserted }
        }
    }

    private struct Node {
        let image: URL
        let inheritedRunpaths: [SearchPath]
        let depth: Int
    }

    private struct SearchPath: Equatable {
        let requested: Data
        let canonical: Data?
        let system: Bool
    }

    private enum PathResult {
        case existing(URL, FileObservation)
        case missing
    }
}
