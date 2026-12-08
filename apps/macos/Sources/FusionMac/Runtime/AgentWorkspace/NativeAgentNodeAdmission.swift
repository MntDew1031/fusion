import CryptoKit
import Darwin
import Foundation
import FusionCore

/// One reviewed observation of the entry script and admitted Node image. This
/// type neither launches a process nor grants sandbox access.
final class NativeAgentNodeAdmission: @unchecked Sendable {
    enum Failure: Error, LocalizedError {
        case unsupportedCommand, changedIdentity, unsafeRuntime, invalidGraph, resourceLimit, expired
        var errorDescription: String? {
            switch self {
            case .unsupportedCommand: "Node admission requires node and one relative .cjs script, with no shell syntax, options or extra arguments."
            case .changedIdentity: "The reviewed Node runtime or entry script changed. A new exact runtime review is required."
            case .unsafeRuntime: "The Node runtime does not match the exact reviewed image, ownership, permissions or signature inventory."
            case .invalidGraph: "The Node dependency graph or a searched path differs from the reviewed inventory. No extra files are admitted."
            case .resourceLimit: "The Node inspection exceeded its bounded file, path, metadata or hashing limit."
            case .expired: "Node identity verification was cancelled or exceeded its five-second budget."
            }
        }
    }

    #if DEBUG && !FUSION_RELEASE_BUILD && !FUSION_BUNDLED_NODE_QA
    static let requestedExecutable = "/opt/homebrew/bin/node"
    static let fixedArguments = ["--no-addons", "--no-global-search-paths", "--no-experimental-ffi", "--"]
    #else
    static let requestedExecutable = "node"
    // Official Node 24.22.3 has no FFI API or --no-experimental-ffi option.
    static let fixedArguments = ["--no-addons", "--no-global-search-paths", "--"]
    #endif
    var executablePath: String { runtime.executablePath }
    var imagePaths: [String] { runtime.imagePaths }
    let scriptPath: String
    var manifestDigest: String { runtime.manifestDigest }
    var effectiveArguments: [String] { [executablePath] + Self.fixedArguments + [scriptPath] }
    var summary: String {
        #if DEBUG && !FUSION_RELEASE_BUILD && !FUSION_BUNDLED_NODE_QA
        "Node admission v1; Node \(NativeAgentNodeManifest.packageVersion) arm64; 97 exact images; executable SHA256 "
            + NativeAgentNodeManifest.images.first(where: { $0.path == executablePath })!.sha256
            + "; manifest SHA256 " + manifestDigest + "; entry SHA256 " + scriptDigest
            + "; observed identity only; current-user/admin-owned Homebrew paths; no concurrent runtime changes."
        #else
        "Node admission v2; sealed signed bundled Node 24.22.3; executable SHA256 "
            + runtime.executableDigest + "; manifest SHA256 " + manifestDigest + "; entry SHA256 " + scriptDigest
            + "; observed identity only; signed Fusion bundle; no concurrent runtime changes."
        #endif
    }

    func reviewObservation() throws -> NativeChatToolNodeReview {
        func digestBytes(_ text: String) throws -> Data {
            let bytes = Array(text.utf8)
            guard bytes.count == 64 else { throw Failure.unsafeRuntime }
            return try Data(stride(from: 0, to: bytes.count, by: 2).map { index in
                guard let byte = UInt8(String(decoding: bytes[index...index + 1], as: UTF8.self), radix: 16) else {
                    throw Failure.unsafeRuntime
                }
                return byte
            })
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let arguments = try encoder.encode(effectiveArguments)
        return try .init(manifestSHA256: digestBytes(manifestDigest), entrySHA256: digestBytes(scriptDigest),
            effectiveArguments: .init(sha256: Data(SHA256.hash(data: arguments)), byteCount: arguments.count))
    }

    private let root: AgentWorkspaceRoot
    private let relativeScript: String
    private let script: AgentWorkspaceDescriptor
    private let scriptChain: [AgentWorkspaceMetadata]
    private let scriptIdentity: Identity
    private let scriptDigest: String
    private let runtime: Runtime

    private init(root: AgentWorkspaceRoot, relativeScript: String, script: AgentWorkspaceDescriptor,
                 chain: [AgentWorkspaceMetadata], identity: Identity, digest: String, runtime: Runtime) {
        self.root = root; self.relativeScript = relativeScript; self.script = script
        scriptChain = chain; scriptIdentity = identity; scriptDigest = digest; self.runtime = runtime
        scriptPath = root.url.appendingPathComponent(relativeScript).path
    }

    static func prepare(command: String, root: AgentWorkspaceRoot, workingDirectory: String) throws -> NativeAgentNodeAdmission? {
        guard let selected = try scriptArgument(command) else { return nil }
        let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        let budget = Budget(deadline: deadline, cancelled: { Task.isCancelled })
        guard NativeWorkspaceToolLimits.validPath(workingDirectory, allowRoot: true) else { throw Failure.unsupportedCommand }
        let relative = workingDirectory == "." ? selected : workingDirectory + "/" + selected
        guard NativeWorkspaceToolLimits.validPath(relative, allowRoot: false),
              !relative.split(separator: "/").contains(where: { AgentWorkspaceRoot.isRecoveryName($0) }) else {
            throw Failure.unsupportedCommand
        }
        let workspace = root.url.path
        #if DEBUG && !FUSION_RELEASE_BUILD && !FUSION_BUNDLED_NODE_QA
        // A project grant must not contain the Homebrew runtime, or be contained by it.
        guard !overlaps(workspace, "/opt/homebrew") else { throw Failure.unsafeRuntime }
        #else
        // Do not let a project grant mutate the signed app's resource tree.
        guard !overlaps(workspace, Bundle.main.bundleURL.path) else { throw Failure.unsafeRuntime }
        #endif
        let (script, chain) = try root.open(path: relative, directory: false)
        let identity = try Identity.read(script.value)
        guard identity.mode & S_IFMT == S_IFREG, identity.links == 1 else { throw Failure.unsafeRuntime }
        var hashed: Int64 = 0
        let digest = try hash(script.value, expected: identity, budget: budget, hashed: &hashed)
        let runtime = try inspect(budget: budget, hashed: &hashed)
        try root.verify(path: relative, directory: false, chain: chain)
        guard try Identity.read(script.value) == identity else { throw Failure.changedIdentity }
        try budget.check()
        return .init(root: root, relativeScript: relative, script: script, chain: chain,
                     identity: identity, digest: digest, runtime: runtime)
    }

    /// Caller supplies the command deadline, or a separate bounded post-settlement
    /// deadline. Each full inspection is additionally capped at five seconds.
    func revalidate(deadline: UInt64, cancelled: @escaping @Sendable () -> Bool) throws {
        let budget = Budget(deadline: min(deadline, DispatchTime.now().uptimeNanoseconds + 5_000_000_000), cancelled: cancelled)
        try budget.check()
        try validateMetadata(deadline: budget.deadline, cancelled: cancelled)
        var hashed: Int64 = 0
        guard try Self.hash(script.value, expected: scriptIdentity, budget: budget, hashed: &hashed) == scriptDigest else {
            throw Failure.changedIdentity
        }
        let current = try Self.inspect(budget: budget, hashed: &hashed)
        guard current.identities == runtime.identities, current.absent == runtime.absent,
              current.executableDigest == runtime.executableDigest,
              current.manifestDigest == runtime.manifestDigest else { throw Failure.changedIdentity }
        try validateMetadata(deadline: budget.deadline, cancelled: cancelled)
        try budget.check()
    }

    /// Bounded stat checks for the worker's existing supervision cadence.
    /// Directory timestamps outside the workspace are intentionally pinned too:
    /// a package operation invalidates this observation even if image bytes match.
    func validateMetadata(deadline: UInt64 = UInt64.max, cancelled: @escaping @Sendable () -> Bool = { false }) throws {
        let budget = Budget(deadline: min(deadline, DispatchTime.now().uptimeNanoseconds + 5_000_000_000), cancelled: cancelled)
        try budget.check()
        try root.verify(path: relativeScript, directory: false, chain: scriptChain)
        guard try Identity.read(script.value) == scriptIdentity,
              try Identity.read(path: scriptPath) == scriptIdentity else { throw Failure.changedIdentity }
        for (path, expected) in runtime.identities {
            try budget.check()
            guard try Identity.read(path: path) == expected else { throw Failure.changedIdentity }
        }
        for path in runtime.absent { try budget.check(); try Self.requireAbsent(path) }
        for (index, file) in runtime.files.enumerated() {
            try budget.check()
            guard try Identity.read(file.value) == runtime.identities[runtime.imagePaths[index]] else {
                throw Failure.changedIdentity
            }
        }
    }

    /// A deliberately small grammar, not a shell parser. Nil keeps ordinary
    /// commands on the existing shell policy; Node-looking unsupported requests
    /// throw rather than acquiring access through a shell fallback.
    static func scriptArgument(_ command: String) throws -> String? {
        try scriptArgument(command, executable: requestedExecutable)
    }

    // This exercises the identical release grammar in default DEBUG XCTest;
    // production never accepts a caller-selected executable.
    #if DEBUG && !FUSION_RELEASE_BUILD && !FUSION_BUNDLED_NODE_QA
    static func bundledScriptArgumentForTest(_ command: String) throws -> String? {
        try scriptArgument(command, executable: "node")
    }
    #endif

    private static func scriptArgument(_ command: String, executable requested: String) throws -> String? {
        let leading = command.drop(while: { $0.isWhitespace })
        let executable: Substring
        if let quote = leading.first, quote == "'" || quote == "\"" {
            let value = leading.dropFirst()
            executable = value.prefix(while: { $0 != quote })
        } else {
            executable = leading.prefix(while: { !$0.isWhitespace && !";&|()".contains($0) })
        }
        // Mentioning Node in an ordinary command or invoking a wrapper does not
        // opt that shell command into this lane or grant it any runtime access.
        let name = executable.split(separator: "/", omittingEmptySubsequences: false).last
        guard name == "node" || name == "fusion-node" else { return nil }
        guard command.utf8.count <= 8192, !command.contains("\0"),
              !command.contains(where: { $0.isNewline || $0 == "\t" }),
              !command.contains(where: { "$`;|&<>\\(){}[]*?!~".contains($0) }) else { throw Failure.unsupportedCommand }
        var rest = command.trimmingCharacters(in: .whitespaces)[...]
        func token() throws -> String {
            while rest.first == " " { rest.removeFirst() }
            guard let first = rest.first else { throw Failure.unsupportedCommand }
            if first == "'" || first == "\"" {
                rest.removeFirst()
                guard let end = rest.firstIndex(of: first) else { throw Failure.unsupportedCommand }
                let result = String(rest[..<end]); rest = rest[rest.index(after: end)...]
                guard rest.isEmpty || rest.first == " " else { throw Failure.unsupportedCommand }
                return result
            }
            let end = rest.firstIndex(of: " ") ?? rest.endIndex
            let result = String(rest[..<end]); rest = rest[end...]
            guard !result.contains("'"), !result.contains("\"") else { throw Failure.unsupportedCommand }
            return result
        }
        guard try token() == requested else { throw Failure.unsupportedCommand }
        let script = try token()
        guard rest.allSatisfy({ $0 == " " }), !script.hasPrefix("-"), script.hasSuffix(".cjs"),
              !script.contains("'"), !script.contains("\""),
              script.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              NativeWorkspaceToolLimits.validPath(script, allowRoot: false) else { throw Failure.unsupportedCommand }
        return script
    }

    struct Budget {
        let deadline: UInt64
        let cancelled: @Sendable () -> Bool
        func check() throws {
            guard !cancelled(), !Task.isCancelled, DispatchTime.now().uptimeNanoseconds < deadline else { throw Failure.expired }
        }
    }

    private struct Runtime {
        let executablePath: String
        let imagePaths: [String]
        let executableDigest: String
        let manifestDigest: String
        let identities: [String: Identity]
        let absent: Set<String>
        let files: [AgentWorkspaceDescriptor]
    }

    struct Identity: Equatable {
        let device: dev_t, inode: ino_t, generation: UInt32, mode: mode_t, size: off_t
        let owner: uid_t, group: gid_t, links: nlink_t, flags: UInt32
        let modifiedSeconds: Int, modifiedNanos: Int, changedSeconds: Int, changedNanos: Int
        init(_ value: stat) {
            device = value.st_dev; inode = value.st_ino; generation = value.st_gen; mode = value.st_mode
            size = value.st_size; owner = value.st_uid; group = value.st_gid; links = value.st_nlink; flags = value.st_flags
            modifiedSeconds = value.st_mtimespec.tv_sec; modifiedNanos = value.st_mtimespec.tv_nsec
            changedSeconds = value.st_ctimespec.tv_sec; changedNanos = value.st_ctimespec.tv_nsec
        }
        static func read(_ descriptor: Int32) throws -> Self {
            var value = stat()
            guard fstat(descriptor, &value) == 0 else { throw Failure.changedIdentity }
            return .init(value)
        }
        static func read(path: String) throws -> Self {
            var value = stat()
            guard lstat(path, &value) == 0 else { throw Failure.changedIdentity }
            return .init(value)
        }
    }

    #if DEBUG && !FUSION_RELEASE_BUILD && !FUSION_BUNDLED_NODE_QA
    private static func inspect(budget: Budget, hashed: inout Int64) throws -> Runtime {
        #if !arch(arm64)
        throw Failure.unsafeRuntime
        #else
        guard geteuid() == 501, NativeAgentNodeManifest.images.count == 97,
              NativeAgentNodeManifest.images.count <= 128 else { throw Failure.unsafeRuntime }
        var identities: [String: Identity] = [:]
        // Pin every lexical alias and every canonical ancestor before reading code.
        let rootIdentity = try Identity.read(path: "/")
        guard rootIdentity.owner == 0, rootIdentity.mode & 0o022 == 0 else { throw Failure.unsafeRuntime }
        identities["/"] = rootIdentity
        for node in NativeAgentNodeManifest.nodes {
            try budget.check()
            let value = try Identity.read(path: node.path)
            guard value.device == node.device, value.inode == node.inode, value.owner == node.owner,
                  value.group == node.group, value.mode == node.mode,
                  value.size == node.size, value.links == node.links, value.flags == node.flags,
                  value.modifiedSeconds == node.modifiedSeconds, value.modifiedNanos == node.modifiedNanos,
                  value.changedSeconds == node.changedSeconds, value.changedNanos == node.changedNanos,
                  value.mode & 0o002 == 0, value.owner == 0 || value.owner == geteuid(),
                  value.owner == 0 || value.group == 80 else { throw Failure.unsafeRuntime }
            if value.mode & 0o020 != 0 {
                guard ["/opt/homebrew/bin", "/opt/homebrew/opt", "/opt/homebrew/Cellar"].contains(node.path),
                      value.mode & S_IFMT == S_IFDIR else { throw Failure.unsafeRuntime }
            }
            if let target = node.target {
                guard value.mode & S_IFMT == S_IFLNK, value.links == 1,
                      try linkTarget(node.path) == target else { throw Failure.changedIdentity }
                try requireNoLinkACL(node.path)
            } else {
                guard value.mode & S_IFMT == S_IFDIR || (value.mode & S_IFMT == S_IFREG && value.links == 1) else {
                    throw Failure.unsafeRuntime
                }
                let file = try openFile(node.path)
                guard try Identity.read(file.value) == value else { throw Failure.changedIdentity }
                let acl = try ProjectFileWriteObservationPOSIXFileSystem().acl(file.value, maximumBytes: 16 * 1024, maximumEntries: 64)
                switch acl {
                case .absent: break
                case .present(_, let entries, _): guard entries.isEmpty else { throw Failure.unsafeRuntime }
                }
            }
            identities[node.path] = value
        }
        guard try canonical(requestedExecutable) == NativeAgentNodeManifest.executable else { throw Failure.changedIdentity }
        var files: [AgentWorkspaceDescriptor] = []
        var images: [String: NativeLanguageServiceMachO.Image] = [:]
        var metadataBytes = 0
        for expected in NativeAgentNodeManifest.images {
            try budget.check()
            guard let identity = identities[expected.path], identity.size == expected.size,
                  try canonical(expected.path) == expected.path else { throw Failure.unsafeRuntime }
            let file = try openFile(expected.path)
            guard try Identity.read(file.value) == identity,
                  try hash(file.value, expected: identity, budget: budget, hashed: &hashed) == expected.sha256 else {
                throw Failure.changedIdentity
            }
            // The frozen inventory is thin ARM64. Bound the total LC metadata in
            // addition to the shared reader's unchanged per-image limits.
            var header = [UInt32](repeating: 0, count: 8)
            guard pread(file.value, &header, 32, 0) == 32, UInt32(littleEndian: header[0]) == 0xfeedfacf else {
                throw Failure.invalidGraph
            }
            metadataBytes += Int(UInt32(littleEndian: header[5]))
            guard metadataBytes <= 16 * 1024 * 1024 else { throw Failure.resourceLimit }
            let image = try NativeLanguageServiceMachO.read(URL(fileURLWithPath: expected.path))
            guard image.cpuSubtype == 0 else { throw Failure.invalidGraph }
            images[expected.path] = image
            // Full SHA256 pins the exact bytes (including the ad-hoc signature)
            // independently verified in the approved inventory. Do not call a
            // synchronous trust service inside the execution budget: it adds no
            // publisher identity and cannot be cancelled mid-call.
            try budget.check()
            guard try Identity.read(file.value) == identity else { throw Failure.changedIdentity }
            files.append(file)
        }
        var absent = Set<String>()
        let graph = try resolveGraph(images: images, identities: identities, absent: &absent, budget: budget)
        guard digest(Data(graph.utf8)) == NativeAgentNodeManifest.graphDigest else { throw Failure.invalidGraph }
        for (path, before) in identities {
            try budget.check()
            guard try Identity.read(path: path) == before else { throw Failure.changedIdentity }
        }
        for path in absent { try requireAbsent(path) }
        return .init(executablePath: NativeAgentNodeManifest.executable,
                     imagePaths: NativeAgentNodeManifest.images.map(\.path),
                     executableDigest: NativeAgentNodeManifest.images.first(where: { $0.path == NativeAgentNodeManifest.executable })!.sha256,
                     manifestDigest: NativeAgentNodeManifest.sourceDigest,
                     identities: identities, absent: absent, files: files)
        #endif
    }

    private static func resolveGraph(images: [String: NativeLanguageServiceMachO.Image], identities: [String: Identity],
                                     absent: inout Set<String>, budget: Budget) throws -> String {
        var roots: [String: [String]] = [:]
        for path in images.keys.sorted() {
            roots[path] = try images[path]!.rpaths.map { try expand($0, loader: path) }
        }
        let allRoots = Set(roots.values.flatMap { $0 })
        let admitted = Set(images.keys)
        var observed: [String: String] = [:]
        func candidate(_ path: String) throws -> String? {
            try budget.check()
            if absent.contains(path) { return nil }
            if let current = observed[path] { return current }
            guard path.utf8.count <= 4096 else { throw Failure.resourceLimit }
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
            // No uninspected search parent, even for a missing candidate.
            let resolvedParent = try canonical(parent)
            guard ((identities[resolvedParent]?.mode ?? 0) & S_IFMT) == S_IFDIR else { throw Failure.invalidGraph }
            var value = stat()
            if lstat(path, &value) != 0 {
                guard errno == ENOENT else { throw Failure.invalidGraph }
                absent.insert(path); return nil
            }
            let endpoint = resolvedParent + "/" + URL(fileURLWithPath: path).lastPathComponent
            guard identities[endpoint] != nil else { throw Failure.invalidGraph }
            let result = try canonical(path)
            guard admitted.contains(result) else { throw Failure.invalidGraph }
            observed[path] = result
            return result
        }
        var result = ""
        var reachable = Set([NativeAgentNodeManifest.executable])
        var edges: [String: [String]] = [:]
        for path in images.keys.sorted() {
            try budget.check()
            let image = images[path]!
            result += "I\t" + path + "\n"
            for rpath in image.rpaths { result += "R\t" + rpath + "\n" }
            for dependency in image.dependencies {
                let target: String
                if NativeAgentNodeManifest.systemLeaves.contains(dependency.path) {
                    target = dependency.path
                } else if dependency.path.hasPrefix("@rpath/") {
                    let suffix = String(dependency.path.dropFirst(7))
                    var selected: String?
                    for directory in roots[path]! {
                        if let found = try candidate(directory + "/" + suffix) {
                            if let selected, selected != found { throw Failure.invalidGraph }
                            selected = found
                        }
                    }
                    // Every current import must resolve locally. A dependency
                    // cannot gain authority from an inherited runpath stack.
                    guard let selected else { throw Failure.invalidGraph }
                    // Reject a different existing target in ANY possible inherited
                    // runpath. This conservative check avoids emulating dyld stacks.
                    for directory in allRoots {
                        if let found = try candidate(directory + "/" + suffix), found != selected { throw Failure.invalidGraph }
                    }
                    target = selected
                } else {
                    guard let found = try candidate(expand(dependency.path, loader: path)) else { throw Failure.invalidGraph }
                    target = found
                }
                result += "D\t" + dependency.path + "\t" + (dependency.weak ? "1" : "0") + "\t" + target + "\n"
                if admitted.contains(target) { edges[path, default: []].append(target) }
            }
        }
        var pending = Array(reachable)
        while let path = pending.popLast() {
            for next in edges[path] ?? [] where reachable.insert(next).inserted { pending.append(next) }
        }
        guard reachable == admitted else { throw Failure.invalidGraph }
        return result
    }

    static func expand(_ path: String, loader: String) throws -> String {
        let result: String
        if path == "@loader_path" || path.hasPrefix("@loader_path/") {
            result = URL(fileURLWithPath: loader).deletingLastPathComponent().path + path.dropFirst(12)
        } else if path.hasPrefix("/opt/homebrew/") {
            result = path
        } else { throw Failure.invalidGraph }
        let normalized = URL(fileURLWithPath: result).standardizedFileURL.path
        guard normalized.hasPrefix("/opt/homebrew/"), normalized.utf8.count <= 4096,
              !normalized.contains("\n"), !normalized.contains("\t"), !normalized.contains("\0") else { throw Failure.invalidGraph }
        return normalized
    }
    #else
    private static func inspect(budget: Budget, hashed: inout Int64) throws -> Runtime {
        try budget.check()
        // This verifies the sealed helper, team identity and live Fusion app.
        // No developer executable or Homebrew fallback is available here.
        let node = try BundledNativeHelperLocator.locateRuntimeNode()
        try budget.check()
        let path = node.path
        guard path.hasPrefix(Bundle.main.bundleURL.path + "/Contents/Resources/Updater/"),
              node.lastPathComponent == "fusion-node" else { throw Failure.unsafeRuntime }
        let identity = try Identity.read(path: path)
        guard identity.mode & S_IFMT == S_IFREG, identity.links == 1,
              identity.mode & 0o022 == 0, identity.mode & 0o111 != 0,
              identity.size > 0 else { throw Failure.unsafeRuntime }
        let file = try openFile(path)
        guard try Identity.read(file.value) == identity else { throw Failure.changedIdentity }
        let executableDigest = try hash(file.value, expected: identity, budget: budget, hashed: &hashed)
        let manifestDigest = digest(Data(("Fusion bundled Node 24.22.3\0" + path + "\0" + executableDigest).utf8))
        try budget.check()
        return .init(executablePath: path, imagePaths: [path], executableDigest: executableDigest,
                     manifestDigest: manifestDigest, identities: [path: identity], absent: [], files: [file])
    }
    #endif

    private static func overlaps(_ left: String, _ right: String) -> Bool {
        left == right || left.hasPrefix(right + "/") || right.hasPrefix(left + "/")
    }
    private static func openFile(_ path: String) throws -> AgentWorkspaceDescriptor {
        try AgentWorkspaceDescriptor(Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
    }
    private static func canonical(_ path: String) throws -> String {
        guard path.utf8.count <= 4096, !path.contains("\0"), let value = realpath(path, nil) else { throw Failure.invalidGraph }
        defer { free(value) }
        guard let result = String(validatingUTF8: value) else { throw Failure.invalidGraph }
        return result
    }
    private static func linkTarget(_ path: String) throws -> String {
        var bytes = [UInt8](repeating: 0, count: 4097)
        let count = readlink(path, &bytes, bytes.count)
        guard count >= 0, count <= 4096, let target = String(bytes: bytes.prefix(count), encoding: .utf8) else {
            throw Failure.invalidGraph
        }
        return target
    }
    private static func requireNoLinkACL(_ path: String) throws {
        guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else {
            if errno == ENOENT { return }
            throw Failure.unsafeRuntime
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        guard acl_valid(acl) == 0, acl_get_entry(acl, ACL_FIRST_ENTRY.rawValue, &entry) == -1, errno == EINVAL else { throw Failure.unsafeRuntime }
    }
    static func requireAbsent(_ path: String) throws {
        var value = stat()
        guard lstat(path, &value) != 0, errno == ENOENT else { throw Failure.changedIdentity }
    }
    static func hash(_ descriptor: Int32, expected: Identity, budget: Budget, hashed: inout Int64) throws -> String {
        guard expected.size >= 0, expected.size <= 1_073_741_824 - hashed else { throw Failure.resourceLimit }
        var hasher = SHA256()
        var offset: off_t = 0
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        while offset < expected.size {
            try budget.check()
            let amount = pread(descriptor, &buffer, min(buffer.count, Int(expected.size - offset)), offset)
            if amount < 0, errno == EINTR { continue }
            guard amount > 0 else { throw Failure.changedIdentity }
            hasher.update(data: Data(buffer.prefix(amount)))
            offset += off_t(amount); hashed += Int64(amount)
        }
        guard try Identity.read(descriptor) == expected else { throw Failure.changedIdentity }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
