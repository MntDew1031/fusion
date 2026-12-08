import Darwin
import Foundation

struct NativeContainerLaunch: Sendable {
    let executable: URL
    let arguments: [String]
    let environment: [String: String]
    let lifetime: NativeContainerLaunchLifetime
    let architecture: NativeSSHHelperArchitecture?
    let verifyAfterHello: (@Sendable (ContinuousClock.Instant) async throws -> Void)?
}

final class NativeContainerLaunchLifetime: @unchecked Sendable {
    let home: NativeTerminalHome
    init(home: NativeTerminalHome) { self.home = home }
    deinit { _ = home.removeIfEmptyAfterSettlement() }
}

struct NativeContainerTransport: Sendable {
    var releaseDirectory: URL? = Bundle.main.resourceURL?.appendingPathComponent("RemoteHelper")
    var sessionsDirectory: URL? = nil
    private var testExecutable: URL? = nil

    init(releaseDirectory: URL? = Bundle.main.resourceURL?.appendingPathComponent("RemoteHelper"), sessionsDirectory: URL? = nil) {
        self.releaseDirectory = releaseDirectory; self.sessionsDirectory = sessionsDirectory
    }

    init(testExecutable: URL, releaseDirectory: URL, sessionsDirectory: URL) {
        self.testExecutable = testExecutable; self.releaseDirectory = releaseDirectory; self.sessionsDirectory = sessionsDirectory
    }

    func contexts(kind: NativeContainerWorkspace.Kind) async throws -> [String] {
        let arguments = kind == .docker ? ["context", "ls", "--format", "{{.Name}}"] : ["config", "get-contexts", "-o", "name"]
        return try names(await run(kind: kind, arguments: arguments), valid: NativeContainerWorkspace.validContext)
    }

    func runningDockerContainers(context: String) async throws -> [String] {
        let endpoint = try await dockerEndpoint(context: context)
        return try names(await run(kind: .docker, arguments: ["--host", endpoint, "container", "ls", "--format", "{{.Names}}"]),
                         valid: { NativeContainerWorkspace.validName($0, docker: true) })
    }

    func enroll(_ workspace: NativeContainerWorkspace) async throws -> NativeContainerWorkspace {
        try workspace.validate()
        var result = workspace
        let pins = try NativeContainerImagePins.load(directory: releaseDirectory)
        switch workspace.kind {
        case .docker:
            let endpoint = try await dockerEndpoint(context: workspace.context)
            let record = try await dockerObservation(workspace, endpoint: endpoint)
            _ = try record.validate(workspace: workspace, pins: pins)
            result.boundEndpoint = endpoint; result.boundContainerID = record.id
        case .kubernetes:
            let record = try await podObservation(workspace)
            _ = try record.validate(workspace: workspace, pins: pins)
            result.boundPodUID = record.uid; result.boundContainerID = record.containerID
        }
        return result
    }

    func prepareVerifiedLaunch(_ workspace: NativeContainerWorkspace) async throws -> NativeContainerLaunch {
        try workspace.validate()
        guard workspace.boundContainerID != nil else { throw NativeContainerError.identityChanged }
        let pins = try NativeContainerImagePins.load(directory: releaseDirectory)
        let executable = try executable(workspace.kind)
        let architecture: NativeSSHHelperArchitecture?
        let arguments: [String]
        let verifyAfterHello: (@Sendable (ContinuousClock.Instant) async throws -> Void)?
        switch workspace.kind {
        case .docker:
            let endpoint = try await dockerEndpoint(context: workspace.context)
            guard endpoint == workspace.boundEndpoint else { throw NativeContainerError.identityChanged }
            let record = try await dockerObservation(workspace, endpoint: endpoint)
            architecture = try record.validate(workspace: workspace, pins: pins)
            arguments = ["--host", endpoint, "exec", "-i", record.id, "/fusion-remote-helper", "--container", "--root", workspace.root]
            verifyAfterHello = nil
        case .kubernetes:
            guard workspace.boundPodUID != nil else { throw NativeContainerError.identityChanged }
            let record = try await podObservation(workspace, executable: executable)
            architecture = try record.validate(workspace: workspace, pins: pins)
            arguments = Self.kubernetesExecArguments(workspace)
            verifyAfterHello = { deadline in
                let current: PodObservation
                do {
                    current = try await podObservation(workspace, executable: executable, deadline: deadline)
                } catch {
                    try Task.checkCancellation()
                    throw NativeContainerError.identityRecheckFailed
                }
                guard current == record else { throw NativeContainerError.identityChanged }
            }
        }
        try Task.checkCancellation()
        return NativeContainerLaunch(executable: executable, arguments: arguments,
            environment: Self.environment, lifetime: try lifetime(), architecture: architecture, verifyAfterHello: verifyAfterHello)
    }

    static func kubernetesExecArguments(_ workspace: NativeContainerWorkspace) -> [String] {
        ["--context", workspace.context, "--namespace", workspace.namespace ?? "", "--request-timeout=12s",
         "exec", "-i", workspace.pod ?? "", "--container", workspace.container, "--",
         "/fusion-remote-helper", "--container", "--root", workspace.root]
    }

    private func dockerEndpoint(context: String) async throws -> String {
        guard NativeContainerWorkspace.validContext(context) else { throw NativeContainerError.invalidSelection }
        let data = try await run(kind: .docker, arguments: ["context", "inspect", "--format", "{{json .Endpoints.docker.Host}}", context])
        guard let endpoint = try? JSONDecoder().decode(String.self, from: data),
              endpoint.hasPrefix("unix:///"), !endpoint.contains("%"),
              !endpoint.contains("?"), !endpoint.contains("#"),
              NativeSSHHelperWire.validRoot(String(endpoint.dropFirst("unix://".count))) else {
            throw NativeContainerError.remoteContextUnsupported
        }
        return endpoint
    }

    private func dockerObservation(_ workspace: NativeContainerWorkspace, endpoint: String) async throws -> DockerObservation {
        let data = try await run(kind: .docker, arguments: ["--host", endpoint, "container", "inspect", "--format", Self.dockerFormat, workspace.container])
        guard let result = try? JSONDecoder().decode(DockerObservation.self, from: data) else { throw NativeContainerError.invalidResponse }
        return result
    }

    private func podObservation(_ workspace: NativeContainerWorkspace, executable: URL? = nil,
                                deadline: ContinuousClock.Instant? = nil) async throws -> PodObservation {
        let data = try await run(kind: .kubernetes, arguments: ["--context", workspace.context, "--namespace", workspace.namespace ?? "",
            "--request-timeout=12s", "get", "pod", workspace.pod ?? "", "-o", "go-template=" + Self.podFormat(container: workspace.container)],
            verifiedExecutable: executable, deadline: deadline)
        guard let result = try? JSONDecoder().decode(PodObservation.self, from: data) else { throw NativeContainerError.invalidResponse }
        return result
    }

    private func names(_ data: Data, valid: (String) -> Bool) throws -> [String] {
        guard let text = String(data: data, encoding: .utf8) else { throw NativeContainerError.invalidResponse }
        let values = text.split(separator: "\n").map(String.init)
        guard values.count <= 256, values.allSatisfy(valid), Set(values).count == values.count else { throw NativeContainerError.invalidResponse }
        return values.sorted()
    }

    private func executable(_ kind: NativeContainerWorkspace.Kind) throws -> URL {
        if let testExecutable { return testExecutable }
        let name = kind == .docker ? "docker" : "kubectl"
        let paths = (kind == .docker ? ["/Applications/Docker.app/Contents/Resources/bin/docker"] : []) +
            ["/opt/homebrew/bin/" + name, "/usr/local/bin/" + name]
        for path in paths {
            let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            var info = stat()
            if lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o022 == 0,
               info.st_uid == 0 || info.st_uid == getuid(), access(url.path, X_OK) == 0 { return url }
        }
        throw NativeContainerError.unavailable
    }

    static var environment: [String: String] {
        ["PATH": "/usr/bin:/bin", "HOME": FileManager.default.homeDirectoryForCurrentUser.path, "LANG": "C", "LC_ALL": "C"]
    }

    private func lifetime() throws -> NativeContainerLaunchLifetime {
        do {
            return NativeContainerLaunchLifetime(home: try NativeTerminalHome.create(in:
                sessionsDirectory ?? NativeSSHPrivateStorage.applicationRoot.appendingPathComponent("ContainerSessions")))
        } catch { throw NativeContainerError.unavailable }
    }

    private func run(kind: NativeContainerWorkspace.Kind, arguments: [String], verifiedExecutable: URL? = nil,
                     deadline: ContinuousClock.Instant? = nil) async throws -> Data {
        let limit = ContinuousClock.now + .seconds(12)
        let admission = NativeOwnedReadProcess.Admission(deadline: min(deadline ?? limit, limit))
        return try await withTaskCancellationHandler {
            if Task.isCancelled { admission.cancel() }
            let scope = try lifetime()
            let child: NativeOwnedReadProcess
            do {
                child = try NativeOwnedReadProcess.launch(executable: verifiedExecutable ?? executable(kind), arguments: arguments,
                    cwdDescriptor: scope.home.descriptor, environment: Self.environment, lifetime: scope, admission: admission,
                    limits: .init(stdoutBytes: 64 * 1024, stderrBytes: 4096))
            } catch NativeOwnedReadProcess.LaunchError.cancelled { throw NativeContainerError.cancelled }
            catch NativeOwnedReadProcess.LaunchError.timedOut { throw NativeContainerError.timeout }
            catch { throw NativeContainerError.unavailable }
            switch await child.result() {
            case .incomplete:
                await NativeSSHTransport.waitForSettlement(child)
                throw NativeContainerError.unavailable
            case .settled(let capture):
                if capture.snapshot.termination == .cancelled { throw NativeContainerError.cancelled }
                if capture.snapshot.termination == .timedOut { throw NativeContainerError.timeout }
                guard capture.snapshot.termination == .exited, capture.snapshot.process == .confirmed,
                      capture.snapshot.stdoutEOF, capture.snapshot.stderrEOF, capture.snapshot.readersClosed,
                      capture.exitCode == 0 else { throw NativeContainerError.unavailable }
                // Diagnostics can contain account/configuration details; never expose them.
                guard capture.stderr.isEmpty else { throw NativeContainerError.invalidResponse }
                return capture.stdout
            }
        } onCancel: { admission.cancel() }
    }

    // Project only the fields needed for identity and executable confinement; do not capture environment or mount sources.
    static let dockerFormat = #"{"id":{{json .Id}},"name":{{json .Name}},"image":{{json .Image}},"manifest":{{if .ImageManifestDescriptor}}{{json .ImageManifestDescriptor.digest}}{{else}}null{{end}},"running":{{json .State.Running}},"paused":{{json .State.Paused}},"restarting":{{json .State.Restarting}},"user":{{json .Config.User}},"readonly":{{json .HostConfig.ReadonlyRootfs}},"privileged":{{json .HostConfig.Privileged}},"capAdd":{{json .HostConfig.CapAdd}},"capDrop":{{json .HostConfig.CapDrop}},"securityOpt":{{json .HostConfig.SecurityOpt}},"pidMode":{{json .HostConfig.PidMode}},"devices":{{if .HostConfig.Devices}}{{len .HostConfig.Devices}}{{else}}0{{end}},"deviceRequests":{{if .HostConfig.DeviceRequests}}{{len .HostConfig.DeviceRequests}}{{else}}0{{end}},"tmpfs":{{json .HostConfig.Tmpfs}},"mounts":[{{range $i,$m := .Mounts}}{{if $i}},{{end}}{"type":{{json $m.Type}},"destination":{{json $m.Destination}}}{{end}}]}"#

    static func podFormat(container: String) -> String {
        #"""
        {"name":{{printf "%q" .metadata.name}},"namespace":{{printf "%q" .metadata.namespace}},
         "uid":{{printf "%q" .metadata.uid}},"generation":{{.metadata.generation}},"phase":{{printf "%q" .status.phase}},
         "specs":[{{range .spec.containers}}{{if eq .name "\#(container)"}}{"name":{{printf "%q" .name}},
         "image":{{printf "%q" .image}},"mounts":[{{range $i,$m := .volumeMounts}}{{if $i}},{{end}}{{printf "%q" $m.mountPath}}{{end}}]},
         {{end}}{{end}}null],
         "statuses":[{{range .status.containerStatuses}}{{if eq .name "\#(container)"}}{"name":{{printf "%q" .name}},
         "imageID":{{printf "%q" .imageID}},"containerID":{{printf "%q" .containerID}},
         "restartCount":{{.restartCount}},"running":{{if .state.running}}true{{else}}false{{end}}},{{end}}{{end}}null]}
        """#
    }
}

extension NativeContainerTransport {
    struct DockerObservation: Decodable {
        struct Mount: Decodable { let type: String; let destination: String }
        let id: String, name: String, image: String, user: String, pidMode: String
        let manifest: String?
        let running: Bool, paused: Bool, restarting: Bool, readonly: Bool, privileged: Bool
        let capAdd: [String]?, capDrop: [String]?, securityOpt: [String]?
        let devices: Int, deviceRequests: Int
        let tmpfs: [String: String]?
        let mounts: [Mount]

        func validate(workspace: NativeContainerWorkspace, pins: NativeContainerImagePins) throws -> NativeSSHHelperArchitecture {
            guard NativeContainerWorkspace.validDockerID(id), name == "/" + workspace.container,
                  workspace.boundContainerID.map({ $0 == id }) ?? true else { throw NativeContainerError.identityChanged }
            guard running, !paused, !restarting else { throw NativeContainerError.stopped }
            let architecture: NativeSSHHelperArchitecture
            if image == pins.indexDigest, let manifest {
                architecture = try pins.architecture(runtimeDigest: manifest)
            } else {
                architecture = try pins.architecture(configDigest: image)
                if let manifest, manifest != pins.artifacts[architecture.rawValue]?.manifestDigest {
                    throw NativeContainerError.imageMismatch
                }
            }
            guard readonly, !privileged, user == "65532:65532", (capAdd ?? []).isEmpty,
                  (capDrop ?? []).map({ $0.uppercased() }).contains("ALL"),
                  (securityOpt ?? []).contains(where: { $0 == "no-new-privileges" || $0 == "no-new-privileges=true" }),
                  pidMode.isEmpty, devices == 0, deviceRequests == 0,
                  let tmpfs, tmpfs.count == 1, let options = tmpfs["/run/fusion-helper"],
                  safeTmpfs(options), mounts.count <= 32,
                  mounts.allSatisfy({ mount in
                      if mount.destination == "/run/fusion-helper" { return mount.type == "tmpfs" }
                      guard ["bind", "volume"].contains(mount.type), NativeSSHHelperWire.validRoot(mount.destination),
                            mount.destination != "/fusion-remote-helper", !mount.destination.hasPrefix("/fusion-remote-helper/"),
                            mount.destination != "/run", !mount.destination.hasPrefix("/run/") else { return false }
                      return workspace.root == mount.destination || workspace.root.hasPrefix(mount.destination + "/")
                  }) else { throw NativeContainerError.unsafeContainer }
            return architecture
        }

        private func safeTmpfs(_ value: String) -> Bool {
            let options = value.components(separatedBy: ",")
            guard Set(options).count == options.count,
                  ["rw", "noexec", "nosuid", "nodev", "uid=65532", "gid=65532"].allSatisfy(options.contains),
                  options.contains("mode=0700") || options.contains("mode=700") else { return false }
            return options.allSatisfy { ["rw", "noexec", "nosuid", "nodev", "uid=65532", "gid=65532", "mode=0700", "mode=700"].contains($0) }
        }
    }

    struct PodObservation: Decodable, Equatable, Sendable {
        struct Spec: Decodable, Equatable, Sendable {
            let name: String, image: String
            let mounts: [String]
        }
        struct Status: Decodable, Equatable, Sendable {
            let name: String, imageID: String, containerID: String
            let restartCount: Int
            let running: Bool
        }
        let name: String, namespace: String, uid: String, phase: String
        let generation: Int64
        let specs: [Spec?]
        let statuses: [Status?]
        var containerID: String { statuses.compactMap { $0 }.first?.containerID ?? "" }

        func validate(workspace: NativeContainerWorkspace, pins: NativeContainerImagePins) throws -> NativeSSHHelperArchitecture? {
            let selected = statuses.compactMap { $0 }
            guard name == workspace.pod, namespace == workspace.namespace, NativeContainerWorkspace.validUID(uid),
                  workspace.boundPodUID.map({ $0 == uid }) ?? true,
                  selected.count == 1, let status = selected.first, status.name == workspace.container,
                  NativeContainerWorkspace.validRuntimeID(status.containerID), status.restartCount >= 0,
                  workspace.boundContainerID.map({ $0 == status.containerID }) ?? true else { throw NativeContainerError.identityChanged }
            guard phase == "Running", status.running else { throw NativeContainerError.stopped }
            let selectedSpecs = specs.compactMap { $0 }
            guard generation > 0, selectedSpecs.count == 1, let spec = selectedSpecs.first,
                  spec.name == workspace.container else { throw NativeContainerError.invalidResponse }
            let image = spec.image.components(separatedBy: "@")
            guard image.count == 2, !image[0].isEmpty else { throw NativeContainerError.imageMismatch }
            _ = try pinnedArchitecture(image[1], pins: pins)
            guard spec.mounts.allSatisfy({ path in
                guard path.hasPrefix("/") else { return false }
                let normalized = URL(fileURLWithPath: path, isDirectory: false).standardizedFileURL.path
                return normalized != "/" && normalized != "/fusion-remote-helper"
            }) else { throw NativeContainerError.unsafeContainer }
            let runtimeImage = status.imageID.components(separatedBy: "@")
            guard runtimeImage.count <= 2, let digest = runtimeImage.last else { throw NativeContainerError.imageMismatch }
            return try pinnedArchitecture(digest, pins: pins)
        }

        private func pinnedArchitecture(_ digest: String, pins: NativeContainerImagePins) throws -> NativeSSHHelperArchitecture? {
            // A Kubernetes runtime can report the OCI index rather than its platform manifest.
            if digest == pins.indexDigest { return nil }
            return try pins.architecture(runtimeDigest: digest)
        }
    }
}
