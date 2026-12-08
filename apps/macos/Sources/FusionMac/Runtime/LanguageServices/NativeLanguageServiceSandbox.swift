import Darwin
import Foundation

/// Fixed launch policy, not a project grant or a helper signature validator.
/// The launch owner retains both descriptors and the private cache through
/// physical process/pipe settlement, and validates the sealed live-app helper.
/// Name/descriptor checks detect replacements; they are not atomic pathname
/// containment against concurrent same-user renames.
enum NativeLanguageServiceSandbox {
    enum Failure: Error, Equatable { case invalidPath, invalidDirectory, descriptorMismatch, overlappingCache, changedHelper }

    struct Description: Sendable {
        let executable: URL
        let environment: [String: String]
        private let toolchain: NativeLanguageServiceToolchain.Selection
        private let helper: URL, project: URL, cache: URL
        private let projectDescriptor: Int32, cacheDescriptor: Int32
        private let projectChain: [DirectoryIdentity], cacheChain: [DirectoryIdentity]
        private let helperIdentity: HelperIdentity
        private let helperMetadata: NativeLanguageServiceMachO.Image

        fileprivate init(toolchain: NativeLanguageServiceToolchain.Selection, helper: URL,
                         project: URL, projectDescriptor: Int32, cache: URL, cacheDescriptor: Int32,
                         chains: ([DirectoryIdentity], [DirectoryIdentity]), helperIdentity: HelperIdentity,
                         helperMetadata: NativeLanguageServiceMachO.Image) {
            self.toolchain = toolchain; self.helper = helper; self.project = project; self.cache = cache
            self.projectDescriptor = projectDescriptor; self.cacheDescriptor = cacheDescriptor
            projectChain = chains.0; cacheChain = chains.1; self.helperIdentity = helperIdentity
            self.helperMetadata = helperMetadata
            executable = toolchain.sandboxExecutable
            environment = ["PATH": "/usr/bin:/bin", "HOME": cache.path, "CFFIXED_USER_HOME": cache.path,
                "TMPDIR": cache.path + "/", "XDG_CACHE_HOME": cache.path, "XDG_CONFIG_HOME": cache.path,
                "LANG": "C", "LC_ALL": "C"]
        }

        func revalidate() throws {
            try toolchain.revalidate()
            let chains = try NativeLanguageServiceSandbox.bind(project: project, projectDescriptor: projectDescriptor,
                cache: cache, cacheDescriptor: cacheDescriptor)
            guard chains.0 == projectChain, chains.1 == cacheChain else { throw Failure.invalidDirectory }
            guard try HelperIdentity.read(helper) == helperIdentity else { throw Failure.changedHelper }
            guard try NativeLanguageServiceMachO.read(helper) == helperMetadata else { throw Failure.changedHelper }
        }

        func arguments() throws -> [String] {
            try revalidate()
            return try NativeLanguageServiceSandbox.parameters(helper: helper, project: project, cache: cache,
                libraries: toolchain.libraryDirectory, sdk: toolchain.sdkDirectory, images: toolchain.executableLibraries) +
                [helper.path, "--stdio", toolchain.library.path, project.path,
                 toolchain.sdkDirectory.path, toolchain.resourceDirectory.path, cache.path]
        }
    }

    static func prepare(toolchain: NativeLanguageServiceToolchain.Selection, helper: URL,
                        project: URL, projectDescriptor: Int32, cache: URL, cacheDescriptor: Int32) throws -> Description {
        try toolchain.revalidate()
        let chains = try bind(project: project, projectDescriptor: projectDescriptor, cache: cache, cacheDescriptor: cacheDescriptor)
        let identity = try HelperIdentity.read(helper)
        // The helper must contain the same CPU architecture inspected for its
        // compiler libraries. Unsupported loader encodings fail before spawn.
        let helperMetadata = try NativeLanguageServiceMachO.read(helper)
        // A writable cache must never contain the executable or selected code.
        for url in [helper.deletingLastPathComponent(), toolchain.libraryDirectory, toolchain.sdkDirectory] {
            let chain = try directoryChain(url)
            guard let cacheRoot = chains.1.last, !chain.contains(cacheRoot) else { throw Failure.overlappingCache }
        }
        return Description(toolchain: toolchain, helper: helper, project: project, projectDescriptor: projectDescriptor,
            cache: cache, cacheDescriptor: cacheDescriptor, chains: chains, helperIdentity: identity,
            helperMetadata: helperMetadata)
    }

    // Parameters remain argv data, never interpolated Seatbelt expressions.
    // No project/cache executable maps, subprocess grants, or network grants.
    private static let baseProfile = #"""
    (version 1)
    (deny default)
    (allow process-exec (literal (param "HELPER")))
    (deny process-exec (file-mode #o4000) (file-mode #o2000))
    (allow file-read-metadata)
    (allow file-read-data file-read-xattr (literal "/") (literal (param "HELPER"))
      (subpath "/usr/lib") (subpath "/usr/share") (subpath "/System/Library")
      (subpath "/System/Cryptexes") (subpath "/System/Volumes/Preboot/Cryptexes")
      (subpath "/Library/Apple") (subpath (param "LIBRARIES")) (subpath (param "SDK"))
      (subpath (param "PROJECT")) (subpath (param "CACHE")))
    (deny file-map-executable (subpath (param "PROJECT")) (subpath (param "CACHE")))
    (allow file-read-data file-write-data (literal "/dev/null") (literal "/dev/zero"))
    (allow file-read-data (literal "/dev/random") (literal "/dev/urandom"))
    (allow file-read-data file-write-data (subpath "/dev/fd"))
    (allow file-write* (subpath (param "CACHE")))
    (allow sysctl-read)
    (deny network*)
    (deny syscall-unix (syscall-number 82 147 244))
    """#

    static func profile(imageCount: Int) throws -> String {
        guard (1...64).contains(imageCount) else { throw Failure.invalidPath }
        // Only bounded integer parameter names become policy syntax. All paths
        // stay argv data, including quotes/newlines/parentheses in installations.
        let trustedMappings = ["(literal (param \"HELPER\"))", "(subpath \"/usr/lib\")",
            "(subpath \"/System/Library\")"] + (0..<imageCount).map {
            "(literal (param \"IMAGE_\($0)\"))"
        }
        let predicates = trustedMappings.joined(separator: " ")
        // Read grants can implicitly permit executable mappings. An explicit
        // complement deny is therefore necessary, not just exact map allows.
        // Keep the trusted predicate set identical for both rules.
        return baseProfile + "\n(define trusted-mappings (require-any " + predicates + "))\n"
            + "(allow file-map-executable trusted-mappings)\n"
            + "(deny file-map-executable (require-not trusted-mappings))\n"
    }

    private static func parameters(helper: URL, project: URL, cache: URL, libraries: URL, sdk: URL,
                                   images: [URL]) throws -> [String] {
        var args = ["-D", "HELPER=" + helper.path, "-D", "PROJECT=" + project.path, "-D", "CACHE=" + cache.path,
                    "-D", "LIBRARIES=" + libraries.path, "-D", "SDK=" + sdk.path]
        for (index, image) in images.enumerated() { args += ["-DIMAGE_\(index)=" + image.path] }
        return args + ["-p", try profile(imageCount: images.count)]
    }

    fileprivate struct DirectoryIdentity: Equatable, Sendable {
        let device: dev_t, inode: ino_t, generation: UInt32
        init(_ value: stat) { device = value.st_dev; inode = value.st_ino; generation = value.st_gen }
    }
    private static func bind(project: URL, projectDescriptor: Int32, cache: URL, cacheDescriptor: Int32) throws
        -> ([DirectoryIdentity], [DirectoryIdentity]) {
        let projectChain = try directoryChain(project), cacheChain = try directoryChain(cache)
        guard let projectRoot = projectChain.last, let cacheRoot = cacheChain.last,
              !projectChain.contains(cacheRoot), !cacheChain.contains(projectRoot) else { throw Failure.overlappingCache }
        for (url, descriptor, identity) in [(project, projectDescriptor, projectRoot), (cache, cacheDescriptor, cacheRoot)] {
            var named = stat(), retained = stat()
            guard descriptor >= 0, lstat(url.path, &named) == 0, fstat(descriptor, &retained) == 0,
                  named.st_mode & S_IFMT == S_IFDIR, retained.st_mode & S_IFMT == S_IFDIR,
                  DirectoryIdentity(named) == identity, DirectoryIdentity(retained) == identity else { throw Failure.descriptorMismatch }
            if descriptor == cacheDescriptor {
                guard named.st_uid == getuid(), named.st_mode & 0o077 == 0,
                      retained.st_uid == getuid(), retained.st_mode & 0o077 == 0 else { throw Failure.invalidDirectory }
            }
        }
        return (projectChain, cacheChain)
    }
    private static func validatePath(_ url: URL) throws {
        guard url.isFileURL, url.host == nil || url.host == "", url.query == nil, url.fragment == nil,
              url.path.hasPrefix("/"), !url.path.utf8.contains(0), url.path.utf8.count <= 4096 else { throw Failure.invalidPath }
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        for (index, component) in url.pathComponents.dropFirst().enumerated() {
            guard component != ".", component != ".." else { throw Failure.invalidPath }
            current.appendPathComponent(component)
            var value = stat()
            guard lstat(current.path, &value) == 0, value.st_mode & S_IFMT != S_IFLNK,
                  index == url.pathComponents.count - 2 || value.st_mode & S_IFMT == S_IFDIR else { throw Failure.invalidPath }
        }
    }
    private static func directoryChain(_ url: URL) throws -> [DirectoryIdentity] {
        try validatePath(url)
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        var result: [DirectoryIdentity] = []
        for component in [""] + Array(url.pathComponents.dropFirst()) {
            if !component.isEmpty { current.appendPathComponent(component) }
            var value = stat()
            guard lstat(current.path, &value) == 0, value.st_mode & S_IFMT == S_IFDIR else { throw Failure.invalidDirectory }
            result.append(DirectoryIdentity(value))
        }
        return result
    }
    fileprivate struct HelperIdentity: Equatable, Sendable {
        let identity: DirectoryIdentity
        let size: off_t, mode: mode_t, owner: uid_t
        let modifiedSeconds: Int, modifiedNanoseconds: Int, changedSeconds: Int, changedNanoseconds: Int
        static func read(_ url: URL) throws -> Self {
            try validatePath(url)
            var value = stat()
            guard lstat(url.path, &value) == 0, value.st_mode & S_IFMT == S_IFREG,
                  value.st_size > 0, access(url.path, X_OK | R_OK) == 0 else { throw Failure.changedHelper }
            return Self(identity: DirectoryIdentity(value), size: value.st_size, mode: value.st_mode, owner: value.st_uid,
                modifiedSeconds: value.st_mtimespec.tv_sec, modifiedNanoseconds: value.st_mtimespec.tv_nsec,
                changedSeconds: value.st_ctimespec.tv_sec, changedNanoseconds: value.st_ctimespec.tv_nsec)
        }
    }
}
