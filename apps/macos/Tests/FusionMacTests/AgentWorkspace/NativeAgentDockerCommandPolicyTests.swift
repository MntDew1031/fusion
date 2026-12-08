import Foundation
import XCTest
@testable import FusionMac

@MainActor
final class NativeAgentDockerCommandPolicyTests: XCTestCase {
    func testReadFamiliesPreserveExactArgumentsAndDoNotInventOwnershipFilters() throws {
        for command in ["docker ps -a", "docker images", "docker logs --tail 20 fixture", "docker inspect fixture",
                        "docker stats --no-stream fixture", "docker port fixture 8080/tcp"] {
            let request = try XCTUnwrap(NativeAgentDockerCommandPolicy.parse(command: command))
            XCTAssertEqual(request.operation, .readOnly, command)
            XCTAssertEqual(request.arguments, command.split(separator: " ").dropFirst().map(String.init))
            XCTAssertTrue(request.containerTargets.isEmpty)
        }
        let formatted = try XCTUnwrap(NativeAgentDockerCommandPolicy.parse(command: "docker ps --format '{{.ID}} {{.Names}}'"))
        XCTAssertEqual(formatted.arguments, ["ps", "--format", "{{.ID}} {{.Names}}"])
    }

    func testLifecycleExtractsEveryLiteralTargetForOwnershipVerification() throws {
        for action in ["stop", "start", "restart", "rm", "kill"] {
            let request = try XCTUnwrap(NativeAgentDockerCommandPolicy.parse(command: "docker \(action) fixture-a fixture-b"))
            XCTAssertEqual(request.operation, .lifecycle)
            XCTAssertEqual(request.containerTargets, ["fixture-a", "fixture-b"])
        }
        let request = try XCTUnwrap(NativeAgentDockerCommandPolicy.parse(command: "docker stop --timeout=10 fixture-a -s TERM fixture-b"))
        XCTAssertEqual(request.containerTargets, ["fixture-a", "fixture-b"])
    }

    func testSharedHardDenialsCannotBecomeDirectCommands() {
        for command in [
            "docker --host unix:///synthetic/daemon.sock ps", "docker -H unix:///synthetic/daemon.sock ps",
            "docker --context remote ps", "docker --config /synthetic/config ps", "docker login",
            "docker context use remote", "docker buildx build .", "docker plugin install fixture",
            "docker run --privileged fixture", "docker run --pid host fixture", "docker run --pid=host fixture",
            "docker run --network host fixture", "docker run --cap-add SYS_ADMIN fixture",
            "docker run -v /synthetic/private:/data fixture", "docker run --mount type=bind,source=/synthetic,target=/data fixture",
            "docker run --volumes-from fixture-a fixture", "docker run --env-file /synthetic/config fixture",
            "docker run --label fusion.owner=forged fixture",
            "docker run fixture sh", "docker run --env INHERIT_FROM_CLIENT fixture",
            "docker ps; echo fixture", "docker ps | cat", "docker logs $(fixture)", "docker ps\nversion",
            "docker ps --unknown", "docker stop", "docker stop -- fixture", "docker rm --link fixture",
            "docker compose --project-directory /synthetic up", "docker compose -p another down",
            "docker compose -f ../outside.yaml up", "docker compose -f - up", "docker compose run fixture",
            "docker compose down --remove-orphans", "docker compose up --build", "docker-compose up",
            "/usr/local/bin/docker ps",
        ] {
            XCTAssertThrowsError(try NativeAgentDockerCommandPolicy.parse(command: command), command)
        }
        XCTAssertNil(try NativeAgentDockerCommandPolicy.parse(command: "swift --version"))
        XCTAssertTrue(NativeAgentDockerCommandPolicy.recognizes(command: "docker build -t fixture ."))
        XCTAssertTrue(NativeAgentDockerCommandPolicy.recognizes(command: "'docker' ps"))
    }

    func testDirectRunHasOneFinalImageAndExplicitEnvironmentValues() throws {
        let request = try XCTUnwrap(NativeAgentDockerCommandPolicy.parse(command: "docker run --init --env 'APP_MODE=fixture value' --publish=127.0.0.1:8080:80 fixture/image:1"))
        XCTAssertEqual(request.operation, .direct)
        XCTAssertEqual(request.arguments.last, "fixture/image:1")
        XCTAssertTrue(request.arguments.contains("APP_MODE=fixture value"))
        XCTAssertThrowsError(try NativeAgentDockerCommandPolicy.parse(command: "docker run fixture --rm"))
    }

    func testDirectRunAcceptsOneValidExplicitContainerName() throws {
        for command in ["docker run --name X fixture/image:1",
                        "docker run --name fixture_api-1 fixture/image:1",
                        "docker run --name=fixture.api-1 fixture/image:1"] {
            let request = try XCTUnwrap(NativeAgentDockerCommandPolicy.parse(command: command))
            XCTAssertEqual(request.operation, .direct, command)
            XCTAssertEqual(request.arguments, command.split(separator: " ").dropFirst().map(String.init), command)
            XCTAssertEqual(request.arguments.last, "fixture/image:1", command)
        }
        for command in ["docker run --name fixture/image:1", "docker run --name= fixture/image:1",
                        "docker run --name .invalid fixture/image:1", "docker run --name -invalid fixture/image:1",
                        "docker run --name bad/name fixture/image:1", "docker run --name bad$name fixture/image:1",
                        "docker run --name first --name second fixture/image:1",
                        "docker run --name=first --name=second fixture/image:1"] {
            XCTAssertThrowsError(try NativeAgentDockerCommandPolicy.parse(command: command), command)
        }
    }

    func testPushAdmitsOneExplicitImageReferenceAndNeverAllTags() throws {
        let request = try XCTUnwrap(NativeAgentDockerCommandPolicy.parse(command: "docker push registry.invalid/fixture/image:1"))
        XCTAssertEqual(request.operation, .direct)
        XCTAssertEqual(request.arguments, ["push", "registry.invalid/fixture/image:1"])
        XCTAssertTrue(request.containerTargets.isEmpty)
        XCTAssertNil(request.execTargetArgumentIndex)
        for command in ["docker push", "docker push --all-tags fixture/image", "docker push -a fixture/image",
                        "docker push fixture/image:1 fixture/image:2", "docker push --config /synthetic fixture/image"] {
            XCTAssertThrowsError(try NativeAgentDockerCommandPolicy.parse(command: command), command)
        }
    }

    func testExecIdentifiesOnlyContainerOperandAndPreservesCommandSuffixExactly() throws {
        let request = try XCTUnwrap(NativeAgentDockerCommandPolicy.parse(command:
            "docker exec --user=1000 -w /app --env 'APP_MODE=fixture value' -i fixture-container /usr/bin/printf '%s' --privileged fixture-container"))
        XCTAssertEqual(request.operation, .direct)
        XCTAssertEqual(request.containerTargets, ["fixture-container"])
        let targetIndex = try XCTUnwrap(request.execTargetArgumentIndex)
        XCTAssertEqual(request.arguments[targetIndex], "fixture-container")
        XCTAssertEqual(Array(request.arguments.dropFirst(targetIndex + 1)),
                       ["/usr/bin/printf", "%s", "--privileged", "fixture-container"])
        XCTAssertTrue(request.arguments.contains("APP_MODE=fixture value"))
        let simple = try XCTUnwrap(NativeAgentDockerCommandPolicy.parse(command: "docker exec fixture-container /bin/true"))
        XCTAssertEqual(simple.execTargetArgumentIndex, 1)
        XCTAssertThrowsError(try NativeAgentDockerCommandPolicy.parse(command: "docker exec -e EMPTY= fixture-container /bin/true"))
    }

    func testExecRejectsPrivilegeAndClientFileOptionsBeforeTarget() {
        for command in ["docker exec fixture", "docker exec --privileged fixture /bin/true",
                        "docker exec --env-file fixture.env fixture /bin/true", "docker exec -e INHERIT fixture /bin/true",
                        "docker exec --env=INHERIT fixture /bin/true", "docker exec --env=1BAD=value fixture /bin/true",
                        "docker exec --env==value fixture /bin/true", "docker exec --context=remote fixture /bin/true",
                        "docker exec --env=APP_MODE=se://synthetic/fixture fixture /bin/true",
                        "docker exec --env=APP_MODE=op://synthetic/fixture fixture /bin/true",
                        "docker exec --user --privileged fixture /bin/true", "docker exec -- fixture /bin/true",
                        "docker exec fixture --privileged", "docker exec -it fixture /bin/true",
                        "docker container prune"] {
            XCTAssertThrowsError(try NativeAgentDockerCommandPolicy.parse(command: command), command)
        }
    }

    func testPruneSealsNoninteractiveArgumentsWithoutAutomaticApproval() throws {
        let cases: [(String, [String])] = [
            ("docker volume prune", ["volume", "prune", "--force"]),
            ("docker network prune -f --filter until=1h", ["network", "prune", "-f", "--filter", "until=1h"]),
            ("docker system prune --all --volumes", ["system", "prune", "--all", "--volumes", "--force"]),
        ]
        for (input, expected) in cases {
            let prepared = try XCTUnwrap(NativeAgentDockerCommandPolicy.parse(command: input))
            XCTAssertEqual(prepared.operation, .direct)
            XCTAssertEqual(prepared.arguments, expected)
            let review = NativeAgentDockerActionReview(id: UUID(), kind: .direct, command: input,
                workingDirectory: ".", timeoutSeconds: 20, image: "", hostPort: nil, containerPort: nil,
                hostAddress: nil, arguments: prepared.arguments)
            XCTAssertTrue(review.requiresApproval(in: .askForApproval))
            XCTAssertTrue(review.requiresApproval(in: .approveForMe))
            XCTAssertFalse(review.requiresApproval(in: .fullAccess))
        }
        for input in ["docker volume prune --unknown", "docker network prune --all",
                      "docker system prune trailing-name", "docker system prune --filter driver=custom"] {
            XCTAssertThrowsError(try NativeAgentDockerCommandPolicy.parse(command: input))
        }
    }

    func testCredentialReferenceEnvironmentValuesAreNeverLiteralDaemonInputs() throws {
        for value in ["", "se://synthetic/fixture", "op://synthetic/fixture"] {
            XCTAssertThrowsError(try NativeAgentDockerCommandPolicy.parse(command: "docker run --env APP_MODE=\(value) fixture/image"))
            var configuration = ordinaryCompose()
            var services = try XCTUnwrap(configuration["services"] as? [String: Any])
            var web = try XCTUnwrap(services["web"] as? [String: Any])
            web["environment"] = ["APP_MODE": value]; services["web"] = web; configuration["services"] = services
            XCTAssertThrowsError(try validateCompose(configuration))
        }
        XCTAssertFalse(NativeAgentDockerCommandPolicy.safeEnvironmentAssignment("APP_MODE="))
        XCTAssertTrue(NativeAgentDockerCommandPolicy.safeEnvironmentAssignment("APP_MODE=fixture"))
    }

    func testComposeRecordsOnlyProjectFilesAndExactActionArguments() throws {
        let request = try XCTUnwrap(NativeAgentDockerCommandPolicy.parse(command: "docker compose -f 'config/fixture stack.yaml' --file=overrides.json up --detach web"))
        let compose = try XCTUnwrap(request.compose)
        XCTAssertEqual(compose.filePaths, ["config/fixture stack.yaml", "overrides.json"])
        XCTAssertEqual(compose.arguments, ["up", "--detach", "web"])
        XCTAssertEqual(compose.serviceTargets, ["web"])
    }

    func testNormalizedComposeAllowsSmallImageOnlyStackAndClassifiesPublicPorts() throws {
        var configuration = ordinaryCompose()
        XCTAssertTrue(try validateCompose(configuration).automaticallyApprovable)
        var services = try XCTUnwrap(configuration["services"] as? [String: Any])
        var web = try XCTUnwrap(services["web"] as? [String: Any])
        web["ports"] = [["target": 80, "published": "8080", "host_ip": "0.0.0.0", "protocol": "tcp", "mode": "ingress"]]
        services["web"] = web; configuration["services"] = services
        XCTAssertFalse(try validateCompose(configuration).automaticallyApprovable)
    }

    func testNormalizedComposeRejectsPrivilegesNamespacesAndAllUnfrozenHostInputs() throws {
        let denied: [(String, Any)] = [
            ("privileged", true), ("pid", "host"), ("ipc", "service:other"), ("network_mode", "host"),
            ("cap_add", ["SYS_ADMIN"]), ("devices", ["/synthetic/device:/dev/fixture"]),
            ("volumes", [["type": "bind", "source": "/synthetic/private", "target": "/data"]]),
            ("volumes", [["type": "volume", "source": "existing", "target": "/data"]]),
            ("build", ["context": "."]), ("env_file", ["fixture.env"]), ("extends", ["file": "other.yaml"]),
            ("secrets", ["fixture"]), ("configs", ["fixture"]), ("use_api_socket", true),
            ("post_start", [["command": "fixture", "privileged": true]]),
            ("labels", ["fusion.owner": "forged"]), ("environment", ["INHERITED": NSNull()]),
            ("command", "echo $SECOND_INTERPOLATION"),
        ]
        for (key, value) in denied {
            var configuration = ordinaryCompose()
            var services = try XCTUnwrap(configuration["services"] as? [String: Any])
            var web = try XCTUnwrap(services["web"] as? [String: Any])
            web[key] = value; services["web"] = web; configuration["services"] = services
            XCTAssertThrowsError(try validateCompose(configuration), key)
        }
        for key in ["volumes", "configs", "secrets", "include"] {
            var configuration = ordinaryCompose(); configuration[key] = [:]
            XCTAssertThrowsError(try validateCompose(configuration), key)
        }
        let networks: [[String: Any]] = [["external": true], ["driver": "host"], ["driver_opts": ["fixture": "value"]]]
        for network in networks {
            var configuration = ordinaryCompose(); configuration["networks"] = ["default": network]
            XCTAssertThrowsError(try validateCompose(configuration))
        }
    }

    func testComposeFileSymlinkCannotEscapeProjectOrProtectedRoots() throws {
        let fixture = URL(fileURLWithPath: "/private/tmp/FusionDockerPolicyPaths-" + UUID().uuidString)
        let project = fixture.appendingPathComponent("project")
        let outside = fixture.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        try Data("{}".utf8).write(to: outside.appendingPathComponent("compose.json"))
        try FileManager.default.createSymbolicLink(at: project.appendingPathComponent("compose.json"), withDestinationURL: outside.appendingPathComponent("compose.json"))
        let request = try XCTUnwrap(NativeAgentDockerCommandPolicy.parse(command: "docker compose -f compose.json up"))
        XCTAssertThrowsError(try NativeAgentDockerCommandPolicy.validate(request: request, projectRoot: project,
            workingDirectory: project, protectedPaths: .init(protectedRoots: [outside])))
        XCTAssertThrowsError(try NativeAgentDockerCommandPolicy.validate(request: request, projectRoot: project,
            workingDirectory: project, protectedPaths: .init(protectedRoots: [])))
    }

    private func ordinaryCompose() -> [String: Any] {
        ["name": "fixture", "services": ["web": ["image": "fixture/image:1", "init": true,
          "environment": ["APP_MODE": "fixture"], "ports": [["target": 80, "published": "8080", "host_ip": "127.0.0.1", "protocol": "tcp"]],
          "networks": ["default": NSNull()]]], "networks": ["default": ["name": "fixture_default"]]]
    }

    private func validateCompose(_ configuration: [String: Any]) throws -> NativeAgentDockerCommandPolicy.ComposeValidation {
        let root = URL(fileURLWithPath: "/private/tmp/SyntheticDockerProject")
        return try NativeAgentDockerCommandPolicy.validateComposeConfiguration(JSONSerialization.data(withJSONObject: configuration),
            projectRoot: root, workingDirectory: root, protectedPaths: .init(protectedRoots: []))
    }

    func testReadQueryReachesExactArgvReviewWithoutLaunchingDocker() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/FusionDockerPolicy-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let host = try NativeAgentDockerActionHost(rootURL: root, grantID: UUID().uuidString.lowercased(),
            protectedPaths: .init(protectedRoots: []),
            configuration: .testing(executableURL: URL(fileURLWithPath: "/nonexistent/synthetic-docker"),
                                    snapshotRoot: root.appendingPathComponent("snapshots")))
        let prepared = try await host.prepare(command: "docker ps --all --no-trunc")
        let review = try XCTUnwrap(prepared)
        XCTAssertEqual(review.arguments, ["ps", "--all", "--no-trunc"])
        XCTAssertTrue(review.requiresApproval(in: .askForApproval))
        XCTAssertFalse(review.requiresApproval(in: .approveForMe))
        XCTAssertFalse(review.requiresApproval(in: .fullAccess))
        await host.cancelPending(reviewID: review.id)
    }
}
