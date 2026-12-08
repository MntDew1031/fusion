import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeAgentDockerTransportTests: XCTestCase {
    func testOwnershipTokenSurvivesVolumeDeviceRebindButNotProjectReplacement() throws {
        let volume = UUID()
        let before = try ProjectFileIdentity(bytes: Data([1, 2, 3]))
        let after = try ProjectFileIdentity(bytes: Data([1, 9, 3]))
        let token = NativeAgentDockerProjectOwnership.token(volumeUUID: volume, inode: 123, generation: 1, runtimeIdentity: before)
        XCTAssertEqual(token, NativeAgentDockerProjectOwnership.token(volumeUUID: volume, inode: 123, generation: 1, runtimeIdentity: after))
        XCTAssertNotEqual(token, NativeAgentDockerProjectOwnership.token(volumeUUID: volume, inode: 124, generation: 1, runtimeIdentity: after))
        XCTAssertNotEqual(token, NativeAgentDockerProjectOwnership.token(volumeUUID: volume, inode: 123, generation: 2, runtimeIdentity: after))
        XCTAssertNotEqual(NativeAgentDockerProjectOwnership.token(volumeUUID: nil, inode: 123, generation: 1, runtimeIdentity: before),
                          NativeAgentDockerProjectOwnership.token(volumeUUID: nil, inode: 123, generation: 1, runtimeIdentity: after))
    }

    func testDockerGrantExcludesApplicationAndCredentialRootsIncludingAncestorsAndAliases() throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        let app = fixture.root.appendingPathComponent("Fusion.app")
        let credentials = fixture.root.appendingPathComponent("synthetic-credentials")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: credentials, withIntermediateDirectories: false)
        let alias = fixture.root.appendingPathComponent("application-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: app)
        let protected = NativeAgentProtectedPaths(protectedRoots: [credentials], applicationWriteRoots: [app])
        for denied in [app, credentials, fixture.root, alias] {
            XCTAssertThrowsError(try NativeAgentDockerActionHost(rootURL: denied, grantID: UUID().uuidString.lowercased(),
                protectedPaths: protected, configuration: .testing(executableURL: fixture.executable,
                                                                   snapshotRoot: fixture.root.appendingPathComponent("snapshots"))))
        }
        XCTAssertNoThrow(try NativeAgentDockerActionHost(rootURL: fixture.project, grantID: UUID().uuidString.lowercased(),
            protectedPaths: protected, configuration: .testing(executableURL: fixture.executable,
                                                               snapshotRoot: fixture.root.appendingPathComponent("snapshots"))))
    }

    func testProductionNormalizerProtectionFitsBoundedTransportArguments() throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        let protected = NativeAgentDockerActionHost.protectedScope(from: .fusionPrivateStorage)
        let arguments = try NativeAgentDockerNormalizationSandbox.arguments(executablePath: fixture.executable.path,
            workspace: fixture.project, scratch: fixture.root, deniedPaths: protected.sandboxDeniedPaths,
            dockerArguments: ["compose", "--project-name", "fusion-fixture", "--project-directory", fixture.project.path,
                              "--env-file", "/dev/null", "--file", fixture.project.appendingPathComponent("compose.yaml").path,
                              "config", "--format", "json", "--no-env-resolution"])
        XCTAssertLessThanOrEqual(arguments.count, 128, "Production protection must not exceed NativeOwnedReadProcess admission")
        XCTAssertTrue(arguments.allSatisfy { $0.utf8.count <= 4096 })
        let profileIndex = try XCTUnwrap(arguments.firstIndex(of: "-f"))
        let profile = try String(contentsOfFile: arguments[profileIndex + 1], encoding: .utf8)
        let values = arguments.filter { $0.hasPrefix("PROTECTED_") }.compactMap { value -> String? in
            guard let separator = value.firstIndex(of: "=") else { return nil }
            return String(value[value.index(after: separator)...])
        }
        for path in protected.sandboxDeniedPaths {
            if values.contains(path) { continue }
            let prefix = "/System/Volumes/Data"
            XCTAssertTrue(path.hasPrefix(prefix + "/"))
            XCTAssertTrue(values.contains(String(path.dropFirst(prefix.count))))
            XCTAssertTrue(profile.contains("(string-append \"/System/Volumes/Data\""))
        }
    }

    func testRunPinsStableProjectOwnershipLabelBeforeReview() async throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        let first = try fixture.host()
        let second = try fixture.host()
        let preparedA = try await first.prepare(command: "docker run -p 127.0.0.1:8000:8080 fixture/image")
        let a = try XCTUnwrap(preparedA)
        let preparedB = try await second.prepare(command: "docker run -p 127.0.0.1:8000:8080 fixture/image")
        let b = try XCTUnwrap(preparedB)
        let indexA = try XCTUnwrap(a.arguments.firstIndex(of: "--label"), "Every created container needs project ownership")
        let indexB = try XCTUnwrap(b.arguments.firstIndex(of: "--label"))
        XCTAssertTrue(a.arguments[indexA + 1].hasPrefix("com.fusion.project="))
        XCTAssertEqual(a.arguments[indexA + 1], b.arguments[indexB + 1], "Ownership must survive a new grant")
        await first.cancelPending(reviewID: a.id)
        await second.cancelPending(reviewID: b.id)
    }

    func testCLIOutputStreamsBeforeProcessCompletion() async throws {
        let fixture = try Fixture(script: "#!/bin/sh\nprintf 'first-chunk\\n'\n/bin/sleep 1\nprintf 'last-chunk\\n'\n")
        defer { fixture.trash() }
        let host = try fixture.host()
        let prepared = try await host.prepare(command: "docker run -p 127.0.0.1:8000:8080 fixture/image")
        let review = try XCTUnwrap(prepared)
        let fence = try NativeWorkspacePublicationFence(grantID: host.grantID)
        let chunks = Chunks()
        let start = Date()
        let outcome = await host.executeWithSettlement(reviewID: review.id, authorization: fence) { chunks.append($0) }
        XCTAssertTrue(outcome.result.success, outcome.result.output)
        let values = chunks.values
        XCTAssertGreaterThanOrEqual(values.count, 2, "Output must arrive while the client is running")
        XCTAssertLessThan(try XCTUnwrap(values.first).0.timeIntervalSince(start), 0.8)
        XCTAssertEqual(values.map(\.1).joined(), "first-chunk\nlast-chunk\n")
    }

    func testRunRequiresSafeLocalImageMetadataAndNeverImplicitlyPulls() async throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        let host = try fixture.host()
        for response in [#"{"id":"sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","unsafeEnvironment":true}"#,
                         #"{"id":"sha256:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"}"#,
                         #"{"id":"mutable-tag","unsafeEnvironment":false}"#] {
            let script = "#!/bin/sh\nprintf '%s\\n' '\(response)'\n"
            try Data(script.utf8).write(to: fixture.executable)
            do {
                _ = try await host.prepare(command: "docker run -p 127.0.0.1:8000:8080 fixture/image")
                XCTFail("Unsafe or unpinned image reached review")
            } catch { }
        }
        try fixture.replaceScript("#!/bin/sh\nprintf '%s\\n' \"$@\"\n")
        let prepared = try await host.prepare(command: "docker run -p 127.0.0.1:8000:8080 fixture/image")
        let review = try XCTUnwrap(prepared)
        XCTAssertEqual(review.arguments.last, Fixture.imageID)
        let pull = try XCTUnwrap(review.arguments.firstIndex(of: "--pull"))
        XCTAssertEqual(review.arguments[pull + 1], "never")
        let fence = try NativeWorkspacePublicationFence(grantID: host.grantID)
        let result = await host.execute(reviewID: review.id, authorization: fence)
        XCTAssertTrue(result.success, result.output)
        XCTAssertTrue(result.output.contains(Fixture.imageID))
    }

    func testBuildRefusesExplicitDockerfileSecretEngineReferences() async throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        try Data("FROM scratch\nENV TOKEN=se://synthetic/unavailable\n".utf8)
            .write(to: fixture.project.appendingPathComponent("Dockerfile"))
        let host = try fixture.host()
        do {
            _ = try await host.prepare(command: "docker build -t fixture/image .")
            XCTFail("Explicit secret-engine Dockerfile reference was admitted")
        } catch { }
    }

    func testPinnedFakeSocketNeverInheritsEndpointOrCredentialSettings() async throws {
        let fixture = try Fixture(script: "#!/bin/sh\nprintf 'HOST=%s\\nCONFIG=%s\\n' \"$DOCKER_HOST\" \"$DOCKER_CONFIG\"\n")
        defer { fixture.trash() }
        let fakeSocket = fixture.root.appendingPathComponent("owned-fake.sock")
        let host = try NativeAgentDockerActionHost(rootURL: fixture.project, grantID: UUID().uuidString.lowercased(),
            configuration: .testing(executableURL: fixture.executable, snapshotRoot: fixture.root.appendingPathComponent("snapshots"),
                                    daemonSocketURL: fakeSocket))
        let prepared = try await host.prepare(command: "docker ps")
        let review = try XCTUnwrap(prepared)
        let fence = try NativeWorkspacePublicationFence(grantID: host.grantID)
        let outcome = await host.executeWithSettlement(reviewID: review.id, authorization: fence)
        let receipt = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(outcome.result.output.utf8)) as? [String: Any])
        XCTAssertTrue(outcome.result.success, outcome.result.output)
        XCTAssertTrue((receipt["output"] as? String ?? "").contains("HOST=unix://" + fakeSocket.path))
    }

    func testLifecyclePinsCanonicalContainerIDAndReviewsOtherOwnership() async throws {
        let id = String(repeating: "a", count: 64)
        let fixture = try Fixture(script: "#!/bin/sh\nif [ \"$1\" = container ]; then\n  printf '{\"id\":\"\(id)\",\"owner\":\"'; /bin/cat owner; printf '\"}\\n'\nelse\n  printf '%s\\n' \"$@\"\nfi\n")
        defer { fixture.trash() }
        let host = try fixture.host()
        let owner = try await ownershipToken(host)
        let ownerURL = fixture.project.appendingPathComponent("owner")
        try Data(owner.utf8).write(to: ownerURL)
        let prepared = try await host.prepare(command: "docker stop mutable-name")
        let review = try XCTUnwrap(prepared)
        XCTAssertEqual(review.arguments, ["stop", id])
        XCTAssertFalse(review.requiresApproval(in: .approveForMe))
        // Changing a name's future lookup cannot substitute the approved ID.
        try Data("another-project".utf8).write(to: ownerURL)
        let fence = try NativeWorkspacePublicationFence(grantID: host.grantID)
        let result = await host.execute(reviewID: review.id, authorization: fence)
        XCTAssertTrue(result.success, result.output)
        XCTAssertTrue(result.output.contains(id))
        let unownedPrepared = try await host.prepare(command: "docker stop mutable-name")
        let unowned = try XCTUnwrap(unownedPrepared)
        XCTAssertEqual(unowned.arguments, ["stop", id])
        XCTAssertTrue(unowned.requiresApproval(in: .askForApproval))
        XCTAssertTrue(unowned.requiresApproval(in: .approveForMe))
        XCTAssertFalse(unowned.requiresApproval(in: .fullAccess))
        await host.cancelPending(reviewID: unowned.id)
    }

    func testExecPinsContainerBeforeReviewAndPushRetainsExplicitImageReference() async throws {
        let id = String(repeating: "c", count: 64)
        let metadata: [String: Any] = ["id": id, "owner": NSNull(), "privileged": false, "unsafeEnvironment": false,
            "pidMode": "", "networkMode": "bridge", "ipcMode": "private", "usernsMode": "",
            "mountCount": 0, "bindCount": 0, "volumesFromCount": 0, "deviceCount": 0,
            "deviceRequestCount": 0, "capAddCount": 0, "securityOptCount": 0, "bindings": [:]]
        let fixture = try Fixture(script: "#!/bin/sh\n/bin/cat metadata.json\n")
        defer { fixture.trash() }
        try JSONSerialization.data(withJSONObject: metadata).write(to: fixture.project.appendingPathComponent("metadata.json"))
        let host = try fixture.host()
        let execPrepared = try await host.prepare(command: "docker exec --env MODE=test mutable-name /bin/echo 'two words'")
        let exec = try XCTUnwrap(execPrepared)
        XCTAssertEqual(exec.arguments, ["exec", "--env", "MODE=test", id, "/bin/echo", "two words"])
        XCTAssertTrue(exec.requiresApproval(in: .askForApproval))
        XCTAssertTrue(exec.requiresApproval(in: .approveForMe))
        XCTAssertFalse(exec.requiresApproval(in: .fullAccess))
        await host.cancelPending(reviewID: exec.id)
        let pushPrepared = try await host.prepare(command: "docker push registry.invalid/team/image:reviewed")
        let push = try XCTUnwrap(pushPrepared)
        XCTAssertEqual(push.arguments, ["push", "registry.invalid/team/image:reviewed"])
        XCTAssertTrue(push.requiresApproval(in: .approveForMe))
        await host.cancelPending(reviewID: push.id)
    }

    func testExtendedDetachedRunReportsExternalContainerAndResourceName() async throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        let host = try fixture.host()
        let prepared = try await host.prepare(command: "docker run --init fixture/image")
        let review = try XCTUnwrap(prepared)
        XCTAssertEqual(review.kind, .direct)
        let nameIndex = try XCTUnwrap(review.arguments.firstIndex(of: "--name"))
        let fence = try NativeWorkspacePublicationFence(grantID: host.grantID)
        let result = await host.execute(reviewID: review.id, authorization: fence)
        let receipt = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(receipt["externalEffect"] as? String, "present")
        XCTAssertEqual(receipt["resourceName"] as? String, review.arguments[nameIndex + 1])
    }

    func testCLIUsesReviewedWorkingDirectoryDescriptor() async throws {
        let fixture = try Fixture(script: "#!/bin/sh\n/bin/pwd\n")
        defer { fixture.trash() }
        let subdirectory = fixture.project.appendingPathComponent("subdirectory")
        try FileManager.default.createDirectory(at: subdirectory, withIntermediateDirectories: false)
        let host = try fixture.host()
        let prepared = try await host.prepare(command: "docker ps", workingDirectory: "subdirectory")
        let review = try XCTUnwrap(prepared)
        let fence = try NativeWorkspacePublicationFence(grantID: host.grantID)
        let result = await host.execute(reviewID: review.id, authorization: fence)
        let receipt = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any])
        XCTAssertTrue(result.success, result.output)
        XCTAssertEqual(receipt["output"] as? String, subdirectory.path + "\n")
    }

    func testMatchingLabelCannotStartPrivilegedOrMountedContainer() async throws {
        for unsafe in ["privileged", "mountCount", "deviceCount", "unsafeEnvironment"] {
            let id = String(repeating: "b", count: 64)
            let fixture = try Fixture()
            defer { fixture.trash() }
            let host = try fixture.host()
            let owner = try await ownershipToken(host)
            var metadata: [String: Any] = ["id": id, "owner": owner, "privileged": false, "unsafeEnvironment": false,
                "pidMode": "", "networkMode": "bridge", "ipcMode": "private", "usernsMode": "",
                "mountCount": 0, "bindCount": 0, "volumesFromCount": 0, "deviceCount": 0,
                "deviceRequestCount": 0, "capAddCount": 0, "securityOptCount": 0, "bindings": [:]]
            metadata[unsafe] = ["privileged", "unsafeEnvironment"].contains(unsafe) ? true : 1
            try JSONSerialization.data(withJSONObject: metadata).write(to: fixture.project.appendingPathComponent("metadata.json"))
            try fixture.replaceScript("#!/bin/sh\n/bin/cat metadata.json\n")
            do {
                _ = try await host.prepare(command: "docker start previous")
                XCTFail("Unsafe effective container configuration reached review: \(unsafe)")
            } catch { }
        }
    }

    func testComposeFreezesNormalizedConfigurationAndForcesNamespaceAndLabels() async throws {
        let fixture = try Fixture(script: "#!/bin/sh\nif [ \"$1\" = compose ]; then /bin/cat normalized.json; fi\n")
        defer { fixture.trash() }
        try Data("services: {}\n".utf8).write(to: fixture.project.appendingPathComponent("compose.yaml"))
        try Data(#"{"name":"untrusted","services":{"web":{"image":"fixture/image"}},"networks":{"default":{"name":"untrusted-default"}}}"#.utf8)
            .write(to: fixture.project.appendingPathComponent("normalized.json"))
        let host = try fixture.host()
        let owner = try await ownershipToken(host)
        let prepared = try await host.prepare(command: "docker compose up -d")
        let review = try XCTUnwrap(prepared)
        let fileIndex = try XCTUnwrap(review.arguments.firstIndex(of: "--file"))
        let frozen = URL(fileURLWithPath: review.arguments[fileIndex + 1])
        let data = try Data(contentsOf: frozen)
        let document = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let namespace = "fusion-" + owner
        XCTAssertEqual(document["name"] as? String, namespace)
        let services = try XCTUnwrap(document["services"] as? [String: [String: Any]])
        XCTAssertEqual((services["web"]?["labels"] as? [String: String])?["com.fusion.project"], owner)
        XCTAssertEqual(services["web"]?["image"] as? String, Fixture.imageID)
        XCTAssertEqual(services["web"]?["pull_policy"] as? String, "never")
        let networks = try XCTUnwrap(document["networks"] as? [String: [String: Any]])
        XCTAssertEqual(networks["default"]?["name"] as? String, namespace + "_default")
        try Data("changed after review".utf8).write(to: fixture.project.appendingPathComponent("compose.yaml"))
        XCTAssertEqual(try Data(contentsOf: frozen), data)
        XCTAssertFalse(review.requiresApproval(in: .approveForMe))
        await host.cancelPending(reviewID: review.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: frozen.path))
    }

    func testComposeActualBindingRiskCannotDisappearBetweenReviewAndLaunch() async throws {
        let id = String(repeating: "d", count: 64)
        let fixture = try Fixture(script: """
        #!/bin/sh
        case "$1" in
        compose) /bin/cat normalized.json ;;
        ps) /bin/cat container-id ;;
        container) /bin/cat metadata.json ;;
        esac
        """)
        defer { fixture.trash() }
        try Data("services: {}\n".utf8).write(to: fixture.project.appendingPathComponent("compose.yaml"))
        try Data(#"{"services":{"web":{"image":"fixture/image","ports":[{"target":8080,"published":"8000","host_ip":"127.0.0.1"}]}}}"#.utf8)
            .write(to: fixture.project.appendingPathComponent("normalized.json"))
        try Data(id.utf8).write(to: fixture.project.appendingPathComponent("container-id"))
        let host = try fixture.host()
        let owner = try await ownershipToken(host)
        var metadata: [String: Any] = ["id": id, "owner": owner, "privileged": false, "unsafeEnvironment": false,
            "pidMode": "", "networkMode": "bridge", "ipcMode": "private", "usernsMode": "",
            "mountCount": 0, "bindCount": 0, "volumesFromCount": 0, "deviceCount": 0,
            "deviceRequestCount": 0, "capAddCount": 0, "securityOptCount": 0,
            "bindings": ["8080/tcp": [["HostIp": "0.0.0.0", "HostPort": "8000"]]]]
        let metadataURL = fixture.project.appendingPathComponent("metadata.json")
        try JSONSerialization.data(withJSONObject: metadata).write(to: metadataURL)
        let broadPrepared = try await host.prepare(command: "docker compose up -d")
        let broad = try XCTUnwrap(broadPrepared)
        XCTAssertTrue(broad.requiresApproval(in: .approveForMe), "Desired loopback config cannot hide broader existing binding")
        await host.cancelPending(reviewID: broad.id)
        metadata["bindings"] = ["8080/tcp": [["HostIp": "127.0.0.1", "HostPort": "8000"]]]
        try JSONSerialization.data(withJSONObject: metadata).write(to: metadataURL)
        let safePrepared = try await host.prepare(command: "docker compose up -d")
        let safe = try XCTUnwrap(safePrepared)
        XCTAssertFalse(safe.requiresApproval(in: .approveForMe))
        metadata["bindings"] = ["8080/tcp": [["HostIp": "0.0.0.0", "HostPort": "8000"]]]
        try JSONSerialization.data(withJSONObject: metadata).write(to: metadataURL)
        let fence = try NativeWorkspacePublicationFence(grantID: host.grantID)
        let result = await host.execute(reviewID: safe.id, authorization: fence)
        XCTAssertFalse(result.success)
        XCTAssertTrue(result.output.contains("notLaunched"))
    }

    func testReviewDisplayEscapesWhitespaceAndEmbeddedQuotesWithoutChangingArgv() async throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        let host = try fixture.host()
        let prepared = try await host.prepare(command: "docker ps --format \"a'b c\"")
        let review = try XCTUnwrap(prepared)
        XCTAssertEqual(review.arguments, ["ps", "--format", "a'b c"])
        XCTAssertTrue(review.command.hasSuffix("ps --format 'a'\\''b c'"), review.command)
        await host.cancelPending(reviewID: review.id)
    }

    func testComposeNormalizerCannotReadOutsideFixtureOrWriteProject() async throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        let outside = fixture.root.appendingPathComponent("outside-benign.txt")
        try Data("fixture-marker".utf8).write(to: outside)
        try Data("services: {}\n".utf8).write(to: fixture.project.appendingPathComponent("compose.yaml"))
        let script = """
        #!/bin/sh
        if [ "$1" != compose ]; then exit 0; fi
        if /bin/cat '\(outside.path)' >/dev/null 2>/dev/null; then exit 31; fi
        if /usr/bin/touch forbidden-write 2>/dev/null; then exit 32; fi
        printf '%s\\n' '{"services":{"web":{"image":"fixture/image"}}}'
        """
        try fixture.replaceScript(script)
        let host = try fixture.host()
        let prepared = try await host.prepare(command: "docker compose up -d")
        let review = try XCTUnwrap(prepared)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.project.appendingPathComponent("forbidden-write").path))
        await host.cancelPending(reviewID: review.id)
    }

    func testCancellationSettlesOwnedCLIProcessGroupWithoutClaimingContainerCleanup() async throws {
        let fixture = try Fixture(script: """
        #!/bin/sh
        (trap '' TERM; while :; do /bin/sleep 1; done) &
        printf '%s' "$!" > fixture-child.pid
        printf 'owned-child-ready\\n'
        wait
        """)
        defer { fixture.trash() }
        let host = try fixture.host()
        let prepared = try await host.prepare(command: "docker run -p 127.0.0.1:8000:8080 fixture/image")
        let review = try XCTUnwrap(prepared)
        let fence = try NativeWorkspacePublicationFence(grantID: host.grantID)
        let execution = Task { await host.executeWithSettlement(reviewID: review.id, authorization: fence) }
        let marker = fixture.project.appendingPathComponent("fixture-child.pid")
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: marker.path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let pid = try XCTUnwrap(Int32(try String(contentsOf: marker, encoding: .utf8)))
        execution.cancel()
        let outcome = await execution.value
        XCTAssertEqual(outcome.settlement.state, .confirmed, outcome.result.output)
        let receipt = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(outcome.result.output.utf8)) as? [String: Any])
        XCTAssertEqual(receipt["cancelled"] as? Bool, true)
        XCTAssertEqual(receipt["externalEffect"] as? String, "unknown")
        XCTAssertTrue((receipt["message"] as? String ?? "").contains("containers may remain"))
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let observed = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        XCTAssertTrue(observed != size || info.pbi_status == UInt32(SZOMB), "Owned CLI descendant remained live")
    }

    private func ownershipToken(_ host: NativeAgentDockerActionHost) async throws -> String {
        let prepared = try await host.prepare(command: "docker run -p 127.0.0.1:8000:8080 fixture/image")
        let review = try XCTUnwrap(prepared)
        let index = try XCTUnwrap(review.arguments.firstIndex(of: "--label"))
        let token = String(review.arguments[index + 1].dropFirst("com.fusion.project=".count))
        await host.cancelPending(reviewID: review.id)
        return token
    }

    private final class Chunks: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [(Date, String)] = []
        func append(_ text: String) { lock.withLock { storage.append((Date(), text)) } }
        var values: [(Date, String)] { lock.withLock { storage } }
    }

    private struct Fixture {
        let root: URL
        let project: URL
        let executable: URL
        init(script: String = "#!/bin/sh\nexit 0\n") throws {
            root = URL(fileURLWithPath: "/private/tmp/FusionDockerTransport-" + UUID().uuidString, isDirectory: true)
            project = root.appendingPathComponent("project")
            executable = root.appendingPathComponent("synthetic-docker")
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            try Data(Self.withSafeImageProbe(script).utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }
        static let imageID = "sha256:" + String(repeating: "e", count: 64)
        static func withSafeImageProbe(_ script: String) -> String {
            let body = script.hasPrefix("#!/bin/sh\n") ? String(script.dropFirst("#!/bin/sh\n".count)) : script
            return "#!/bin/sh\nif [ \"$1\" = image ] && [ \"$2\" = inspect ]; then printf '%s\\n' '{\"id\":\"\(imageID)\",\"unsafeEnvironment\":false}'; exit 0; fi\n" + body
        }
        func replaceScript(_ script: String) throws {
            try Data(Self.withSafeImageProbe(script).utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }
        func host() throws -> NativeAgentDockerActionHost {
            try NativeAgentDockerActionHost(rootURL: project, grantID: UUID().uuidString.lowercased(),
                configuration: .testing(executableURL: executable, snapshotRoot: root.appendingPathComponent("snapshots")))
        }
        func trash() { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
    }
}
