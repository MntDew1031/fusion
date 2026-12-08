import Foundation
import CryptoKit
import FusionCore

/// A deliberately narrow bridge to Docker Desktop. It never accepts a shell
/// command: a native parser turns two safe Docker forms into fixed argv values.
/// This is separate from `NativeAgentCommandHost` because Docker's daemon can
/// outlive its client process and cannot preserve that host's offline-sandbox
/// cleanup guarantee.
enum NativeAgentDockerAction {
    enum Kind: String, Sendable { case build, run, readOnly, lifecycle, compose, direct }

    struct Request: Sendable, Equatable {
        let kind: Kind
        let image: String
        let contextPath: String
        let dockerfilePath: String?
        let hostPort: Int?
        let containerPort: Int?
        let hostAddress: String?
        var containerName: String? = nil
    }

    /// Recognize only the two documented model-facing forms. The original text
    /// is never sent to a shell or to Docker.
    static func parse(command: String) -> Result<Request?, NativeAgentDockerActionFailure> {
        guard command.split(whereSeparator: { $0.isWhitespace }).first == "docker" else { return .success(nil) }
        let forbidden = CharacterSet(charactersIn: "\\\"'`$;|&<>\n\r\t")
        guard command.rangeOfCharacter(from: forbidden) == nil else { return .failure(.unsupported) }
        let tokens = command.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard tokens.first == "docker" else { return .success(nil) }
        let arguments = Array(tokens.dropFirst())
        if arguments.count == 4, arguments[0] == "build", arguments[1] == "-t" {
            let image = arguments[2]
            let context = arguments[3]
            guard validImage(image), NativeWorkspaceToolLimits.validPath(context, allowRoot: true) else {
                return .failure(.unsupported)
            }
            return .success(.init(kind: .build, image: image, contextPath: context, dockerfilePath: nil,
                                  hostPort: nil, containerPort: nil, hostAddress: nil))
        }
        if arguments.count == 6, arguments[0] == "build", arguments[1] == "-t", arguments[3] == "-f" {
            let image = arguments[2]
            let dockerfile = arguments[4]
            let context = arguments[5]
            guard validImage(image), NativeWorkspaceToolLimits.validPath(dockerfile),
                  NativeWorkspaceToolLimits.validPath(context, allowRoot: true) else {
                return .failure(.unsupported)
            }
            return .success(.init(kind: .build, image: image, contextPath: context, dockerfilePath: dockerfile,
                                  hostPort: nil, containerPort: nil, hostAddress: nil))
        }
        var runArguments = arguments
        var containerName: String?
        var nameIndex = 1
        while nameIndex < runArguments.count {
            let token = runArguments[nameIndex]
            if token == "--name" {
                guard containerName == nil, nameIndex + 1 < runArguments.count - 1,
                      NativeAgentDockerCommandPolicy.validContainerName(runArguments[nameIndex + 1]) else {
                    return .failure(.unsupported)
                }
                containerName = runArguments[nameIndex + 1]
                runArguments.removeSubrange(nameIndex...nameIndex + 1)
            } else if token.hasPrefix("--name=") {
                let value = String(token.dropFirst(7))
                guard containerName == nil, nameIndex < runArguments.count - 1,
                      NativeAgentDockerCommandPolicy.validContainerName(value) else {
                    return .failure(.unsupported)
                }
                containerName = value
                runArguments.remove(at: nameIndex)
            } else {
                nameIndex += 1
            }
        }
        let portIndex: Int
        let imageIndex: Int
        if runArguments.count == 4, runArguments[0] == "run", runArguments[1] == "-p" {
            portIndex = 2; imageIndex = 3
        } else if runArguments.count == 5, runArguments[0] == "run", runArguments[1] == "--rm", runArguments[2] == "-p" {
            portIndex = 3; imageIndex = 4
        } else {
            return .failure(.unsupported)
        }
        let image = runArguments[imageIndex]
        guard validImage(image), let (address, host, container) = parsePorts(runArguments[portIndex]) else {
            return .failure(.unsupported)
        }
        return .success(.init(kind: .run, image: image, contextPath: ".", dockerfilePath: nil,
                              hostPort: host, containerPort: container, hostAddress: address, containerName: containerName))
    }

    private static func validImage(_ value: String) -> Bool {
        guard (1...128).contains(value.utf8.count), value.unicodeScalars.allSatisfy({
            (48...57).contains($0.value) || (97...122).contains($0.value) || "._/-:".unicodeScalars.contains($0)
        }), let first = value.unicodeScalars.first,
              (48...57).contains(first.value) || (97...122).contains(first.value) else { return false }
        return !value.hasPrefix(".") && !value.contains("//") && !value.contains("..")
    }

    private static func parsePorts(_ value: String) -> (String?, Int, Int)? {
        var values = value.split(separator: ":", omittingEmptySubsequences: false)
        var address: String?
        if values.count == 3 {
            address = String(values.removeFirst())
            guard address == "127.0.0.1" || address == "0.0.0.0" else { return nil }
        }
        guard values.count == 2, values.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let host = Int(values[0]), let container = Int(values[1]),
              (1024...65535).contains(host), (1...65535).contains(container) else { return nil }
        return (address, host, container)
    }
}

enum NativeAgentDockerActionFailure: Error, LocalizedError {
    case unsupported, unavailable, inactive, pending, unsafeContext, unownedContainer, unsafeConfiguration
    var errorDescription: String? {
        switch self {
        case .unsupported:
            "This Docker form is unavailable. Supported forms include typed builds/runs, read-only queries, reviewed lifecycle operations, and validated image-only Compose stacks. Mounts, privileges, alternate endpoints, credential/configuration commands, shell operators, and arbitrary Docker options are unavailable."
        case .unownedContainer: "Docker could not verify canonical resource identity or this Compose namespace’s Fusion ownership. No external action was launched."
        case .unsafeConfiguration: "This Docker configuration cannot be proven safe. Run and Compose creation require an existing local image with safe environment metadata; use a separate reviewed pull if needed. Compose builds, mounts, external resources, privileged namespaces, secret references, and host configuration reads are unavailable."
        case .unavailable: "Docker Desktop's CLI is unavailable. No external action was launched."
        case .inactive: "This Docker action is no longer active."
        case .pending: "Another Docker action is awaiting approval or running."
        case .unsafeContext: "Docker build requires a regular Dockerfile inside an inspected project context with no links or special files. No external action was launched."
        }
    }
}

struct NativeAgentDockerActionReview: Identifiable, Equatable, Sendable {
    let id: UUID
    let kind: NativeAgentDockerAction.Kind
    let command: String
    let workingDirectory: String
    let timeoutSeconds: Int
    let image: String
    let hostPort: Int?
    let containerPort: Int?
    let hostAddress: String?

    var policyAutomaticApprovalReason: String? = nil

    var automaticApprovalReason: String? {
        switch kind {
        case .build: "Frozen project Docker build with no extra Docker privileges."
        case .run: hostAddress == "127.0.0.1"
            ? "Container publishes only on 127.0.0.1, without mounts or extra Docker privileges." : nil
        case .readOnly: "Read-only query against the approved local Docker socket."
        case .lifecycle, .compose, .direct: policyAutomaticApprovalReason
        }
    }

    var approvalReason: String {
        automaticApprovalReason ?? (kind == .run
            ? "This container publishes beyond loopback and may be reachable from other devices. Review this exact host binding."
            : "Review the exact Docker arguments and external effects. Stopping the Docker client does not stop containers.")
    }

    func requiresApproval(in mode: NativeAgentApprovalMode) -> Bool {
        switch mode {
        case .askForApproval: true
        case .approveForMe: automaticApprovalReason == nil
        case .fullAccess: false
        }
    }

    /// Exact argv supplied to Process. Kept separate from display text so file
    /// paths containing spaces are never ambiguously reconstructed.
    let arguments: [String]
}

struct NativeAgentPreparedDockerAction: @unchecked Sendable {
    let root: AgentWorkspaceRoot
    let directory: AgentWorkspaceDescriptor
    let chain: [AgentWorkspaceMetadata]
    let review: NativeAgentDockerActionReview
    let arguments: [String]
    let serviceName: String?
    let buildSnapshot: NativeAgentDockerBuildSnapshot?
    var normalizationProtectedPaths: [String]? = nil
    var composeScope: NativeAgentDockerComposeScope? = nil

    func validate() throws {
        try root.validate()
        guard try directory.metadata().sameIdentity(as: chain.last!) else { throw AgentWorkspaceFailure.changed }
        try root.verify(path: review.workingDirectory, directory: true, chain: chain)
        try buildSnapshot?.validate()
    }

    func discard() { buildSnapshot?.discard() }
}

/// Docker receives a Fusion-owned copy of a build context rather than a live
/// project path. This prevents a project mutation after review from changing
/// the bytes Docker reads. The directory is private app storage, never a
/// project-controlled temporary folder.
final class NativeAgentDockerBuildSnapshot: @unchecked Sendable {
    let directory: URL
    private let expectedMetadata: AgentWorkspaceMetadata

    init(directory: URL) throws {
        self.directory = directory
        var metadata = stat()
        guard fstatat(AT_FDCWD, directory.path, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw NativeAgentDockerActionFailure.unsafeContext
        }
        expectedMetadata = AgentWorkspaceMetadata(metadata)
        guard expectedMetadata.kind == "directory" else {
            throw NativeAgentDockerActionFailure.unsafeContext
        }
    }

    func validate() throws {
        var metadata = stat()
        guard fstatat(AT_FDCWD, directory.path, &metadata, AT_SYMLINK_NOFOLLOW) == 0,
              AgentWorkspaceMetadata(metadata).sameIdentity(as: expectedMetadata) else {
            throw NativeAgentDockerActionFailure.unsafeContext
        }
    }

    func discard() { try? FileManager.default.removeItem(at: directory) }

    deinit { discard() }
}

/// Production always uses the local daemon and a credential-free CLI environment.
/// The executable/snapshot override exists only in debug builds for synthetic tests.
struct NativeAgentDockerExecutionConfiguration: Sendable {
    let executablePath: String
    let snapshotRoot: URL?
    let daemonSocketPath: String
    let isTesting: Bool
    static let production = Self(executablePath: "/Applications/Docker.app/Contents/Resources/bin/docker", snapshotRoot: nil,
                                 daemonSocketPath: "/var/run/docker.sock", isTesting: false)
    private init(executablePath: String, snapshotRoot: URL?, daemonSocketPath: String, isTesting: Bool) {
        self.executablePath = executablePath
        self.snapshotRoot = snapshotRoot
        self.daemonSocketPath = daemonSocketPath
        self.isTesting = isTesting
    }
    #if DEBUG && !FUSION_RELEASE_BUILD
    static func testing(executableURL: URL, snapshotRoot: URL, daemonSocketURL: URL? = nil) -> Self {
        Self(executablePath: executableURL.path, snapshotRoot: snapshotRoot,
             daemonSocketPath: daemonSocketURL?.path ?? "/var/run/docker.sock", isTesting: true)
    }
    #endif
}

enum NativeAgentDockerEnvironmentProjection {
    /// Only this boolean leaves Docker's formatter. Never return environment
    /// names or values through the native preflight or model receipt.
    static let unsafe = #"{{$unsafe := false}}{{range .Config.Env}}{{$entry := split . "="}}{{if lt (len $entry) 2}}{{$unsafe = true}}{{else}}{{$value := lower (join (slice $entry 1) "=")}}{{if or (eq $value "") (eq (printf "%.5s" $value) "se://") (eq (printf "%.5s" $value) "op://")}}{{$unsafe = true}}{{end}}{{end}}{{end}}{{$unsafe}}"#
}

enum NativeAgentDockerProjectOwnership {
    static func token(volumeUUID: UUID?, inode: UInt64, generation: UInt32,
                      runtimeIdentity: ProjectFileIdentity) -> String {
        // The existing descriptor-based volume anchor survives APFS device
        // rebinding. Inode+generation distinguishes a replacement project.
        let data = volumeUUID.map {
            Data("fusion-docker-v1:\($0.uuidString.lowercased()):\(inode):\(generation)".utf8)
        } ?? runtimeIdentity.bytes
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

struct NativeAgentDockerComposeScope: Sendable, Equatable {
    let namespace: String
    let containerIDs: [String]
    let networkIDs: [String]
    let loopback: Bool
}

actor NativeAgentDockerActionHost {
    nonisolated let grantID: String
    nonisolated let rootIdentity: ProjectFileIdentity
    private var root: AgentWorkspaceRoot?
    private var pending: NativeAgentPreparedDockerAction?
    private var running: NativeAgentDockerActionCancellation?
    private let configuration: NativeAgentDockerExecutionConfiguration
    private let protectedPaths: NativeAgentProtectedPaths
    private let projectLabel: String

    init(rootURL: URL, grantID: String,
         protectedPaths: NativeAgentProtectedPaths = .fusionPrivateStorage,
         configuration: NativeAgentDockerExecutionConfiguration = .production) throws {
        guard NativeWorkspaceToolLimits.validID(grantID) else { throw NativeAgentDockerActionFailure.inactive }
        let protectedPaths = Self.protectedScope(from: protectedPaths)
        try protectedPaths.validateGrantRoot(rootURL)
        try protectedPaths.validateApplicationWrite(rootURL)
        let root = try AgentWorkspaceRoot(url: rootURL)
        try protectedPaths.validateGrantRoot(rootURL, openedRootDescriptor: root.descriptor.value)
        var metadata = stat()
        guard fstat(root.descriptor.value, &metadata) == 0 else { throw NativeAgentDockerActionFailure.unavailable }
        self.root = root
        self.configuration = configuration
        self.protectedPaths = protectedPaths
        self.grantID = grantID
        rootIdentity = try ProjectDescriptorIdentity(metadata: metadata).fileIdentity
        projectLabel = NativeAgentDockerProjectOwnership.token(
            volumeUUID: try? NativeLocalWorkerVolumeIdentity.read(from: root.descriptor.value),
            inode: UInt64(metadata.st_ino), generation: metadata.st_gen, runtimeIdentity: rootIdentity)
    }

    nonisolated static func protectedScope(from protectedPaths: NativeAgentProtectedPaths) -> NativeAgentProtectedPaths {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let accountNamespaces = [".docker", ".ssh", ".codex", ".claude", ".aws", ".kube", ".config/gcloud",
                                 "Library/Containers/com.docker.docker"]
            .map { home.appendingPathComponent($0, isDirectory: true) }
        // Docker can upload an entire build context. A read-only application
        // path therefore belongs in this bridge's grant exclusion set too.
        return NativeAgentProtectedPaths(
            protectedRoots: protectedPaths.protectedRoots + protectedPaths.applicationWriteRoots + accountNamespaces,
            applicationWriteRoots: protectedPaths.applicationWriteRoots,
            installationStagingParents: protectedPaths.installationStagingParents)
    }

    func prepare(command: String, workingDirectory: String = ".", timeoutSeconds: Int = 120,
                 approvalMode: NativeAgentApprovalMode = .askForApproval) async throws -> NativeAgentDockerActionReview? {
        guard let root else { throw NativeAgentDockerActionFailure.inactive }
        guard pending == nil, running == nil else { throw NativeAgentDockerActionFailure.pending }
        let request: NativeAgentDockerAction.Request
        switch NativeAgentDockerAction.parse(command: command) {
        case .success(nil):
            if NativeAgentDockerCommandPolicy.recognizes(command: command) {
                return try await prepareExpanded(command: command, workingDirectory: workingDirectory, timeoutSeconds: timeoutSeconds)
            }
            return nil
        case .success(let value?): request = value
        case .failure:
            return try await prepareExpanded(command: command, workingDirectory: workingDirectory, timeoutSeconds: timeoutSeconds)
        }
        guard (1...120).contains(timeoutSeconds),
              NativeWorkspaceToolLimits.validPath(workingDirectory, allowRoot: true) else {
            throw NativeAgentDockerActionFailure.unsupported
        }
        let contextPath = try Self.resolvePath(request.contextPath, within: workingDirectory)
        let dockerfilePath = try request.dockerfilePath.map { try Self.resolvePath($0, within: workingDirectory) }
        let (directory, chain) = try root.open(path: contextPath, directory: true)
        let buildSnapshot: NativeAgentDockerBuildSnapshot?
        if request.kind == .build {
            let relativeDockerfile = try Self.relativeDockerfile(dockerfilePath, within: contextPath)
            buildSnapshot = try Self.snapshotContext(root: root, path: contextPath,
                                                     dockerfilePath: relativeDockerfile ?? "Dockerfile", snapshotRoot: configuration.snapshotRoot)
            if let buildSnapshot {
                let dockerfile = buildSnapshot.directory.appendingPathComponent(relativeDockerfile ?? "Dockerfile")
                let source = try String(contentsOf: dockerfile, encoding: .utf8).lowercased()
                guard !source.contains("se://"), !source.contains("op://") else {
                    buildSnapshot.discard(); throw NativeAgentDockerActionFailure.unsafeConfiguration
                }
            }
        } else {
            buildSnapshot = nil
        }
        let serviceName = request.kind == .run ? (request.containerName ?? "fusion-" + UUID().uuidString.lowercased()) : nil
        let command: String
        let arguments: [String]
        switch request.kind {
        case .build:
            guard let buildSnapshot else { throw NativeAgentDockerActionFailure.unsafeContext }
            let relative = try Self.relativeDockerfile(dockerfilePath, within: contextPath) ?? "Dockerfile"
            let dockerfile = buildSnapshot.directory.appendingPathComponent(relative).path
            arguments = ["build", "--tag", request.image, "--file", dockerfile, buildSnapshot.directory.path]
            command = displayCommand(arguments)
        case .run:
            guard let host = request.hostPort, let container = request.containerPort, let serviceName else { throw NativeAgentDockerActionFailure.unsupported }
            let publication = (request.hostAddress.map { $0 + ":" } ?? "") + "\(host):\(container)"
            let cancellation = NativeAgentDockerActionCancellation()
            running = cancellation
            defer { if running === cancellation, cancellation.state != .lost { running = nil } }
            let image = try await pinImage(request.image, root: root, directory: directory, chain: chain,
                                           workingDirectory: contextPath, cancellation: cancellation)
            arguments = ["run", "--detach", "--rm", "--name", serviceName, "--label", "com.fusion.project=" + projectLabel,
                         "--pull", "never", "--publish", publication, image]
            command = displayCommand(arguments)
        default: throw NativeAgentDockerActionFailure.unsupported
        }
        let review = NativeAgentDockerActionReview(id: UUID(), kind: request.kind, command: command,
                                                   workingDirectory: contextPath,
                                                   timeoutSeconds: timeoutSeconds, image: request.image,
                                                   hostPort: request.hostPort, containerPort: request.containerPort, hostAddress: request.hostAddress,
                                                   arguments: arguments)
        pending = .init(root: root, directory: directory, chain: chain, review: review,
                        arguments: arguments, serviceName: serviceName, buildSnapshot: buildSnapshot)
        return review
    }

    /// Preflight reads have the same scrubbed transport and cancellation owner as
    /// the final action. They cannot select a context, endpoint, or credentials.
    private func prepareExpanded(command: String, workingDirectory: String,
                                 timeoutSeconds: Int) async throws -> NativeAgentDockerActionReview? {
        guard let root, let request = try NativeAgentDockerCommandPolicy.parse(command: command),
              (1...120).contains(timeoutSeconds),
              NativeWorkspaceToolLimits.validPath(workingDirectory, allowRoot: true) else {
            throw NativeAgentDockerActionFailure.unsupported
        }
        let (directory, chain) = try root.open(path: workingDirectory, directory: true)
        let workingURL = workingDirectory == "." ? root.url : root.url.appendingPathComponent(workingDirectory)
        try NativeAgentDockerCommandPolicy.validate(request: request, projectRoot: root.url,
                                                     workingDirectory: workingURL, protectedPaths: protectedPaths)
        let cancellation = NativeAgentDockerActionCancellation()
        running = cancellation
        defer { if running === cancellation, cancellation.state != .lost { running = nil } }
        var arguments = request.arguments
        var serviceName: String?
        var snapshot: NativeAgentDockerBuildSnapshot?
        var reason: String?
        var composeScope: NativeAgentDockerComposeScope?
        let kind: NativeAgentDockerAction.Kind
        switch request.operation {
        case .readOnly: kind = .readOnly
        case .direct:
            kind = .direct
            if let targetIndex = request.execTargetArgumentIndex {
                let pinned = try await pinContainers(request.containerTargets, root: root, directory: directory,
                    chain: chain, workingDirectory: workingDirectory, cancellation: cancellation, requiresSafeStart: true)
                guard pinned.ids.count == 1, arguments.indices.contains(targetIndex) else {
                    throw NativeAgentDockerActionFailure.unsupported
                }
                arguments[targetIndex] = pinned.ids[0]
            }
            if arguments.first == "run" {
                arguments = try Self.requiringLocalImage(arguments)
                guard let image = arguments.last else { throw NativeAgentDockerActionFailure.unsupported }
                arguments[arguments.count - 1] = try await pinImage(image, root: root, directory: directory, chain: chain,
                    workingDirectory: workingDirectory, cancellation: cancellation)
                let name: String
                if let index = arguments.firstIndex(where: { $0 == "--name" || $0.hasPrefix("--name=") }) {
                    if arguments[index] == "--name" {
                        guard arguments.indices.contains(index + 1) else { throw NativeAgentDockerActionFailure.unsupported }
                        name = arguments[index + 1]
                        arguments.removeSubrange(index...index + 1)
                    } else {
                        name = String(arguments[index].dropFirst(7))
                        arguments.remove(at: index)
                    }
                } else {
                    name = "fusion-" + UUID().uuidString.lowercased()
                }
                serviceName = name
                let insertion = arguments.count - 1
                arguments.insert(contentsOf: ["--name", name, "--label", "com.fusion.project=" + projectLabel], at: insertion)
                if !arguments.contains("--detach"), !arguments.contains("-d") { arguments.insert("--detach", at: 1) }
            }
        case .lifecycle:
            kind = .lifecycle
            // Replace only parsed operand slots, never option values which may
            // coincidentally equal a container name (for example --signal).
            let pinned = try await pinContainers(request.containerTargets, root: root, directory: directory,
                                                 chain: chain, workingDirectory: workingDirectory,
                                                 cancellation: cancellation,
                                                 requiresSafeStart: ["start", "restart"].contains(arguments[0]))
            arguments = try Self.replacingLifecycleOperands(arguments, targets: request.containerTargets, pinned: pinned.ids)
            reason = pinned.allOwned && pinned.loopback ? "Lifecycle change limited to immutable IDs of this project’s Fusion-owned containers." : nil
        case .compose:
            kind = .compose
            guard let compose = request.compose else { throw NativeAgentDockerActionFailure.unsupported }
            let prepared = try await prepareCompose(compose, root: root, directory: directory, chain: chain,
                                                    workingDirectory: workingDirectory, cancellation: cancellation)
            arguments = prepared.arguments; snapshot = prepared.snapshot; composeScope = prepared.scope
            reason = prepared.automatic ? "Frozen image-only Compose configuration in this project’s Fusion namespace." : nil
        }
        guard self.root != nil, !cancellation.isCancelled else {
            snapshot?.discard(); throw NativeAgentDockerActionFailure.inactive
        }
        do {
            try root.validate()
            try root.verify(path: workingDirectory, directory: true, chain: chain)
        } catch { snapshot?.discard(); throw error }
        let review = NativeAgentDockerActionReview(id: UUID(), kind: kind, command: displayCommand(arguments),
            workingDirectory: workingDirectory, timeoutSeconds: timeoutSeconds, image: "",
            hostPort: nil, containerPort: nil, hostAddress: nil, policyAutomaticApprovalReason: reason, arguments: arguments)
        pending = .init(root: root, directory: directory, chain: chain, review: review,
                        arguments: arguments, serviceName: serviceName, buildSnapshot: snapshot, composeScope: composeScope)
        return review
    }

    private static func replacingLifecycleOperands(_ arguments: [String], targets: [String], pinned: [String]) throws -> [String] {
        var result = arguments
        var index = 1
        var operand = 0
        let valueOptions: Set<String> = ["--signal", "-s", "--time", "--timeout", "-t"]
        while index < result.count {
            let value = result[index]
            if value.hasPrefix("-") {
                if valueOptions.contains(value) { index += 2 } else { index += 1 }
            } else {
                guard operand < targets.count, value == targets[operand] else { throw NativeAgentDockerActionFailure.unsupported }
                result[index] = pinned[operand]; operand += 1; index += 1
            }
        }
        guard operand == targets.count else { throw NativeAgentDockerActionFailure.unsupported }
        return result
    }

    private static func requiringLocalImage(_ arguments: [String]) throws -> [String] {
        for (index, argument) in arguments.enumerated() {
            if argument == "--pull" {
                guard arguments.indices.contains(index + 1), arguments[index + 1] == "never" else {
                    throw NativeAgentDockerActionFailure.unsafeConfiguration
                }
            } else if argument.hasPrefix("--pull="), argument != "--pull=never" {
                throw NativeAgentDockerActionFailure.unsafeConfiguration
            }
            if argument == "--platform" || argument.hasPrefix("--platform=") {
                throw NativeAgentDockerActionFailure.unsafeConfiguration
            }
        }
        if arguments.contains("--pull") || arguments.contains("--pull=never") { return arguments }
        var result = arguments
        result.insert(contentsOf: ["--pull", "never"], at: 1)
        return result
    }

    private func pinImage(_ image: String, root: AgentWorkspaceRoot, directory: AgentWorkspaceDescriptor,
                          chain: [AgentWorkspaceMetadata], workingDirectory: String,
                          cancellation: NativeAgentDockerActionCancellation) async throws -> String {
        let format = #"{"id":{{json .Id}},"unsafeEnvironment":"# + NativeAgentDockerEnvironmentProjection.unsafe + "}"
        let output = try await probe(arguments: ["image", "inspect", "--format", format, image], root: root,
            directory: directory, chain: chain, workingDirectory: workingDirectory, cancellation: cancellation)
        guard let object = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any],
              let id = object["id"] as? String, id.hasPrefix("sha256:"), id.utf8.count == 71,
              id.dropFirst(7).utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              object["unsafeEnvironment"] as? Bool == false else { throw NativeAgentDockerActionFailure.unsafeConfiguration }
        return id
    }

    private static let containerIdentityFields =
        #""id":{{json .Id}},"owner":{{if .Config.Labels}}{{json (index .Config.Labels "com.fusion.project")}}{{else}}null{{end}}"#

    private static let containerSafetyFields: String = {
        let fields = [
            ("mountCount", ".Mounts"), ("bindCount", ".HostConfig.Binds"),
            ("volumesFromCount", ".HostConfig.VolumesFrom"), ("deviceCount", ".HostConfig.Devices"),
            ("deviceRequestCount", ".HostConfig.DeviceRequests"), ("capAddCount", ".HostConfig.CapAdd"),
            ("securityOptCount", ".HostConfig.SecurityOpt"),
        ]
        // The Docker formatter exposes absent optional arrays as nil. Treat
        // them as zero without invoking len on a nil template value.
        let counts = fields.map { key, field in
            #""\#(key)":{{if \#(field)}}{{len \#(field)}}{{else}}0{{end}}"#
        }
        let modeFields =
            #""privileged":{{json .HostConfig.Privileged}},"pidMode":{{json .HostConfig.PidMode}},"networkMode":{{json .HostConfig.NetworkMode}},"ipcMode":{{json .HostConfig.IpcMode}},"usernsMode":{{json .HostConfig.UsernsMode}},"bindings":{{json .HostConfig.PortBindings}}"#
        let environment = #""unsafeEnvironment":"# + NativeAgentDockerEnvironmentProjection.unsafe
        return ([modeFields] + counts + [environment]).joined(separator: ",")
    }()

    private func pinContainers(_ targets: [String], root: AgentWorkspaceRoot, directory: AgentWorkspaceDescriptor,
                               chain: [AgentWorkspaceMetadata], workingDirectory: String,
                               cancellation: NativeAgentDockerActionCancellation, requiresSafeStart: Bool = false,
                               allowedNetworks: Set<String> = [], requiresOwnership: Bool = false) async throws -> (ids: [String], loopback: Bool, allOwned: Bool) {
        // Deliberately request only identity and ownership, never full inspect
        // output containing environment, mounts, or unrelated account metadata.
        let safety = requiresSafeStart ? "," + Self.containerSafetyFields : ""
        let format = "{" + Self.containerIdentityFields + safety + "}"
        var pinned: [String] = []
        var loopback = true
        var allOwned = true
        for target in targets {
            let output = try await probe(arguments: ["container", "inspect", "--format", format, target],
                                         root: root, directory: directory, chain: chain,
                                         workingDirectory: workingDirectory, cancellation: cancellation)
            guard let object = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any],
                  let id = object["id"] as? String, id.utf8.count == 64,
                  id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw NativeAgentDockerActionFailure.unownedContainer
            }
            let owned = object["owner"] as? String == projectLabel
            guard !requiresOwnership || owned else { throw NativeAgentDockerActionFailure.unownedContainer }
            allOwned = allOwned && owned
            if requiresSafeStart {
                guard object["unsafeEnvironment"] as? Bool == false,
                      object["privileged"] as? Bool == false,
                      ["", "private"].contains(object["pidMode"] as? String ?? "invalid"),
                      Set(["", "default", "bridge", "none"]).union(allowedNetworks).contains(object["networkMode"] as? String ?? "invalid"),
                      ["", "private", "shareable", "none"].contains(object["ipcMode"] as? String ?? "invalid"),
                      ["", "private"].contains(object["usernsMode"] as? String ?? "invalid"),
                      ["mountCount", "bindCount", "volumesFromCount", "deviceCount", "deviceRequestCount", "capAddCount", "securityOptCount"]
                        .allSatisfy({ object[$0] as? Int == 0 }) else { throw NativeAgentDockerActionFailure.unsafeConfiguration }
                if let bindings = object["bindings"] as? [String: [[String: String]]] {
                    if bindings.values.flatMap({ $0 }).contains(where: { $0["HostIp"] != "127.0.0.1" }) { loopback = false }
                } else if !(object["bindings"] is NSNull) { throw NativeAgentDockerActionFailure.unsafeConfiguration }
            }
            pinned.append(id)
        }
        return (pinned, loopback, allOwned)
    }

    private func probe(arguments: [String], root: AgentWorkspaceRoot, directory: AgentWorkspaceDescriptor,
                       chain: [AgentWorkspaceMetadata], workingDirectory: String,
                       cancellation: NativeAgentDockerActionCancellation,
                       normalization: Bool = false) async throws -> String {
        let review = NativeAgentDockerActionReview(id: UUID(), kind: .readOnly, command: displayCommand(arguments),
            workingDirectory: workingDirectory, timeoutSeconds: 5, image: "", hostPort: nil, containerPort: nil,
            hostAddress: nil, arguments: arguments)
        let prepared = NativeAgentPreparedDockerAction(root: root, directory: directory, chain: chain,
            review: review, arguments: arguments, serviceName: nil, buildSnapshot: nil,
            normalizationProtectedPaths: normalization ? protectedPaths.sandboxDeniedPaths : nil)
        let fence = try NativeWorkspacePublicationFence(grantID: grantID)
        let receipt = await NativeAgentDockerActionWorker.run(prepared: prepared, grantID: grantID,
            configuration: configuration, authorization: fence, cancellation: cancellation, onOutput: { _ in })
        if receipt.cleanupIncomplete { cancellation.markSettled(false) }
        guard self.root != nil, !cancellation.isCancelled else { throw NativeAgentDockerActionFailure.inactive }
        guard receipt.result.success else { throw NativeAgentDockerActionFailure.unsafeConfiguration }
        return receipt.output
    }

    private func prepareCompose(_ compose: NativeAgentDockerCommandPolicy.ComposeRequest,
                                root: AgentWorkspaceRoot, directory: AgentWorkspaceDescriptor,
                                chain: [AgentWorkspaceMetadata], workingDirectory: String,
                                cancellation: NativeAgentDockerActionCancellation) async throws
        -> (arguments: [String], snapshot: NativeAgentDockerBuildSnapshot, automatic: Bool, scope: NativeAgentDockerComposeScope?) {
        let workingURL = workingDirectory == "." ? root.url : root.url.appendingPathComponent(workingDirectory)
        let namespace = "fusion-" + projectLabel
        var files = compose.filePaths
        if files.isEmpty {
            let entries = try root.entries(path: workingDirectory)
            guard let name = ["compose.yaml", "compose.yml", "docker-compose.yaml", "docker-compose.yml"]
                .first(where: { candidate in entries.contains { $0.name == candidate && $0.kind == "file" } }) else {
                throw NativeAgentDockerActionFailure.unsafeContext
            }
            files = [name]
        }
        var normalizedArguments = ["compose", "--project-name", namespace, "--project-directory", workingURL.path,
                                   "--env-file", "/dev/null"]
        var sourceChains: [(String, [AgentWorkspaceMetadata])] = []
        for file in files {
            let path = try Self.resolvePath(file, within: workingDirectory)
            let (descriptor, metadata) = try root.open(path: path, directory: false)
            let identity = try descriptor.metadata()
            guard identity.kind == "file", identity.links == 1, identity.size <= 1_048_576 else {
                throw NativeAgentDockerActionFailure.unsafeContext
            }
            try protectedPaths.validateUnprotectedPath(root.url.appendingPathComponent(path), openedDescriptor: descriptor.value)
            sourceChains.append((path, metadata))
            normalizedArguments += ["--file", root.url.appendingPathComponent(path).path]
        }
        normalizedArguments += ["config", "--format", "json", "--no-env-resolution"]
        let output = try await probe(arguments: normalizedArguments, root: root, directory: directory, chain: chain,
                                     workingDirectory: workingDirectory, cancellation: cancellation, normalization: true)
        for (path, metadata) in sourceChains { try root.verify(path: path, directory: false, chain: metadata) }
        let validation = try NativeAgentDockerCommandPolicy.validateComposeConfiguration(Data(output.utf8),
            projectRoot: root.url, workingDirectory: workingURL, protectedPaths: protectedPaths)
        guard var document = try JSONSerialization.jsonObject(with: validation.data) as? [String: Any],
              var services = document["services"] as? [String: [String: Any]] else {
            throw NativeAgentDockerActionFailure.unsafeConfiguration
        }
        guard compose.serviceTargets.allSatisfy({ services[$0] != nil }) else { throw NativeAgentDockerActionFailure.unsupported }
        document["name"] = namespace
        var images: [String: String] = [:]
        for name in services.keys.sorted() {
            if compose.action == "up" {
                guard let image = services[name]?["image"] as? String else { throw NativeAgentDockerActionFailure.unsafeConfiguration }
                let pinned: String
                if let cached = images[image] { pinned = cached } else {
                    pinned = try await pinImage(image, root: root, directory: directory, chain: chain,
                        workingDirectory: workingDirectory, cancellation: cancellation)
                    images[image] = pinned
                }
                services[name]?["image"] = pinned
                services[name]?["pull_policy"] = "never"
            }
            var labels = services[name]?["labels"] as? [String: Any] ?? [:]
            labels["com.fusion.project"] = projectLabel
            services[name]?["labels"] = labels
        }
        document["services"] = services
        if var networks = document["networks"] as? [String: [String: Any]] {
            for name in networks.keys {
                networks[name]?["name"] = namespace + "_" + name
                networks[name]?["labels"] = ["com.fusion.project": projectLabel]
            }
            document["networks"] = networks
        }
        let scope: NativeAgentDockerComposeScope?
        if ["up", "down"].contains(compose.action) {
            scope = try await inspectComposeScope(namespace: namespace, root: root, directory: directory,
                chain: chain, workingDirectory: workingDirectory, cancellation: cancellation, requiresSafeStart: compose.action == "up")
        } else { scope = nil }
        // Never ask Compose to read the source again after review. Only this
        // validated, labeled, immutable app-owned JSON reaches the daemon.
        let stage = try Self.makeSnapshotDirectory(root: configuration.snapshotRoot)
        do {
            let frozen = stage.appendingPathComponent("compose.json")
            try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys]).write(to: frozen, options: .withoutOverwriting)
            let snapshot = try NativeAgentDockerBuildSnapshot(directory: stage)
            let actionArguments = compose.action == "up" ? try Self.requiringLocalImage(compose.arguments) : compose.arguments
            let arguments = ["compose", "--project-name", namespace, "--project-directory", stage.path,
                             "--env-file", "/dev/null", "--file", frozen.path] + actionArguments
            return (arguments, snapshot, (validation.automaticallyApprovable && (scope?.loopback ?? true)) || ["ps", "logs"].contains(compose.action), scope)
        } catch { try? FileManager.default.removeItem(at: stage); throw error }
    }

    private func inspectComposeScope(namespace: String, root: AgentWorkspaceRoot,
                                     directory: AgentWorkspaceDescriptor, chain: [AgentWorkspaceMetadata],
                                     workingDirectory: String, cancellation: NativeAgentDockerActionCancellation,
                                     requiresSafeStart: Bool = false) async throws -> NativeAgentDockerComposeScope {
        let output = try await probe(arguments: ["ps", "--all", "--no-trunc", "--filter",
            "label=com.docker.compose.project=" + namespace, "--format", "{{.ID}}"], root: root,
            directory: directory, chain: chain, workingDirectory: workingDirectory, cancellation: cancellation)
        let ids = try Self.canonicalIDs(output)
        let networks = try await probe(arguments: ["network", "ls", "--no-trunc", "--filter", "name=^" + namespace + "_",
            "--format", "{{.ID}}"], root: root, directory: directory, chain: chain,
            workingDirectory: workingDirectory, cancellation: cancellation)
        let networkIDs = try Self.canonicalIDs(networks)
        let format = #"{"id":{{json .Id}},"owner":{{json (index .Labels "com.fusion.project")}},"name":{{json .Name}},"driver":{{json .Driver}},"optionCount":{{len .Options}}}"#
        var networkNames: Set<String> = []
        for id in networkIDs {
            let output = try await probe(arguments: ["network", "inspect", "--format", format, id], root: root,
                directory: directory, chain: chain, workingDirectory: workingDirectory, cancellation: cancellation)
            guard let metadata = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any],
                  metadata["id"] as? String == id, metadata["owner"] as? String == projectLabel,
                  let name = metadata["name"] as? String, name.hasPrefix(namespace + "_"),
                  metadata["driver"] as? String == "bridge", metadata["optionCount"] as? Int == 0 else {
                throw NativeAgentDockerActionFailure.unsafeConfiguration
            }
            networkNames.insert(name)
        }
        let pinned = try await pinContainers(ids, root: root, directory: directory, chain: chain,
            workingDirectory: workingDirectory, cancellation: cancellation, requiresSafeStart: requiresSafeStart,
            allowedNetworks: networkNames, requiresOwnership: true)
        return .init(namespace: namespace, containerIDs: pinned.ids.sorted(), networkIDs: networkIDs.sorted(), loopback: pinned.loopback)
    }

    private static func canonicalIDs(_ output: String) throws -> [String] {
        let ids = output.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard ids.count <= 64, Set(ids).count == ids.count, ids.allSatisfy({ id in
            id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }) else { throw NativeAgentDockerActionFailure.unsafeConfiguration }
        return ids
    }

    func cancelPending(reviewID: UUID) {
        guard let prepared = pending, prepared.review.id == reviewID else { return }
        pending = nil; prepared.discard()
    }
    func revoke() {
        let prepared = pending; pending = nil; root = nil; running?.cancel(); prepared?.discard()
    }

    func execute(reviewID: UUID, authorization: NativeWorkspacePublicationFence,
                 onOutput: @escaping @Sendable (String) -> Void = { _ in }) async -> NativeWorkspaceToolResult {
        await executeWithSettlement(reviewID: reviewID, authorization: authorization, onOutput: onOutput).result
    }

    /// Returns the external Docker receipt together with an opaque native
    /// client-settlement handle. The daemon/container effect remains only in
    /// the receipt; it must never be treated as client-process cleanup proof.
    func executeWithSettlement(reviewID: UUID, authorization: NativeWorkspacePublicationFence,
                               onOutput: @escaping @Sendable (String) -> Void = { _ in }) async -> NativeAgentDockerActionExecutionOutcome {
        guard running == nil, let prepared = pending, prepared.review.id == reviewID else {
            let refused = NativeAgentDockerActionCancellation()
            refused.markSettled(true)
            return .init(
                result: NativeAgentDockerActionReceipt.notLaunched("The approved Docker action is no longer active.").result,
                settlement: .init(operation: refused)
            )
        }
        pending = nil
        let cancellation = NativeAgentDockerActionCancellation()
        running = cancellation
        defer { if running === cancellation { running = nil } }
        if let scope = prepared.composeScope {
            do {
                guard authorization.authorize(grantID: grantID) else { throw NativeAgentDockerActionFailure.inactive }
                let current = try await inspectComposeScope(namespace: scope.namespace, root: prepared.root,
                    directory: prepared.directory, chain: prepared.chain, workingDirectory: prepared.review.workingDirectory,
                    cancellation: cancellation, requiresSafeStart: prepared.arguments.contains("up"))
                guard current == scope else { throw NativeAgentDockerActionFailure.unsafeConfiguration }
            } catch {
                let settled = cancellation.state != .lost
                cancellation.markSettled(settled)
                if settled { prepared.discard() } else { cancellation.retainUnsettledSnapshot(prepared.buildSnapshot) }
                return .init(result: NativeAgentDockerActionReceipt.notLaunched("Docker project resources changed or could not be verified after review.").result,
                             settlement: .init(operation: cancellation))
            }
        }
        let receipt = await NativeAgentDockerActionWorker.run(prepared: prepared, grantID: grantID, configuration: configuration,
                                                              authorization: authorization, cancellation: cancellation,
                                                              onOutput: onOutput)
        // The worker has finished handling the Docker client. Confirmation is
        // based only on its native cleanup proof, never the JSON receipt or the
        // daemon/container effect reported to the model.
        cancellation.markSettled(!receipt.cleanupIncomplete)
        if cancellation.state == .confirmed {
            prepared.discard()
        } else {
            // A client that could still be reading the build context keeps the
            // exact snapshot and cancellation handle quarantined. Removing it
            // would turn unknown process ownership into a destructive guess.
            cancellation.retainUnsettledSnapshot(prepared.buildSnapshot)
        }
        return .init(result: receipt.result, settlement: .init(operation: cancellation))
    }

    private static func relativeDockerfile(_ dockerfile: String?, within context: String) throws -> String? {
        guard let dockerfile else { return nil }
        if context == "." { return dockerfile }
        let prefix = context + "/"
        guard dockerfile.hasPrefix(prefix) else { throw NativeAgentDockerActionFailure.unsafeContext }
        let relative = String(dockerfile.dropFirst(prefix.count))
        guard NativeWorkspaceToolLimits.validPath(relative) else { throw NativeAgentDockerActionFailure.unsafeContext }
        return relative
    }

    private static func resolvePath(_ path: String, within workingDirectory: String) throws -> String {
        guard NativeWorkspaceToolLimits.validPath(path, allowRoot: true) else {
            throw NativeAgentDockerActionFailure.unsupported
        }
        if path == "." { return workingDirectory }
        return workingDirectory == "." ? path : workingDirectory + "/" + path
    }

    private func displayCommand(_ arguments: [String]) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._/:=@%+,")
        return ([configuration.executablePath] + arguments).map { argument in
            guard !argument.isEmpty, argument.unicodeScalars.allSatisfy({ safe.contains($0) }) else {
                return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
            }
            return argument
        }.joined(separator: " ")
    }

    private static func snapshotContext(root: AgentWorkspaceRoot, path: String,
                                        dockerfilePath: String, snapshotRoot: URL?) throws -> NativeAgentDockerBuildSnapshot {
        let filePath = path == "." ? dockerfilePath : path + "/" + dockerfilePath
        let (dockerfile, fileChain) = try root.open(path: filePath, directory: false)
        guard try dockerfile.metadata().kind == "file" else { throw NativeAgentDockerActionFailure.unsafeContext }
        try root.verify(path: filePath, directory: false, chain: fileChain)
        let stage = try makeSnapshotDirectory(root: snapshotRoot)
        do {
            let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
            var copiedBytes = 0
            try copyContext(root: root, sourcePath: path, destination: stage,
                            deadline: deadline, copiedBytes: &copiedBytes)
            try root.verify(path: filePath, directory: false, chain: fileChain)
            return try NativeAgentDockerBuildSnapshot(directory: stage)
        } catch {
            try? FileManager.default.removeItem(at: stage)
            throw error
        }
    }

    private static func makeSnapshotDirectory(root: URL?) throws -> URL {
        let manager = FileManager.default
        let base = try root ?? manager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                   appropriateFor: nil, create: true)
            .appendingPathComponent("Fusion", isDirectory: true)
            .appendingPathComponent("DockerBuildContexts", isDirectory: true)
        try manager.createDirectory(at: base, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        guard Darwin.chmod(base.path, 0o700) == 0 else { throw NativeAgentDockerActionFailure.unsafeContext }
        let stage = base.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        try manager.createDirectory(at: stage, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        return stage
    }

    private static func copyContext(root: AgentWorkspaceRoot, sourcePath: String, destination: URL,
                                    deadline: UInt64, copiedBytes: inout Int) throws {
        let (sourceDirectory, _) = try root.open(path: sourcePath, directory: true)
        let sourceMetadata = try sourceDirectory.metadata()
        guard sourceMetadata.kind == "directory" else { throw NativeAgentDockerActionFailure.unsafeContext }
        var stack = [(sourcePath, 0)]
        var finalDirectoryModes = [(destination, sourceMetadata.mode & 0o777)]
        var count = 0
        while let (current, depth) = stack.popLast() {
            try Task.checkCancellation()
            guard DispatchTime.now().uptimeNanoseconds < deadline else { throw NativeAgentDockerActionFailure.unsafeContext }
            guard depth <= 64 else { throw NativeAgentDockerActionFailure.unsafeContext }
            let entries = try root.entries(path: current)
            count += entries.count
            guard count <= 50_000 else { throw NativeAgentDockerActionFailure.unsafeContext }
            for entry in entries {
                try Task.checkCancellation()
                guard DispatchTime.now().uptimeNanoseconds < deadline else { throw NativeAgentDockerActionFailure.unsafeContext }
                let relative = sourcePath == "."
                    ? entry.path
                    : String(entry.path.dropFirst(sourcePath.count + 1))
                let destinationURL = destination.appendingPathComponent(relative, isDirectory: entry.kind == "directory")
                switch entry.kind {
                case "directory":
                    let (sourceDirectory, _) = try root.open(path: entry.path, directory: true)
                    let metadata = try sourceDirectory.metadata()
                    guard metadata.kind == "directory" else { throw NativeAgentDockerActionFailure.unsafeContext }
                    try FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: false,
                                                            attributes: [.posixPermissions: 0o700])
                    finalDirectoryModes.append((destinationURL, metadata.mode & 0o777))
                    stack.append((entry.path, depth + 1))
                case "file":
                    try copyFile(root: root, sourcePath: entry.path, destination: destinationURL,
                                 deadline: deadline, copiedBytes: &copiedBytes)
                default: throw NativeAgentDockerActionFailure.unsafeContext
                }
            }
        }
        for (directory, mode) in finalDirectoryModes.reversed() {
            guard Darwin.chmod(directory.path, mode) == 0 else { throw NativeAgentDockerActionFailure.unsafeContext }
        }
    }

    private static func copyFile(root: AgentWorkspaceRoot, sourcePath: String, destination: URL,
                                 deadline: UInt64, copiedBytes: inout Int) throws {
        let (source, chain) = try root.open(path: sourcePath, directory: false)
        let before = try source.metadata()
        guard before.kind == "file", before.links == 1, before.size >= 0,
              before.size <= 128 * 1024 * 1024 - copiedBytes else {
            throw NativeAgentDockerActionFailure.unsafeContext
        }
        let destinationDescriptor = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                                                 before.mode & 0o777)
        guard destinationDescriptor >= 0 else { throw NativeAgentDockerActionFailure.unsafeContext }
        defer { Darwin.close(destinationDescriptor) }
        guard Darwin.fchmod(destinationDescriptor, before.mode & 0o777) == 0 else {
            throw NativeAgentDockerActionFailure.unsafeContext
        }
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var remaining = before.size
        while true {
            try Task.checkCancellation()
            guard DispatchTime.now().uptimeNanoseconds < deadline else { throw NativeAgentDockerActionFailure.unsafeContext }
            let count = Darwin.read(source.value, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw NativeAgentDockerActionFailure.unsafeContext
            }
            if count == 0 { break }
            remaining -= off_t(count)
            var offset = 0
            while offset < count {
                let written = buffer.withUnsafeBytes { bytes in
                    Darwin.write(destinationDescriptor, bytes.baseAddress!.advanced(by: offset), count - offset)
                }
                if written < 0 {
                    if errno == EINTR { continue }
                    throw NativeAgentDockerActionFailure.unsafeContext
                }
                guard written > 0 else { throw NativeAgentDockerActionFailure.unsafeContext }
                offset += written
            }
        }
        guard remaining == 0, try source.metadata() == before else { throw AgentWorkspaceFailure.changed }
        try root.verify(path: sourcePath, directory: false, chain: chain)
        copiedBytes += Int(before.size)
    }
}

struct NativeAgentDockerActionReceipt: Encodable, Sendable {
    let status: String
    let output: String
    let exitCode: Int?
    let terminationSignal: Int?
    let truncated: Bool
    let timedOut: Bool
    let cancelled: Bool
    let launched: Bool
    let cleanupIncomplete: Bool
    let workspaceChanged: Bool
    let message: String
    let executionKind = "externalDocker"
    let externalEffect: String
    let resourceName: String?
    let capabilityLimits: [String]?

    static func notLaunched(_ message: String) -> Self {
        .init(status: "notLaunched", output: "", exitCode: nil, terminationSignal: nil,
              truncated: false, timedOut: false, cancelled: false, launched: false,
              cleanupIncomplete: false, workspaceChanged: false, message: message + " No external action was launched.",
              externalEffect: "absent", resourceName: nil, capabilityLimits: nil)
    }

    var result: NativeWorkspaceToolResult {
        let success = status == "completed" && exitCode == 0 && !truncated && !timedOut && !cancelled
            && !cleanupIncomplete && !workspaceChanged
        guard let data = try? JSONEncoder().encode(self), let output = String(data: data, encoding: .utf8) else {
            return .init(success: false, output: "The Docker receipt could not be encoded; inspect Docker Desktop before retrying.")
        }
        return .init(success: success, output: output)
    }
}

struct NativeAgentDockerActionExecutionOutcome: Sendable {
    let result: NativeWorkspaceToolResult
    let settlement: NativeAgentCommandProcessSettlement
}

private final class NativeAgentDockerProcessLifetime: @unchecked Sendable {
    let prepared: NativeAgentPreparedDockerAction
    let home: URL
    init(prepared: NativeAgentPreparedDockerAction, home: URL) { self.prepared = prepared; self.home = home }
    deinit { try? FileManager.default.removeItem(at: home) }
}

private enum NativeAgentDockerActionWorker {
    private static let outputLimit = 65_536

    static func run(prepared: NativeAgentPreparedDockerAction, grantID: String,
                    configuration: NativeAgentDockerExecutionConfiguration,
                    authorization: NativeWorkspacePublicationFence,
                    cancellation: NativeAgentDockerActionCancellation,
                    onOutput: @escaping @Sendable (String) -> Void) async -> NativeAgentDockerActionReceipt {
        await withTaskCancellationHandler(operation: {
            await launch(prepared: prepared, grantID: grantID, configuration: configuration,
                         authorization: authorization, cancellation: cancellation, onOutput: onOutput)
        }, onCancel: { cancellation.cancel() })
    }

    private static func launch(prepared: NativeAgentPreparedDockerAction, grantID: String,
                               configuration: NativeAgentDockerExecutionConfiguration,
                               authorization: NativeWorkspacePublicationFence,
                               cancellation: NativeAgentDockerActionCancellation,
                               onOutput: @escaping @Sendable (String) -> Void) async -> NativeAgentDockerActionReceipt {
        guard !cancellation.isCancelled, authorization.authorize(grantID: grantID) else {
            return .notLaunched("Docker access was cancelled or revoked.")
        }
        guard FileManager.default.isExecutableFile(atPath: configuration.executablePath) else {
            return .notLaunched("Docker Desktop's CLI is unavailable.")
        }
        do { try prepared.validate() } catch { return .notLaunched("The project changed before Docker could start.") }
        let cliHome = FileManager.default.temporaryDirectory.appendingPathComponent("FusionDockerCLI-" + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: cliHome, withIntermediateDirectories: false,
                                                     attributes: [.posixPermissions: 0o700])
            try NativeAgentDockerExecutable.prepareConfiguration(home: cliHome, configuration: configuration,
                                                                  needsCompose: prepared.arguments.first == "compose")
        } catch {
            try? FileManager.default.removeItem(at: cliHome)
            return .notLaunched("A verified credential-free Docker client environment could not be created.")
        }
        // The existing original-child supervisor owns the process group and all
        // pipe lifetimes. It retains this exact context if cleanup is unknown.
        let lifetime = NativeAgentDockerProcessLifetime(prepared: prepared, home: cliHome)
        let admission = NativeOwnedReadProcess.Admission(deadline: .now + .seconds(prepared.review.timeoutSeconds))
        guard cancellation.install(admission) else { return .notLaunched("Docker access was cancelled before launch.") }
        var executable = URL(fileURLWithPath: configuration.executablePath)
        var arguments = prepared.arguments
        if let deniedPaths = prepared.normalizationProtectedPaths {
            executable = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            do {
                arguments = try NativeAgentDockerNormalizationSandbox.arguments(executablePath: configuration.executablePath,
                    workspace: prepared.root.url, scratch: cliHome, deniedPaths: deniedPaths, dockerArguments: prepared.arguments)
            } catch { return .notLaunched("The offline Compose normalization sandbox could not be prepared.") }
        }
        var environment = ["PATH": "/usr/bin:/bin", "HOME": cliHome.path, "DOCKER_CONFIG": cliHome.path,
                           "DOCKER_HOST": "unix://" + configuration.daemonSocketPath, "LANG": "C", "LC_ALL": "C",
                           "DOCKER_CLI_HINTS": "false", "COMPOSE_DISABLE_ENV_FILE": "1"]
        if prepared.review.kind == .build { environment["DOCKER_BUILDKIT"] = "0" }
        let collector = NativeAgentDockerOutputCollector(limit: outputLimit)
        let process: NativeOwnedReadProcess
        do {
            process = try authorization.performAuthorized(grantID: grantID) {
                guard !cancellation.isCancelled else { throw NativeRuntimeError.cancelled }
                return try NativeOwnedReadProcess.launch(executable: executable, arguments: arguments,
                    cwdDescriptor: prepared.directory.value, environment: environment, lifetime: lifetime,
                    admission: admission, limits: .init(stdoutBytes: outputLimit, stderrBytes: 32_768),
                    onOutput: { _, data in
                        let chunk = collector.append(data)
                        if !chunk.isEmpty { onOutput(chunk) }
                    })
            }
            cancellation.install(process)
        } catch {
            cancellation.clearAdmission(admission)
            return .notLaunched(cancellation.isCancelled || !authorization.authorize(grantID: grantID)
                                ? "Docker access was cancelled or revoked."
                                : "Docker Desktop could not start the requested action.")
        }
        var changed = false
        while true {
            if cancellation.isCancelled || !authorization.authorize(grantID: grantID) { process.cancel() }
            do { try prepared.validate() } catch { changed = true; process.cancel() }
            let snapshot = process.snapshot
            if [.settled, .incomplete, .ownershipUnknown].contains(snapshot.cleanup) { break }
            // Cancellation still waits on the existing supervisor. It must not
            // throw out of this loop and discard a live original child.
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(25)) { continuation.resume() }
            }
        }
        let capture: NativeOwnedReadProcess.Capture
        let cleanupIncomplete: Bool
        switch await process.result() {
        case .settled(let value):
            capture = value
            cleanupIncomplete = value.snapshot.process != .confirmed || !value.snapshot.readersClosed
        case .incomplete(let value): capture = value; cleanupIncomplete = true
        }
        if !cleanupIncomplete { cancellation.clear(process) }
        let timedOut = capture.snapshot.termination == .timedOut
        let cancelled = cancellation.isCancelled || !authorization.authorize(grantID: grantID)
        let truncated: Bool
        switch capture.snapshot.termination {
        case .outputLimit: truncated = true
        default: truncated = collector.truncated
        }
        let readFailed: Bool
        switch capture.snapshot.termination {
        case .readFailed, .ownershipUnknown: readFailed = true
        default: readFailed = false
        }
        let clientSucceeded = capture.snapshot.termination == .exited && capture.exitCode == 0
            && !timedOut && !cancelled && !cleanupIncomplete && !changed && !readFailed
        let effect: String
        switch prepared.review.kind {
        case .build: effect = clientSucceeded ? "absent" : "unknown"
        case .run: effect = clientSucceeded ? "present" : "unknown"
        case .readOnly: effect = "absent"
        case .direct: effect = clientSucceeded && prepared.serviceName != nil ? "present" : "unknown"
        case .lifecycle, .compose: effect = "unknown"
        }
        let message: String
        if effect == "present" {
            message = "Docker started a Fusion-managed container. It remains an external service; inspect or stop it with Docker before reusing its port."
        } else if clientSucceeded {
            switch prepared.review.kind {
            case .build: message = "Docker build client completed successfully; the image remains managed by Docker."
            case .readOnly: message = "Read-only Docker query completed successfully."
            case .lifecycle: message = "Docker lifecycle command completed successfully for the reviewed container IDs. Container state remains managed by Docker."
            case .compose: message = "Docker Compose command completed successfully in the pinned Fusion namespace. Containers may remain running."
            case .direct, .run: message = "Docker command completed successfully. Its images, containers, or remote effects remain external to Fusion."
            }
        } else {
            message = "Docker may have accepted the external action before the client ended. Cancellation stops only Fusion’s owned CLI process group; containers may remain running. Inspect Docker Desktop before retrying."
        }
        let status = cleanupIncomplete ? "cleanupIncomplete" : (changed ? "workspaceChanged" :
            (cancelled ? "cancelled" : (timedOut ? "timedOut" : (truncated ? "outputLimit" : (readFailed ? "supervisionFailed" : "completed")))))
        return .init(status: status, output: collector.text,
                     exitCode: cleanupIncomplete ? nil : capture.exitCode.map(Int.init), terminationSignal: nil,
                     truncated: truncated, timedOut: timedOut, cancelled: cancelled, launched: true,
                     cleanupIncomplete: cleanupIncomplete, workspaceChanged: changed,
                     message: message,
                     externalEffect: effect, resourceName: effect == "present" ? prepared.serviceName : nil,
                     capabilityLimits: nil)
    }
}

final class NativeAgentDockerActionCancellation: @unchecked Sendable, NativeAgentCommandSettlementOperation {
    private let lock = NSLock()
    private var process: NativeOwnedReadProcess?
    private var admission: NativeOwnedReadProcess.Admission?
    private var cancelled = false
    private var settlement: Bool?
    private var waiters: [CheckedContinuation<Bool, Never>] = []
    private var retainedSnapshot: NativeAgentDockerBuildSnapshot?

    var isCancelled: Bool { lock.withLock { cancelled } }
    var state: NativeAgentCommandSettlementState {
        lock.withLock { settlement.map { $0 ? .confirmed : .lost } ?? .pending }
    }

    func install(_ admission: NativeOwnedReadProcess.Admission) -> Bool {
        lock.withLock {
            guard !cancelled else { admission.cancel(); return false }
            self.admission = admission
            return true
        }
    }

    func install(_ process: NativeOwnedReadProcess) {
        let mustCancel = lock.withLock { self.process = process; return cancelled }
        if mustCancel { process.cancel() }
    }

    func clearAdmission(_ admission: NativeOwnedReadProcess.Admission) {
        lock.withLock { if self.admission === admission { self.admission = nil } }
    }

    func clear(_ process: NativeOwnedReadProcess) {
        lock.withLock {
            if self.process === process { self.process = nil; admission = nil }
        }
    }

    func cancel() {
        let operation = lock.withLock {
            cancelled = true
            return (process, admission)
        }
        operation.1?.cancel()
        operation.0?.cancel()
    }

    /// Publish only the final observation made by the native Docker worker.
    /// A false observation intentionally retains the original snapshot and
    /// process handle, so a receipt cannot silently upgrade it later.
    func markSettled(_ confirmed: Bool) {
        let pending: [CheckedContinuation<Bool, Never>] = lock.withLock {
            guard settlement == nil else { return [] }
            settlement = confirmed
            let values = waiters; waiters = []
            if confirmed { retainedSnapshot = nil }
            return values
        }
        pending.forEach { $0.resume(returning: confirmed) }
    }

    func waitForSettlement() async -> Bool {
        await withCheckedContinuation { continuation in
            let value: Bool? = lock.withLock {
                if let settlement { return settlement }
                waiters.append(continuation)
                return nil
            }
            if let value { continuation.resume(returning: value) }
        }
    }

    func retainUnsettledSnapshot(_ value: NativeAgentDockerBuildSnapshot?) {
        lock.withLock {
            guard settlement == false else { return }
            retainedSnapshot = value
        }
    }
}

private final class NativeAgentDockerOutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var data = Data()
    private var didTruncate = false

    init(limit: Int) { self.limit = limit }

    func append(_ next: Data) -> String {
        lock.withLock {
            let remaining = max(0, limit - data.count)
            let accepted = next.prefix(remaining)
            data.append(accepted)
            if next.count > remaining { didTruncate = true }
            return String(decoding: accepted, as: UTF8.self)
        }
    }

    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
    var truncated: Bool { lock.withLock { didTruncate } }
}
