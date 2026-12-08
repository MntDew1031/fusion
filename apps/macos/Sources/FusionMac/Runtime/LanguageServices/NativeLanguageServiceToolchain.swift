import Darwin
import Foundation
import Security

/// Inspects a developer directory selected by native discovery, never project
/// metadata or a model. Does not launch, load a library, or grant project access.
/// Native discovery and sandbox enforcement remain separate callers.
enum NativeLanguageServiceToolchain {
    enum Failure: Error, Equatable { case invalidPath, unsupportedLayout, invalidOwnership, invalidSignature, changedToolchain }

    struct Selection: Sendable {
        let developerDirectory: URL
        let library: URL
        let libraryDirectory: URL
        let sdkDirectory: URL
        let resourceDirectory: URL
        let sandboxExecutable: URL
        let libraryCodeDirectoryHash: Data
        let executableLibraries: [URL]
        private let identity: Identity

        fileprivate init(paths: Paths, identity: Identity) {
            developerDirectory = paths.developer; library = paths.library
            libraryDirectory = paths.libraries; sdkDirectory = paths.sdk
            resourceDirectory = paths.resources; sandboxExecutable = paths.sandbox
            libraryCodeDirectoryHash = identity.library.hash
            executableLibraries = identity.dependencies.images
            self.identity = identity
        }

        /// Re-resolves SDK/framework aliases and checks the complete signed graph
        /// and directory identities. This is not atomic exec/dlopen by descriptor.
        func revalidate() throws {
            let current = try NativeLanguageServiceToolchain.inspect(developerDirectory: developerDirectory)
            guard current.identity == identity else { throw Failure.changedToolchain }
        }
    }

    static func inspect(developerDirectory: URL) throws -> Selection {
        let paths = try Paths(developer: developerDirectory)
        // Reject an untrusted installation before decoding its executable metadata.
        let initialDirectories = try paths.directoryIdentities()
        // Discovery returns metadata, never executable authority. Every graph
        // image and traversed non-system directory is validated below.
        let graph = try NativeLanguageServiceDependencyGraph.inspect(library: paths.library, libraries: paths.libraries)
        let before = try paths.directoryIdentities(additional: graph.searchDirectories + graph.images.map { $0.deletingLastPathComponent() })
        guard Array(before.prefix(initialDirectories.count)) == initialDirectories else { throw Failure.changedToolchain }
        let filesBefore = try graph.images.map { try FileIdentity.read($0, directory: false) }
        let binaries = try graph.images.map { url in
            try Binary.read(url, identifier: expectedIdentifier(url, sourceKit: paths.library))
        }
        let library = try Binary.read(paths.library, identifier: "com.apple.sourcekitdInProc")
        let sandbox = try Binary.read(paths.sandbox, identifier: "com.apple.sandbox-exec")
        // Validation itself must not bless a directory replacement or a changed
        // SDK/framework alias between resolution and signature verification.
        let afterPaths = try Paths(developer: developerDirectory)
        let afterGraph = try NativeLanguageServiceDependencyGraph.inspect(library: afterPaths.library, libraries: afterPaths.libraries)
        let after = try afterPaths.directoryIdentities(additional: afterGraph.searchDirectories + afterGraph.images.map { $0.deletingLastPathComponent() })
        let filesAfter = try afterGraph.images.map { try FileIdentity.read($0, directory: false) }
        guard paths == afterPaths, graph == afterGraph, before == after,
              filesBefore == filesAfter, binaries.map(\.file) == filesBefore else { throw Failure.changedToolchain }
        return Selection(paths: paths, identity: .init(paths: paths, directories: after,
            library: library, sandbox: sandbox, dependencies: graph, dependencyBinaries: binaries))
    }

    /// Negative fixture seam returns no Selection and never loads the binary.
    static func validateSourceKitBinaryForTesting(_ url: URL) throws {
        _ = try Binary.read(url, identifier: "com.apple.sourcekitdInProc")
    }

    /// A dependency basename cannot inject a requirement expression or admit an
    /// unrelated Apple executable as compiler code.
    private static func expectedIdentifier(_ url: URL, sourceKit: URL) throws -> String {
        if Data(url.path.utf8) == Data(sourceKit.path.utf8) { return "com.apple.sourcekitdInProc" }
        let name = url.lastPathComponent
        guard name.hasPrefix("lib_CompilerSwift"), name.hasSuffix(".dylib"), name.utf8.count <= 128 else {
            throw Failure.unsupportedLayout
        }
        let stem = name.dropLast(6)
        guard stem.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }) else {
            throw Failure.unsupportedLayout
        }
        return "com.apple." + stem
    }

    fileprivate struct Paths: Sendable, Equatable {
        let developer: URL, library: URL, libraries: URL, sdk: URL, resources: URL
        let sandbox = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        // Data equality preserves exact path bytes, including Unicode forms.
        private let names: [Data]
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.names == rhs.names }

        init(developer: URL) throws {
            try NativeLanguageServiceToolchain.validateCanonical(developer)
            self.developer = developer
            let libraryBase: URL, sdkBase: URL
            if Data(developer.path.utf8) == Data("/Library/Developer/CommandLineTools".utf8) {
                libraryBase = developer.appendingPathComponent("usr/lib")
                sdkBase = developer.appendingPathComponent("SDKs/MacOSX.sdk")
            } else if developer.lastPathComponent == "Developer",
                      developer.deletingLastPathComponent().lastPathComponent == "Contents",
                      developer.deletingLastPathComponent().deletingLastPathComponent().pathExtension == "app" {
                libraryBase = developer.appendingPathComponent("Toolchains/XcodeDefault.xctoolchain/usr/lib")
                sdkBase = developer.appendingPathComponent("Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk")
            } else { throw Failure.unsupportedLayout }
            libraries = try NativeLanguageServiceToolchain.canonical(libraryBase)
            library = try NativeLanguageServiceToolchain.canonical(libraryBase.appendingPathComponent("sourcekitdInProc.framework/sourcekitdInProc"))
            sdk = try NativeLanguageServiceToolchain.canonical(sdkBase)
            resources = try NativeLanguageServiceToolchain.canonical(libraryBase.appendingPathComponent("swift"))
            for item in [libraries, library, sdk, resources] {
                guard Data(item.path.utf8).starts(with: Data((developer.path + "/").utf8)) else { throw Failure.invalidPath }
            }
            guard Data(library.path.utf8).starts(with: Data((libraries.path + "/").utf8)),
                  Data(resources.path.utf8).starts(with: Data((libraries.path + "/").utf8)) else { throw Failure.invalidPath }
            names = [developer, library, libraries, sdk, resources, sandbox].map { Data($0.path.utf8) }
        }

        func directoryIdentities(additional: [URL] = []) throws -> [FileIdentity] {
            // Check ancestors through the selected CLT root or Xcode bundle. Public
            // ancestors may be admin-writable; same-user rename races are not
            // claimed to be eliminated by these pathname checks.
            var result: [FileIdentity] = []
            var seen = Set<Data>()
            let boundary = Data(developer.path.utf8) == Data("/Library/Developer/CommandLineTools".utf8)
                ? developer : developer.deletingLastPathComponent().deletingLastPathComponent()
            for endpoint in [library.deletingLastPathComponent(), libraries, sdk, resources] + additional {
                var current = endpoint
                while true {
                    let name = Data(current.path.utf8)
                    guard name == Data(boundary.path.utf8) || name.starts(with: Data((boundary.path + "/").utf8)) else { throw Failure.invalidPath }
                    if seen.contains(name) { break }
                    let identity = try FileIdentity.read(current, directory: true)
                    guard identity.owner == 0, identity.mode & 0o022 == 0 else { throw Failure.invalidOwnership }
                    result.append(identity)
                    seen.insert(name)
                    if Data(current.path.utf8) == Data(boundary.path.utf8) { break }
                    current.deleteLastPathComponent()
                    guard Data(current.path.utf8) == Data(boundary.path.utf8)
                            || Data(current.path.utf8).starts(with: Data((boundary.path + "/").utf8)) else { throw Failure.invalidPath }
                }
            }
            return result
        }
    }

    fileprivate struct Identity: Equatable, Sendable {
        let paths: Paths
        let directories: [FileIdentity]
        let library: Binary
        let sandbox: Binary
        let dependencies: NativeLanguageServiceDependencyGraph.Snapshot
        let dependencyBinaries: [Binary]
    }
    fileprivate struct FileIdentity: Equatable, Sendable {
        let path: Data
        let device: dev_t, inode: ino_t, generation: UInt32, size: off_t
        let owner: uid_t, mode: mode_t
        let acl: ProjectFileWriteACLObservation
        let modifiedSeconds: Int, modifiedNanoseconds: Int, changedSeconds: Int, changedNanoseconds: Int
        static func read(_ url: URL, directory: Bool) throws -> Self {
            try NativeLanguageServiceToolchain.validateCanonical(url)
            var value = stat()
            guard lstat(url.path, &value) == 0,
                  value.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
                  directory || (value.st_size > 0 && access(url.path, R_OK) == 0) else { throw Failure.invalidPath }
            let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard descriptor >= 0 else { throw Failure.invalidPath }
            defer { Darwin.close(descriptor) }
            var opened = stat(), after = stat(), named = stat()
            func matches(_ other: stat) -> Bool {
                other.st_dev == value.st_dev && other.st_ino == value.st_ino
                    && other.st_gen == value.st_gen && other.st_mode == value.st_mode
                    && other.st_uid == value.st_uid && other.st_gid == value.st_gid
                    && other.st_size == value.st_size
                    && other.st_mtimespec.tv_sec == value.st_mtimespec.tv_sec
                    && other.st_mtimespec.tv_nsec == value.st_mtimespec.tv_nsec
                    && other.st_ctimespec.tv_sec == value.st_ctimespec.tv_sec
                    && other.st_ctimespec.tv_nsec == value.st_ctimespec.tv_nsec
            }
            guard fstat(descriptor, &opened) == 0, matches(opened) else { throw Failure.changedToolchain }
            let acl: ProjectFileWriteACLObservation
            do { acl = try NativeLanguageServiceCodeACL.inspect(descriptor: descriptor) }
            catch { throw Failure.invalidOwnership }
            guard fstat(descriptor, &after) == 0, matches(after),
                  lstat(url.path, &named) == 0, matches(named) else { throw Failure.changedToolchain }
            return Self(path: Data(url.path.utf8), device: value.st_dev, inode: value.st_ino,
                generation: value.st_gen, size: value.st_size, owner: value.st_uid, mode: value.st_mode,
                acl: acl,
                modifiedSeconds: value.st_mtimespec.tv_sec, modifiedNanoseconds: value.st_mtimespec.tv_nsec,
                changedSeconds: value.st_ctimespec.tv_sec, changedNanoseconds: value.st_ctimespec.tv_nsec)
        }
    }
    fileprivate struct Binary: Equatable, Sendable {
        let file: FileIdentity
        let hash: Data
        static func read(_ url: URL, identifier: String) throws -> Self {
            let before = try FileIdentity.read(url, directory: false)
            guard before.owner == 0, before.mode & 0o022 == 0 else { throw Failure.invalidOwnership }
            var code: SecStaticCode?, requirement: SecRequirement?
            let rule = "anchor apple and identifier \"\(identifier)\""
            guard SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(), &code) == errSecSuccess, let code,
                  SecRequirementCreateWithString(rule as CFString, SecCSFlags(), &requirement) == errSecSuccess, let requirement,
                  SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), requirement) == errSecSuccess else {
                throw Failure.invalidSignature
            }
            var information: CFDictionary?
            guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
                  let information, let hash = (information as NSDictionary)[kSecCodeInfoUnique] as? Data, !hash.isEmpty,
                  try FileIdentity.read(url, directory: false) == before else { throw Failure.changedToolchain }
            return Self(file: before, hash: hash)
        }
    }

    private static func canonical(_ url: URL) throws -> URL {
        guard url.isFileURL, url.host == nil || url.host == "", url.query == nil, url.fragment == nil,
              url.path.hasPrefix("/"), !url.path.utf8.contains(0), url.path.utf8.count <= 4096,
              let bytes = realpath(url.path, nil) else { throw Failure.invalidPath }
        defer { free(bytes) }
        guard let value = String(validatingUTF8: bytes) else { throw Failure.invalidPath }
        return URL(fileURLWithPath: value)
    }
    private static func validateCanonical(_ url: URL) throws {
        guard Data(try canonical(url).path.utf8) == Data(url.path.utf8) else { throw Failure.invalidPath }
    }
}
