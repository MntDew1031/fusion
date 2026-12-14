import Darwin
import Foundation

enum NativeAgentProtectedPathFailure: Error, LocalizedError, Equatable {
    case privateStorage
    case applicationWrite
    case restrictedWrite

    var errorDescription: String? {
        switch self {
        case .privateStorage:
            "Choose a narrower project folder outside Fusion's private data. Your home folder and other folders containing that storage cannot be granted to an agent."
        case .restrictedWrite:
            "Protected Git, agent configuration, and cloud credential paths cannot be changed in Ask or Approve for me."
        case .applicationWrite:
            "Fusion's app bundle and installer staging folders are read-only to agent tools."
        }
    }
}

/// Grant admission and Full-access protected-path boundary. Does not read
/// credential contents or provide filesystem authority.
struct NativeAgentProtectedPaths: Sendable {
    static let fusionPrivateStorage: NativeAgentProtectedPaths = {
        let applications = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let runningBundle = Bundle.main.bundleURL
        var bundles = [applications.appendingPathComponent("Fusion.app", isDirectory: true)]
        if runningBundle.pathExtension.lowercased() == "app" { bundles.append(runningBundle) }
        return .init(protectedRoots: defaultProtectedRoots(), applicationWriteRoots: bundles,
                     installationStagingParents: [applications], recoveryRoots: defaultRecoveryRoots())
    }()

    private static func defaultRecoveryRoots() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let support = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        var roots = [NativeAgentRecoveryLocation.applicationSupportRoot, NativeProjectCheckpointStore.defaultRootURL, NativeProjectCheckpointStore.defaultTrashStagingURL,
            support.appendingPathComponent("com.obsidian-raven.fusion.mac.dev/source-saving", isDirectory: true),
            support.appendingPathComponent("com.obsidian-raven.fusion.mac.dev.git-index", isDirectory: true),
            home.appendingPathComponent("Fusion-Recovery-Backups.noindex", isDirectory: true)]
        #if FUSION_QA_PROFILE
        for name in ["project-checkpoints", "project-checkpoints.trash-staging", "source-saving", "git-index"] {
            roots.append(NativeQAProfile.configuration.root.appendingPathComponent(name, isDirectory: true))
        }
        #endif
        return roots
    }

    private static func defaultProtectedRoots() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let appSupport = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        let containers = home.appendingPathComponent("Library/Containers", isDirectory: true)
        let groupContainers = home.appendingPathComponent("Library/Group Containers", isDirectory: true)
        let preferences = home.appendingPathComponent("Library/Preferences", isDirectory: true)
        var roots: [URL] = [
            NativeAgentRecoveryLocation.applicationSupportRoot,
            appSupport.appendingPathComponent("Fusion", isDirectory: true),
            appSupport.appendingPathComponent("Fusion/Subscriptions", isDirectory: true),
            appSupport.appendingPathComponent("com.obsidian-raven.fusion.mac.dev", isDirectory: true),
            appSupport.appendingPathComponent("com.obsidian-raven.fusion.mac.dev.git-index", isDirectory: true),
            appSupport.appendingPathComponent("com.obsidian-raven.fusion.mac.app", isDirectory: true),
            appSupport.appendingPathComponent("FusionVaultSync", isDirectory: true),
            home.appendingPathComponent("Library/Keychains", isDirectory: true),
            URL(fileURLWithPath: "/Library/Keychains", isDirectory: true),
            URL(fileURLWithPath: "/System/Library/Keychains", isDirectory: true),
            containers.appendingPathComponent("com.obsidian-raven.fusion.mac.app", isDirectory: true),
            containers.appendingPathComponent("com.obsidian-raven.fusion.mac.dev", isDirectory: true),
            groupContainers.appendingPathComponent("com.obsidian-raven.fusion.mac.app", isDirectory: true),
            groupContainers.appendingPathComponent("com.obsidian-raven.fusion.mac.dev", isDirectory: true),
            groupContainers.appendingPathComponent("group.com.obsidian-raven.fusion.mac", isDirectory: true),
            groupContainers.appendingPathComponent("group.com.obsidian-raven.fusion.mac.app", isDirectory: true),
            groupContainers.appendingPathComponent("group.com.obsidian-raven.fusion.mac.dev", isDirectory: true),
            preferences.appendingPathComponent("com.obsidian-raven.fusion.mac.app.plist", isDirectory: false),
            preferences.appendingPathComponent("com.obsidian-raven.fusion.mac.dev.plist", isDirectory: false),
            home.appendingPathComponent("Fusion-Recovery-Backups.noindex", isDirectory: true),
            NativeProjectCheckpointStore.defaultRootURL.deletingLastPathComponent(),
            NativeProjectCheckpointStore.defaultRootURL,
            NativeProjectCheckpointStore.defaultTrashStagingURL,
            NativeVendorPrograms.privateRoot,
        ]
        if let bundleID = Bundle.main.bundleIdentifier,
           bundleID.hasPrefix("com.obsidian-raven.fusion.mac.") {
            roots.append(appSupport.appendingPathComponent(bundleID, isDirectory: true))
            roots.append(containers.appendingPathComponent(bundleID, isDirectory: true))
            roots.append(groupContainers.appendingPathComponent(bundleID, isDirectory: true))
            roots.append(preferences.appendingPathComponent(bundleID + ".plist", isDirectory: false))
        }
        #if FUSION_QA_PROFILE
        roots.append(NativeQAProfile.configuration.root)
        #endif
        return deduplicatedURLs(roots)
    }

    private static func deduplicatedURLs(_ urls: [URL]) -> [URL] {
        var seen: Set<String> = []
        var result: [URL] = []
        for url in urls {
            let key = url.standardizedFileURL.path
            if seen.insert(key).inserted { result.append(url) }
        }
        return result
    }

    // Internal injection permits disposable fixtures without touching auth data.
    let protectedRoots: [URL]
    let applicationWriteRoots: [URL]
    let installationStagingParents: [URL]
    let recoveryRoots: [URL]
    private let restrictsWrites: Bool

    var recoveryOnly: Self { .init(protectedRoots: recoveryRoots, recoveryRoots: recoveryRoots, restrictsWrites: false) }

    init(protectedRoots: [URL], applicationWriteRoots: [URL] = [], installationStagingParents: [URL] = [],
         recoveryRoots: [URL] = [], restrictsWrites: Bool = true) {
        self.protectedRoots = protectedRoots
        self.recoveryRoots = recoveryRoots
        self.restrictsWrites = restrictsWrites
        self.applicationWriteRoots = applicationWriteRoots
        self.installationStagingParents = installationStagingParents
    }

    /// All canonical and symlink/firmlink path spellings to deny in Seatbelt.
    var sandboxDeniedPaths: [String] {
        Self.sandboxSpellings(protectedRoots)
    }

    func sandboxProtectedAncestorPaths(includingDirectory descriptor: Int32) throws -> [String] {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &path) == 0 else { throw AgentWorkspaceFailure.unavailable }
        let physicalRoot = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        return Array(Set((protectedRoots + [physicalRoot]).flatMap {
            ancestors($0).flatMap(Self.sandboxPathVariants)
        })).sorted()
    }

    var sandboxApplicationWritePaths: [String] {
        Self.sandboxSpellings(applicationWriteRoots)
    }

    var sandboxInstallationStagingParents: [String] {
        Self.sandboxSpellings(installationStagingParents)
    }

    private static func sandboxSpellings(_ roots: [URL]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for root in roots {
            for spelling in Self.sandboxPathVariants(for: root) {
                if seen.insert(spelling).inserted { result.append(spelling) }
            }
        }
        return result
    }

    func validateGrantRoot(_ url: URL, openedRootDescriptor: Int32? = nil) throws {
        try validate(url, openedDescriptor: openedRootDescriptor, rejectContainingProtectedAncestors: true)
    }

    /// Refuses any path that resolves to or inside a protected root, or contains
    /// a Fusion recovery directory component. Does not reject broad non-protected
    /// ancestors (such as `/private/tmp`) for single-item typed file tools.
    func validateUnprotectedPath(_ url: URL, openedDescriptor: Int32? = nil) throws {
        try validate(url, openedDescriptor: openedDescriptor, rejectContainingProtectedAncestors: false)
    }

    /// Checks the requested path, its resolved spelling, and (when available)
    /// the actual parent descriptor used for a write. These paths remain readable.
    func validateApplicationWrite(_ url: URL, parentDescriptor: Int32? = nil) throws {
        guard !applicationWriteRoots.isEmpty || !installationStagingParents.isEmpty else { return }
        var paths = [url]
        if let parentDescriptor {
            var parentPath = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(parentDescriptor, F_GETPATH, &parentPath) == 0 else {
                throw AgentWorkspaceFailure.unavailable
            }
            paths.append(URL(fileURLWithPath: String(cString: parentPath)).appendingPathComponent(url.lastPathComponent))
        }
        let candidates = paths.flatMap(Self.comparableVariants)
        let bundles = applicationWriteRoots.flatMap(Self.comparableVariants)
        let stagingParents = installationStagingParents.flatMap(Self.comparableVariants)
        for candidate in candidates {
            if bundles.contains(where: { isPrefix($0, of: candidate) }) {
                throw NativeAgentProtectedPathFailure.applicationWrite
            }
            if stagingParents.contains(where: {
                isPrefix($0, of: candidate) && candidate.count > $0.count
                    && candidate[$0.count].hasPrefix(".fusion-install.")
            }) {
                throw NativeAgentProtectedPathFailure.applicationWrite
            }
        }
    }

    static let restrictedWriteComponents: Set<String> = [".git", ".codex", ".agents", ".aws"]

    /// Denial discovery only: these pointers never grant access to their targets.
    /// Also checks enclosing repositories when the selected project is a subfolder.
    func restrictedWritePaths(projectRoot: URL) throws -> [URL] {
        var roots = Self.restrictedWriteComponents.map { projectRoot.appendingPathComponent($0) }
        for directory in ancestors(Self.resolveCanonicalPath(projectRoot)) {
            roots.append(contentsOf: try gitAdministrativeRoots(in: directory))
        }
        return Self.deduplicatedURLs(roots.flatMap { [$0, Self.resolveCanonicalPath($0)] })
    }

    func validateRestrictedWrite(_ url: URL, projectRoot: URL, parentDescriptor: Int32? = nil) throws {
        try validateUnprotectedPath(url)
        try validateApplicationWrite(url, parentDescriptor: parentDescriptor)
        if !restrictsWrites {
            if let parentDescriptor {
                try validateUnprotectedPath(url.deletingLastPathComponent(), openedDescriptor: parentDescriptor)
            }
            return
        }
        var candidates = [url, Self.resolveCanonicalPath(url)]
        if let parentDescriptor {
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(parentDescriptor, F_GETPATH, &path) == 0 else { throw AgentWorkspaceFailure.unavailable }
            let actual = URL(fileURLWithPath: String(cString: path)).appendingPathComponent(url.lastPathComponent)
            try validateUnprotectedPath(actual)
            candidates.append(actual)
        }
        let variants = candidates.flatMap(Self.comparableVariants)
        guard !variants.contains(where: { $0.contains(where: Self.restrictedWriteComponents.contains) }) else {
            throw NativeAgentProtectedPathFailure.restrictedWrite
        }
        var denied = try restrictedWritePaths(projectRoot: projectRoot)
        // A nested repository's marker may sit above the requested item even
        // when it is below the selected project root.
        for directory in ancestors(Self.resolveCanonicalPath(url.deletingLastPathComponent())) {
            denied.append(contentsOf: try gitAdministrativeRoots(in: directory))
        }
        let roots = denied.flatMap(Self.comparableVariants)
        guard !variants.contains(where: { candidate in roots.contains(where: { isPrefix($0, of: candidate) }) }) else {
            throw NativeAgentProtectedPathFailure.restrictedWrite
        }
    }

    private func gitAdministrativeRoots(in directory: URL) throws -> [URL] {
        let marker = directory.appendingPathComponent(".git")
        var info = stat()
        guard lstat(marker.path, &info) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return [] }
            throw NativeAgentProtectedPathFailure.restrictedWrite
        }
        try validateUnprotectedPath(marker)
        let administrative: URL
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            administrative = Self.resolveCanonicalPath(marker)
        case S_IFREG:
            guard let pointer = try readGitPointer(marker), pointer.hasPrefix("gitdir: ") else {
                throw NativeAgentProtectedPathFailure.restrictedWrite
            }
            administrative = try pointerURL(String(pointer.dropFirst("gitdir: ".count)), relativeTo: directory)
        default:
            // A marker replaced with a link or special file is not a trustworthy
            // source of exclusions; refuse restricted writes until it is fixed.
            throw NativeAgentProtectedPathFailure.restrictedWrite
        }
        var roots = [marker, administrative]
        try validateUnprotectedPath(administrative)
        if let common = try readGitPointer(administrative.appendingPathComponent("commondir")) {
            roots.append(try pointerURL(common, relativeTo: administrative))
        }
        return roots
    }

    private func pointerURL(_ value: String, relativeTo base: URL) throws -> URL {
        guard !value.isEmpty, !value.contains("\0"), !value.contains(where: \.isNewline),
              value == value.trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw NativeAgentProtectedPathFailure.restrictedWrite
        }
        let url = value.hasPrefix("/") ? URL(fileURLWithPath: value) : base.appendingPathComponent(value)
        let resolved = Self.resolveCanonicalPath(url)
        try validateUnprotectedPath(resolved)
        return resolved
    }

    private func readGitPointer(_ url: URL) throws -> String? {
        try validateUnprotectedPath(url)
        var named = stat()
        guard lstat(url.path, &named) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw NativeAgentProtectedPathFailure.restrictedWrite
        }
        guard named.st_mode & S_IFMT == S_IFREG, named.st_nlink == 1, named.st_size > 0, named.st_size <= 4096 else {
            throw NativeAgentProtectedPathFailure.restrictedWrite
        }
        let parent = try AgentWorkspaceRoot.openAbsoluteDirectory(Self.resolveCanonicalPath(url.deletingLastPathComponent()).path)
        let descriptor = try AgentWorkspaceDescriptor(openat(parent.value, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
        try validateUnprotectedPath(url, openedDescriptor: descriptor.value)
        let before = try descriptor.metadata()
        guard before == AgentWorkspaceMetadata(named) else { throw NativeAgentProtectedPathFailure.restrictedWrite }
        var bytes = [UInt8](repeating: 0, count: 4097)
        let count = Darwin.read(descriptor.value, &bytes, bytes.count)
        guard count == before.size, try descriptor.metadata() == before,
              var text = String(bytes: bytes.prefix(count), encoding: .utf8), !text.contains("\0") else {
            throw NativeAgentProtectedPathFailure.restrictedWrite
        }
        if text.hasSuffix("\n") { text.removeLast() }
        if text.hasSuffix("\r") { text.removeLast() }
        guard !text.contains(where: \.isNewline) else { throw NativeAgentProtectedPathFailure.restrictedWrite }
        return text
    }

    private func validate(_ url: URL, openedDescriptor: Int32?, rejectContainingProtectedAncestors: Bool) throws {
        guard url.isFileURL, url.path.hasPrefix("/"), !url.path.contains("\0") else {
            throw AgentWorkspaceFailure.invalidPath
        }
        let candidate: URL
        let candidateIdentity: Identity?
        if let openedDescriptor {
            var metadata = stat()
            guard fstat(openedDescriptor, &metadata) == 0 else { throw AgentWorkspaceFailure.unavailable }
            candidateIdentity = Identity(metadata)
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(openedDescriptor, F_GETPATH, &path) == 0 else { throw AgentWorkspaceFailure.unavailable }
            candidate = Self.resolveCanonicalPath(URL(fileURLWithPath: String(cString: path)))
        } else {
            candidate = Self.resolveCanonicalPath(url)
            candidateIdentity = identity(candidate)
        }
        if (candidate.pathComponents + url.pathComponents).contains(where: { Self.isRecoveryComponent($0) }) {
            throw NativeAgentProtectedPathFailure.privateStorage
        }
        let candidateVariants = Self.comparableVariants(for: candidate) + Self.comparableVariants(for: url)
        for protectedURL in protectedRoots {
            let protected = Self.resolveCanonicalPath(protectedURL)
            let protectedVariants = Self.comparableVariants(for: protected) + Self.comparableVariants(for: protectedURL)
            for candidateParts in candidateVariants {
                for protectedParts in protectedVariants {
                    if isPrefix(protectedParts, of: candidateParts) {
                        throw NativeAgentProtectedPathFailure.privateStorage
                    }
                    if rejectContainingProtectedAncestors && isPrefix(candidateParts, of: protectedParts) {
                        throw NativeAgentProtectedPathFailure.privateStorage
                    }
                }
            }
            // Canonical path text alone does not identify APFS firmlink aliases.
            // Compare metadata identities for ancestor directions. Missing
            // future storage components are still protected by the lexical rule.
            if rejectContainingProtectedAncestors, let candidateIdentity,
               ancestors(protected).contains(where: { identity($0) == candidateIdentity }) {
                throw NativeAgentProtectedPathFailure.privateStorage
            }
            if let protectedIdentity = identity(protected),
               ancestors(candidate).contains(where: { identity($0) == protectedIdentity }) {
                throw NativeAgentProtectedPathFailure.privateStorage
            }
        }
    }

    /// Resolves symlinks on the longest existing ancestor via POSIX `realpath`,
    /// preserving any non-existent trailing path components.
    static func resolveCanonicalPath(_ url: URL) -> URL {
        let standardized = url.standardizedFileURL
        var ancestor = standardized
        var suffix: [String] = []
        while true {
            if let resolved = realpath(ancestor.path, nil) {
                defer { free(resolved) }
                var result = URL(fileURLWithPath: String(cString: resolved))
                for component in suffix.reversed() {
                    result.appendPathComponent(component)
                }
                return result
            }
            if ancestor.path == "/" { break }
            let last = ancestor.lastPathComponent
            let parent = ancestor.deletingLastPathComponent()
            if parent.path == ancestor.path { break }
            suffix.append(last)
            ancestor = parent
        }
        return standardized.resolvingSymlinksInPath().standardizedFileURL
    }

    /// Generates deduplicated path spellings across resolved symlinks, `/private`,
    /// and the macOS APFS `/System/Volumes/Data` firmlink root.
    static func sandboxPathVariants(for url: URL) -> [String] {
        let raw = url.standardizedFileURL.path
        let resolved = resolveCanonicalPath(url).path
        var candidates: [String] = []
        for base in [raw, resolved] {
            candidates.append(base)
            let strippedData: String
            if base == "/System/Volumes/Data" {
                strippedData = "/"
            } else if base.hasPrefix("/System/Volumes/Data/") {
                strippedData = String(base.dropFirst("/System/Volumes/Data".count))
            } else {
                strippedData = base
            }
            candidates.append(strippedData)
            if strippedData != "/", !strippedData.hasPrefix("/System/Volumes/Data/") {
                candidates.append("/System/Volumes/Data" + strippedData)
            }
            for prefix in ["/tmp", "/var", "/etc"] {
                if strippedData == prefix || strippedData.hasPrefix(prefix + "/") {
                    let privatePath = "/private" + strippedData
                    candidates.append(privatePath)
                    candidates.append("/System/Volumes/Data" + privatePath)
                } else if strippedData == "/private" + prefix || strippedData.hasPrefix("/private" + prefix + "/") {
                    let shortPath = String(strippedData.dropFirst("/private".count))
                    candidates.append(shortPath)
                    candidates.append("/System/Volumes/Data" + shortPath)
                }
            }
        }
        var seen: Set<String> = []
        return candidates.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private static func isRecoveryComponent(_ name: String) -> Bool {
        AgentWorkspaceRoot.isRecoveryName(name)
    }

    private static func comparableVariants(for url: URL) -> [[String]] {
        sandboxPathVariants(for: url).map { components(URL(fileURLWithPath: $0)) }
    }

    private static func components(_ url: URL) -> [String] {
        // Conservative case-insensitive comparison also protects spelling aliases
        // on the default macOS filesystem; whole components avoid prefix siblings.
        url.pathComponents.map {
            $0.precomposedStringWithCanonicalMapping
                .folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        }
    }

    private func isPrefix(_ prefix: [String], of value: [String]) -> Bool {
        prefix.count <= value.count && zip(prefix, value).allSatisfy { $0.0 == $0.1 }
    }

    private func ancestors(_ url: URL) -> [URL] {
        var values = [url], current = url
        while current.path != "/" {
            let parent = current.deletingLastPathComponent()
            guard parent.path != current.path else { break }
            values.append(parent); current = parent
        }
        return values
    }

    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        init(_ metadata: stat) { device = metadata.st_dev; inode = metadata.st_ino }
    }

    private func identity(_ url: URL) -> Identity? {
        var metadata = stat()
        guard fstatat(AT_FDCWD, url.path, &metadata, 0) == 0 else { return nil }
        return Identity(metadata)
    }
}
