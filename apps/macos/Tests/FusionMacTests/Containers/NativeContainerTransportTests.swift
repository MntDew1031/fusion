import Foundation
import XCTest
@testable import FusionMac

final class NativeContainerTransportTests: XCTestCase {
    func testKubernetesAdmitsPinnedIndexAndManifestAndResolvesArchitecture() async throws {
        for (digest, architecture) in [(ContainerFixture.index, NativeSSHHelperArchitecture.amd64), (ContainerFixture.armManifest, .arm64)] {
            let fixture = try ContainerFixture(); defer { fixture.remove() }
            var pod = fixture.podRecord
            var status = fixture.podStatus
            status["imageID"] = "registry/helper@" + digest
            pod["statuses"] = [status]
            try fixture.writePodRecord(pod)
            let workspace = try await fixture.transport.enroll(kubernetesWorkspace())
            try fixture.installBracketStub(postflight: pod, helloArch: architecture.rawValue)
            let helper = NativeSSHHelper(container: workspace, transport: fixture.transport, releaseDirectory: fixture.directory)
            let pin = try await helper.pin()
            XCTAssertEqual(pin.architecture, architecture)
            let result = try await helper.list(pin: pin, root: workspace.root, path: "")
            XCTAssertTrue(result.entries.isEmpty)
            let hello = ["get:pre", "exec", "frame:1", "get:post"]
            let resolve = digest == ContainerFixture.index ? hello : ["get:pre"]
            XCTAssertEqual(try fixture.bracketLog(), resolve + hello + ["frame:2"])
        }
    }

    func testKubernetesRefusesForeignOrMutableSpecAndMaskedExecutableBeforeExec() async throws {
        let fixture = try ContainerFixture(); defer { fixture.remove() }
        for (image, mounts, error): (String, [String], NativeContainerError) in [
            ("registry/helper:latest", [], .imageMismatch),
            ("registry/helper@" + ContainerFixture.digest("9"), [], .imageMismatch),
            ("registry/helper@" + ContainerFixture.index, ["/fusion-remote-helper"], .unsafeContainer),
            ("registry/helper@" + ContainerFixture.index, ["/fusion-remote-helper/"], .unsafeContainer),
            ("registry/helper@" + ContainerFixture.index, ["/"], .unsafeContainer)
        ] {
            var pod = fixture.podRecord
            pod["specs"] = [["name": "helper", "image": image, "mounts": mounts]]
            try fixture.writePodRecord(pod)
            await expect(error) { _ = try await fixture.transport.enroll(self.kubernetesWorkspace()) }
            XCTAssertFalse(try fixture.lastArguments().contains("exec"))
        }
    }

    func testKubernetesIndexRefusesUnexpectedHelloArchitecture() async throws {
        let fixture = try ContainerFixture(); defer { fixture.remove() }
        var pod = fixture.podRecord
        var status = fixture.podStatus
        status["imageID"] = "registry/helper@" + ContainerFixture.index
        pod["statuses"] = [status]
        try fixture.writePodRecord(pod)
        let workspace = try await fixture.transport.enroll(kubernetesWorkspace())
        try fixture.installBracketStub(postflight: pod, helloArch: "s390x")
        let helper = NativeSSHHelper(container: workspace, transport: fixture.transport, releaseDirectory: fixture.directory)
        do {
            _ = try await helper.pin()
            XCTFail("An unpinned Hello architecture must not yield a helper pin")
        } catch {
            XCTAssertEqual(error as? NativeSSHHelperError, .handshake)
        }
        XCTAssertEqual(try fixture.bracketLog(), ["get:pre", "exec", "frame:1"])
    }

    func testKubernetesBracketsEveryOperationBeforeSendingData() async throws {
        let fixture = try ContainerFixture(); defer { fixture.remove() }
        let workspace = try await fixture.transport.enroll(kubernetesWorkspace())
        try fixture.installBracketStub()
        let helper = NativeSSHHelper(container: workspace, transport: fixture.transport)
        let pin = try NativeSSHHelperPin(architecture: .arm64, bytes: 1, digest: ContainerFixture.containerID)
        for _ in 0..<2 {
            let result = try await helper.list(pin: pin, root: workspace.root, path: "")
            XCTAssertTrue(result.entries.isEmpty)
        }
        let exchange = ["get:pre", "exec", "frame:1", "get:post", "frame:2"]
        XCTAssertEqual(try fixture.bracketLog(), exchange + exchange)
    }

    func testKubernetesRefusesPostHelloChangesWithoutSendingWriteOrChangingDraft() async throws {
        for scenario in ["pod", "container", "restart", "image", "generation", "spec", "mounts", "stopped", "failed", "timeout"] {
            let fixture = try ContainerFixture(); defer { fixture.remove() }
            let workspace = try await fixture.transport.enroll(kubernetesWorkspace())
            var pod = fixture.podRecord
            var status = fixture.podStatus
            switch scenario {
            case "pod": pod["uid"] = UUID().uuidString
            case "container": status["containerID"] = "containerd://" + String(repeating: "e", count: 64)
            case "restart": status["restartCount"] = 1
            case "image": status["imageID"] = "registry/helper@" + ContainerFixture.amdManifest
            case "generation": pod["generation"] = 2
            case "spec": pod["specs"] = [["name": "helper", "image": "registry/helper@" + ContainerFixture.armManifest, "mounts": []]]
            case "mounts": pod["specs"] = [["name": "helper", "image": "registry/helper@" + ContainerFixture.index, "mounts": ["/"]]]
            case "stopped": status["running"] = false
            default: break
            }
            pod["statuses"] = [status]
            try fixture.installBracketStub(postflight: pod, response: scenario)
            let drafts = NativeSSHRemoteDraftStore(directory: fixture.directory.appendingPathComponent("drafts"))
            let key = try NativeSSHRemoteDraftStore.Key(hostID: workspace.id, root: workspace.root, path: "draft.md")
            let bytes = Data("synthetic private draft".utf8)
            let draft = try drafts.save(key, expected: ContainerFixture.containerID, bytes: bytes, replacing: nil)
            let helper = NativeSSHHelper(container: workspace, transport: fixture.transport)
            let pin = try NativeSSHHelperPin(architecture: .arm64, bytes: 1, digest: ContainerFixture.containerID)
            do {
                _ = try await helper.write(pin: pin, root: workspace.root, path: key.path, expected: draft.expected, data: bytes)
                XCTFail("Expected post-Hello refusal for \(scenario)")
            } catch {
                let expected: NativeContainerError = ["failed", "timeout"].contains(scenario) ? .identityRecheckFailed : .identityChanged
                XCTAssertEqual(error as? NativeContainerError, expected, scenario)
                XCTAssertTrue(error.localizedDescription.contains("Local drafts are kept."), scenario)
            }
            XCTAssertEqual(try fixture.bracketLog(), ["get:pre", "exec", "frame:1", "get:post"], scenario)
            XCTAssertEqual(try drafts.load(key), draft, scenario)
        }
    }

    func testKubernetesRefusesInjectedSelectionsBeforeInvokingKubectl() async throws {
        let fixture = try ContainerFixture(); defer { fixture.remove() }
        let fields: [WritableKeyPath<NativeContainerWorkspace, String?>] = [\.namespace, \.pod]
        for value in ["--kubeconfig", "two words", "a'quote", "a\"quote", "a\nnext", "a;cmd"] {
            for field in fields {
                var workspace = kubernetesWorkspace()
                workspace[keyPath: field] = value
                let input = workspace
                await expect(.invalidSelection) { _ = try await fixture.transport.enroll(input) }
            }
            for field in [\NativeContainerWorkspace.context, \.container] {
                var workspace = kubernetesWorkspace()
                workspace[keyPath: field] = value
                let input = workspace
                await expect(.invalidSelection) { _ = try await fixture.transport.enroll(input) }
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("argv").path))
    }

    func testWorkspaceIdentityRoundTripsAndRejectsOptionLikeNames() throws {
        var workspace = dockerWorkspace()
        workspace.boundContainerID = ContainerFixture.containerID
        workspace.boundEndpoint = ContainerFixture.endpoint
        XCTAssertEqual(try JSONDecoder().decode(NativeContainerWorkspace.self, from: JSONEncoder().encode(workspace)), workspace)
        for value in ["--host", "two words", "a'quote", "a\"quote", "a\nnext", "a;cmd"] {
            workspace.context = value
            XCTAssertThrowsError(try workspace.validate())
            workspace.context = "desktop-linux"; workspace.container = value
            XCTAssertThrowsError(try workspace.validate())
            workspace.container = "fusion-fixture"
            var pod = kubernetesWorkspace(); pod.pod = value
            XCTAssertThrowsError(try pod.validate())
        }
        for root in ["relative", "--root", "/project/../escape", "/project//empty", "/project/new\nline"] {
            workspace.root = root
            XCTAssertThrowsError(try workspace.validate())
        }
        workspace.root = "/project/-flag 'quote' \"double\""
        XCTAssertNoThrow(try workspace.validate())
    }

    func testDockerEnrollmentBindsIDEndpointAndExactLaunchArguments() async throws {
        let fixture = try ContainerFixture(); defer { fixture.remove() }
        let contexts = try await fixture.transport.contexts(kind: .docker)
        XCTAssertEqual(contexts, ["desktop-linux"])
        let names = try await fixture.transport.runningDockerContainers(context: "desktop-linux")
        XCTAssertEqual(names, ["fusion-fixture"])
        let input = dockerWorkspace(root: "/project/-flag 'single' \"double\"")
        let saved = try await fixture.transport.enroll(input)
        XCTAssertEqual(saved.boundContainerID, ContainerFixture.containerID)
        XCTAssertEqual(saved.boundEndpoint, ContainerFixture.endpoint)
        let launch = try await fixture.transport.prepareVerifiedLaunch(saved)
        XCTAssertEqual(launch.architecture, .arm64)
        XCTAssertEqual(launch.arguments, ["--host", ContainerFixture.endpoint, "exec", "-i", ContainerFixture.containerID,
            "/fusion-remote-helper", "--container", "--root", input.root])
        XCTAssertFalse(launch.arguments.contains("-t"))
        XCTAssertNil(launch.environment["DOCKER_HOST"])
        XCTAssertNil(launch.environment["KUBECONFIG"])
        XCTAssertFalse(NativeContainerTransport.dockerFormat.contains(".Config.Env"))
        XCTAssertFalse(NativeContainerTransport.dockerFormat.contains(".Source"))
    }

    func testDockerAcceptsExactIndexAndChildAndLegacyConfigIdentity() throws {
        let fixture = try ContainerFixture(); defer { fixture.remove() }
        for useIndex in [true, false] {
            var record = fixture.dockerRecord
            record["image"] = useIndex ? ContainerFixture.index : ContainerFixture.armConfig
            let observation = try JSONDecoder().decode(NativeContainerTransport.DockerObservation.self, from: JSONSerialization.data(withJSONObject: record))
            XCTAssertEqual(try observation.validate(workspace: dockerWorkspace(), pins: fixture.pins), .arm64)
        }
        var indexOnly = fixture.dockerRecord
        indexOnly["image"] = ContainerFixture.index; indexOnly["manifest"] = NSNull()
        let observation = try JSONDecoder().decode(NativeContainerTransport.DockerObservation.self, from: JSONSerialization.data(withJSONObject: indexOnly))
        XCTAssertThrowsError(try observation.validate(workspace: dockerWorkspace(), pins: fixture.pins)) {
            XCTAssertEqual($0 as? NativeContainerError, .imageMismatch)
        }
    }

    func testDigestMismatchStoppedAndSameNameReplacementRefuseBeforeExec() async throws {
        let fixture = try ContainerFixture(); defer { fixture.remove() }
        let saved = try await fixture.transport.enroll(dockerWorkspace())
        for (field, value, error): (String, Any, NativeContainerError) in [
            ("image", ContainerFixture.digest("9"), .imageMismatch),
            ("manifest", ContainerFixture.amdManifest, .imageMismatch),
            ("running", false, .stopped),
            ("paused", true, .stopped),
            ("restarting", true, .stopped),
            ("id", String(repeating: "f", count: 64), .identityChanged)
        ] {
            var record = fixture.dockerRecord; record[field] = value
            try fixture.writeRecord(record)
            await expect(error) { _ = try await fixture.transport.prepareVerifiedLaunch(saved) }
            XCTAssertFalse(try fixture.lastArguments().contains("exec"))
        }
    }

    func testDockerRejectsUnsafeExecutableAndLockMountsAndPrivileges() throws {
        let fixture = try ContainerFixture(); defer { fixture.remove() }
        let changes: [(String, Any)] = [
            ("readonly", false), ("privileged", true), ("user", "0:0"), ("capAdd", ["SYS_ADMIN"]),
            ("capDrop", []), ("securityOpt", []), ("pidMode", "host"), ("devices", 1), ("deviceRequests", 1),
            ("tmpfs", ["/run/fusion-helper": "rw,uid=0,gid=0,mode=0777"]),
            ("mounts", [["type": "bind", "destination": "/fusion-remote-helper"]]),
            ("mounts", [["type": "bind", "destination": "/"]]),
            ("mounts", [["type": "bind", "destination": "/run"]]),
            ("mounts", [["type": "bind", "destination": "/run/fusion-helper"]]),
            ("mounts", [["type": "bind", "destination": "/run/fusion-helper/lock"]]),
            ("mounts", [["type": "tmpfs", "destination": "/project/nested"]])
        ]
        for (key, value) in changes {
            var record = fixture.dockerRecord; record[key] = value
            let observation = try JSONDecoder().decode(NativeContainerTransport.DockerObservation.self, from: JSONSerialization.data(withJSONObject: record))
            XCTAssertThrowsError(try observation.validate(workspace: dockerWorkspace(), pins: fixture.pins), key) {
                XCTAssertEqual($0 as? NativeContainerError, .unsafeContainer)
            }
        }
    }

    func testDockerContextChangeAndRemoteEndpointRefuse() async throws {
        let fixture = try ContainerFixture(); defer { fixture.remove() }
        let saved = try await fixture.transport.enroll(dockerWorkspace())
        try fixture.writeEndpoint("unix:///private/tmp/replaced.sock")
        await expect(.identityChanged) { _ = try await fixture.transport.prepareVerifiedLaunch(saved) }
        for endpoint in ["ssh://some-host", "tcp://127.0.0.1:2375", "unix:///tmp/../other.sock", "unix:///tmp/socket?query"] {
            try fixture.writeEndpoint(endpoint)
            await expect(.remoteContextUnsupported) { _ = try await fixture.transport.enroll(self.dockerWorkspace()) }
        }
    }

    func testKubernetesPinsExactNamedContainerAndPersistsPodIdentity() async throws {
        let fixture = try ContainerFixture(); defer { fixture.remove() }
        let contexts = try await fixture.transport.contexts(kind: .kubernetes)
        XCTAssertEqual(contexts, ["desktop-linux"])
        let saved = try await fixture.transport.enroll(kubernetesWorkspace())
        XCTAssertEqual(saved.boundPodUID, ContainerFixture.podUID)
        XCTAssertEqual(saved.boundContainerID, "containerd://" + ContainerFixture.containerID)
        XCTAssertEqual(try fixture.lastArguments(), ["--context", "desktop-linux", "--namespace", "fixtures", "--request-timeout=12s",
            "get", "pod", "fusion-pod", "-o", "go-template=" + NativeContainerTransport.podFormat(container: "helper")])
        let launch = try await fixture.transport.prepareVerifiedLaunch(saved)
        XCTAssertEqual(launch.architecture, .arm64)
        XCTAssertNotNil(launch.verifyAfterHello)
        XCTAssertFalse(try fixture.lastArguments().contains("exec"))
    }

    func testKubernetesWrongContainerReplacementRuntimeAndMutableImageRefuse() async throws {
        let fixture = try ContainerFixture(); defer { fixture.remove() }
        let saved = try await fixture.transport.enroll(kubernetesWorkspace())
        for (field, value, error): (String, Any, NativeContainerError) in [
            ("name", "wrong-helper", .identityChanged),
            ("containerID", "containerd://" + String(repeating: "e", count: 64), .identityChanged),
            ("imageID", "registry/helper:latest", .imageMismatch),
            ("imageID", "registry/helper@" + ContainerFixture.digest("9"), .imageMismatch),
            ("running", false, .stopped),
            ("restartCount", -1, .identityChanged),
            ("restartCount", NSNull(), .invalidResponse)
        ] {
            var record = fixture.podRecord
            var status = fixture.podStatus; status[field] = value; record["statuses"] = [status]
            try fixture.writePodRecord(record)
            await expect(error) { _ = try await fixture.transport.prepareVerifiedLaunch(saved) }
        }
        var replaced = fixture.podRecord; replaced["uid"] = UUID().uuidString
        try fixture.writePodRecord(replaced)
        await expect(.identityChanged) { _ = try await fixture.transport.prepareVerifiedLaunch(saved) }
        var missing = fixture.podRecord; missing["statuses"] = [NSNull()]
        try fixture.writePodRecord(missing)
        await expect(.identityChanged) { _ = try await fixture.transport.prepareVerifiedLaunch(saved) }
    }

    func testFakeKubectlExecChecksExactArgvAndPipesFramedBytes() async throws {
        let fixture = try ContainerFixture(); defer { fixture.remove() }
        let input = kubernetesWorkspace(root: "/project/-flag 'quote' \"double\"")
        let saved = try await fixture.transport.enroll(input)
        let launch = try await fixture.transport.prepareVerifiedLaunch(saved)
        XCTAssertEqual(launch.arguments, ["--context", "desktop-linux", "--namespace", "fixtures", "--request-timeout=12s", "exec", "-i",
            "fusion-pod", "--container", "helper", "--", "/fusion-remote-helper", "--container", "--root", input.root])
        let process = try NativeOwnedDuplexProcess.launch(executable: launch.executable, arguments: launch.arguments,
            cwdDescriptor: launch.lifetime.home.descriptor, environment: launch.environment, lifetime: launch.lifetime,
            admission: .init(deadline: .now.advanced(by: .seconds(5))))
        let payload = try NativeSSHHelperWire.frame(.hello, id: 1, payload: ["version": NativeSSHHelperWire.version])
        do {
            try process.send(payload)
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while process.snapshot.queuedInputFrames == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(process.takeNextFrame(), payload)
            XCTAssertEqual(try fixture.lastArguments(), launch.arguments)
        } catch {
            process.cancel()
            while process.snapshot.cleanup != .settled { try? await Task.sleep(for: .milliseconds(10)) }
            throw error
        }
        process.cancel()
        while process.snapshot.cleanup != .settled { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(process.snapshot.process, .confirmed)
    }

    func testMissingContainerAndSensitiveDiagnosticReturnOnlyFixedError() async throws {
        let fixture = try ContainerFixture(); defer { fixture.remove() }
        try "#!/bin/sh\nprintf 'sensitive fixture diagnostic' >&2\nexit 1\n".write(to: fixture.executable, atomically: false, encoding: .utf8)
        await expect(.unavailable) { _ = try await fixture.transport.enroll(self.dockerWorkspace()) }
        XCTAssertFalse(NativeContainerError.unavailable.localizedDescription.contains("sensitive"))
    }

    func testOwnedDockerHelperThroughFakeKubectl() async throws {
        guard let releasePath = ProcessInfo.processInfo.environment["FUSION_CONTAINER_LIVE_FIXTURE_RELEASE"] else {
            throw XCTSkip("Requires the explicitly owned 62E Docker fixture and staged release pins.")
        }
        let fixture = try ContainerFixture(); defer { fixture.remove() }
        let release = URL(fileURLWithPath: releasePath)
        let live = NativeContainerTransport(releaseDirectory: release, sessionsDirectory: fixture.directory.appendingPathComponent("live-sessions"))
        let workspace = NativeContainerWorkspace(kind: .docker, context: "desktop-linux", container: "fusion-62e-container-arm64", root: "/project/wire")
        let enrolled = try await live.enroll(workspace)
        let dockerLaunch = try await live.prepareVerifiedLaunch(enrolled)
        XCTAssertEqual(dockerLaunch.architecture, .arm64)
        let pins = try NativeContainerImagePins.load(directory: release)
        try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent("container-pins.json"))
        try FileManager.default.copyItem(at: release.appendingPathComponent("container-pins.json"), to: fixture.directory.appendingPathComponent("container-pins.json"))
        var status = fixture.podStatus
        status["imageID"] = pins.image + "@" + (try XCTUnwrap(pins.artifacts["arm64"])).manifestDigest
        status["containerID"] = "containerd://" + (try XCTUnwrap(enrolled.boundContainerID))
        var pod = fixture.podRecord; pod["statuses"] = [status]
        pod["specs"] = [["name": "helper", "image": pins.image + "@" + pins.indexDigest, "mounts": ["/project", "/run/fusion-helper"]]]
        try fixture.writePodRecord(pod)
        let input = kubernetesWorkspace(root: workspace.root)
        let saved = try await fixture.transport.enroll(input)
        let fakeLaunch = try await fixture.transport.prepareVerifiedLaunch(saved)
        let expected = fakeLaunch.arguments.map(ContainerFixture.shellQuote).joined(separator: " ")
        let command = ([dockerLaunch.executable.path] + dockerLaunch.arguments).map(ContainerFixture.shellQuote).joined(separator: " ")
        let script = """
        #!/bin/sh
        if [ "$6" = get ]; then
            printf 'get\\n' >> \(ContainerFixture.shellQuote(fixture.directory.appendingPathComponent("live-events").path))
            exec /bin/cat \(ContainerFixture.shellQuote(fixture.directory.appendingPathComponent("pod").path))
        fi
        printf 'exec\\n' >> \(ContainerFixture.shellQuote(fixture.directory.appendingPathComponent("live-events").path))
        printf '%s\\0' "$@" > \(ContainerFixture.shellQuote(fixture.directory.appendingPathComponent("argv").path))
        if [ "$#" != 15 ]; then exit 91; fi
        actual=$(printf '%s\\n' "$@")
        expected=$(printf '%s\\n' \(expected))
        if [ "$actual" != "$expected" ]; then exit 92; fi
        exec \(command)
        """
        try script.write(to: fixture.executable, atomically: false, encoding: .utf8)
        let helper = NativeSSHHelper(container: saved, transport: fixture.transport, releaseDirectory: release)
        let pin = try NativeSSHHelperRelease(directory: release).pin(for: .arm64)
        let listing = try await helper.list(pin: pin, root: workspace.root, path: "")
        XCTAssertTrue(listing.entries.allSatisfy(\.valid))
        status["imageID"] = pins.image + "@" + pins.indexDigest
        pod["statuses"] = [status]
        try fixture.writePodRecord(pod)
        let indexPin = try await helper.pin()
        XCTAssertEqual(indexPin, pin)
        let indexListing = try await helper.list(pin: indexPin, root: workspace.root, path: "")
        XCTAssertEqual(indexListing.entries, listing.entries)
        XCTAssertEqual(try fixture.lastArguments(), fakeLaunch.arguments)
        let history = try String(contentsOf: fixture.directory.appendingPathComponent("live-events"), encoding: .utf8)
        XCTAssertEqual(history, String(repeating: "get\nexec\nget\n", count: 3))
    }

    private func dockerWorkspace(root: String = "/project") -> NativeContainerWorkspace {
        .init(kind: .docker, context: "desktop-linux", container: "fusion-fixture", root: root)
    }
    private func kubernetesWorkspace(root: String = "/project") -> NativeContainerWorkspace {
        .init(kind: .kubernetes, context: "desktop-linux", namespace: "fixtures", pod: "fusion-pod", container: "helper", root: root)
    }
    private func expect(_ expected: NativeContainerError, operation: () async throws -> Void,
                        file: StaticString = #filePath, line: UInt = #line) async {
        do { try await operation(); XCTFail("Expected refusal", file: file, line: line) }
        catch { XCTAssertEqual(error as? NativeContainerError, expected, file: file, line: line) }
    }
}

private struct ContainerFixture {
    static func shellQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    static let endpoint = "unix:///private/tmp/fusion-fixture.sock"
    static let containerID = String(repeating: "a", count: 64)
    static let podUID = "b96520cf-6614-4624-8a8e-d558242def80"
    static func digest(_ char: Character) -> String { "sha256:" + String(repeating: char, count: 64) }
    static let index = digest("1"), armConfig = digest("2"), armManifest = digest("3"), amdConfig = digest("4"), amdManifest = digest("5")
    let directory: URL
    var executable: URL { directory.appendingPathComponent("fake-container-cli") }
    var transport: NativeContainerTransport { .init(testExecutable: executable, releaseDirectory: directory, sessionsDirectory: directory.appendingPathComponent("sessions")) }
    var pins: NativeContainerImagePins { try! NativeContainerImagePins.load(directory: directory) }
    var dockerRecord: [String: Any] {
        ["id": Self.containerID, "name": "/fusion-fixture", "image": Self.armConfig, "manifest": Self.armManifest,
         "running": true, "paused": false, "restarting": false, "user": "65532:65532", "readonly": true, "privileged": false,
         "capAdd": [], "capDrop": ["ALL"], "securityOpt": ["no-new-privileges"], "pidMode": "", "devices": 0, "deviceRequests": 0,
         "tmpfs": ["/run/fusion-helper": "rw,nosuid,nodev,noexec,uid=65532,gid=65532,mode=0700"],
         "mounts": [["type": "volume", "destination": "/project"]]]
    }
    var podStatus: [String: Any] {
        ["name": "helper", "imageID": "registry/helper@" + Self.armManifest, "containerID": "containerd://" + Self.containerID,
         "running": true, "restartCount": 0]
    }
    var podRecord: [String: Any] {
        ["name": "fusion-pod", "namespace": "fixtures", "uid": Self.podUID, "phase": "Running", "generation": 1,
         "statuses": [podStatus], "specs": [["name": "helper", "image": "registry/helper@" + Self.index, "mounts": []]]]
    }

    init() throws {
        directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent("fusion-container-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let manifest: [String: Any] = ["version": NativeSSHHelperPin.version, "image": "fixture/helper", "indexDigest": Self.index,
            "artifacts": ["arm64": ["manifestDigest": Self.armManifest, "configDigest": Self.armConfig],
                          "amd64": ["manifestDigest": Self.amdManifest, "configDigest": Self.amdConfig]]]
        try JSONSerialization.data(withJSONObject: manifest).write(to: directory.appendingPathComponent("container-pins.json"))
        let sshPins: [String: Any] = ["version": NativeSSHHelperPin.version,
            "artifacts": ["arm64": ["bytes": 1, "sha256": Self.containerID], "amd64": ["bytes": 1, "sha256": Self.containerID]]]
        try JSONSerialization.data(withJSONObject: sshPins).write(to: directory.appendingPathComponent("pins.json"))
        try writeRecord(dockerRecord); try writePodRecord(podRecord); try writeEndpoint(Self.endpoint)
        let path = directory.path
        let script = """
        #!/bin/sh
        printf '%s\\0' "$@" > '\(path)/argv'
        case "$1" in
          context)
            if [ "$2" = inspect ]; then exec /bin/cat '\(path)/endpoint'; fi
            printf 'desktop-linux\\n';;
          config) printf 'desktop-linux\\n';;
          --host)
            if [ "$4" = ls ]; then printf 'fusion-fixture\\n'; else exec /bin/cat '\(path)/docker'; fi;;
          --context)
            if [ "$6" = get ]; then exec /bin/cat '\(path)/pod'; fi
            if [ "$6" = exec ] && [ "$7" = -i ] && [ "$8" = fusion-pod ] && [ "$9" = --container ] &&
               [ "${10}" = helper ] && [ "${11}" = -- ] && [ "${12}" = /fusion-remote-helper ] &&
               [ "${13}" = --container ] && [ "${14}" = --root ] && [ "$#" = 15 ]; then exec /bin/cat; fi
            exit 93;;
          *) exit 94;;
        esac
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    func writeRecord(_ value: [String: Any]) throws { try JSONSerialization.data(withJSONObject: value).write(to: directory.appendingPathComponent("docker")) }
    func writePodRecord(_ value: [String: Any]) throws { try JSONSerialization.data(withJSONObject: value).write(to: directory.appendingPathComponent("pod")) }
    func writeEndpoint(_ value: String) throws { try JSONEncoder().encode(value).write(to: directory.appendingPathComponent("endpoint")) }
    func bracketLog() throws -> [String] {
        let file = directory.appendingPathComponent("bracket.log")
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    func installBracketStub(postflight: [String: Any]? = nil, response: String = "stable", helloArch: String = "arm64") throws {
        try JSONSerialization.data(withJSONObject: postflight ?? podRecord).write(to: directory.appendingPathComponent("post"))
        let script = #"""
        #!/usr/bin/python3
        import json, pathlib, struct, sys, time

        base = pathlib.Path(__file__).parent
        args = sys.argv[1:]
        pending = base / "hello-seen"
        response = "\#(response)"

        def log(value):
            with (base / "bracket.log").open("a") as output:
                print(value, file=output)

        if args[5] == "get":
            post = pending.exists()
            log("get:post" if post else "get:pre")
            if post:
                pending.unlink()
                time.sleep(0.05)
                if response == "failed":
                    sys.exit(37)
                if response == "timeout":
                    time.sleep(30)
            sys.stdout.buffer.write((base / ("post" if post else "pod")).read_bytes())
            sys.exit(0)

        if args[5:14] != ["exec", "-i", "fusion-pod", "--container", "helper", "--",
                          "/fusion-remote-helper", "--container", "--root"] or len(args) != 15:
            sys.exit(42)
        log("exec")
        while header := sys.stdin.buffer.read(4):
            (size,) = struct.unpack(">I", header)
            frame = sys.stdin.buffer.read(size)
            opcode = frame[0]
            log("frame:" + str(opcode))
            if opcode == 1:
                pending.touch(exist_ok=False)
                payload = {"version": 3, "build": "\#(NativeSSHHelperPin.version)", "arch": "\#(helloArch)",
                           "root": args[-1], "capabilities": ["list", "stat", "read", "write", "trash", "checkpoints", "transactions", "gitConflict"],
                           "maxFrame": 65536, "maxRead": 32768, "maxFile": 4194304}
            else:
                payload = {"entries": []}
            reply = b"\x00" + frame[1:5] + json.dumps(payload).encode()
            sys.stdout.buffer.write(struct.pack(">I", len(reply)) + reply)
            sys.stdout.buffer.flush()
        """#
        try script.write(to: executable, atomically: false, encoding: .utf8)
    }
    func lastArguments() throws -> [String] {
        try String(contentsOf: directory.appendingPathComponent("argv"), encoding: .utf8)
            .split(separator: "\0", omittingEmptySubsequences: false).dropLast().map(String.init)
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}
