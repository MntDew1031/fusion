import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeAgentDockerAccessModeTests: XCTestCase {
    func testAskReviewsTheExactReadCommand() async throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        let prepared = try await fixture.host.prepare(command: "docker logs --tail 5 named-container")
        let review = try XCTUnwrap(prepared)
        XCTAssertTrue(review.requiresApproval(in: .askForApproval))
        XCTAssertEqual(review.arguments, ["logs", "--tail", "5", "named-container"])
    }

    func testApproveForMeRunsTheProjectsOwnStopAndReviewsAnUnlabelledStop() async throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        try await fixture.setProjectLabel()
        let owned = try await fixture.host.prepare(command: "docker stop fixture-owned", approvalMode: .approveForMe)
        let ownedReview = try XCTUnwrap(owned)
        XCTAssertFalse(ownedReview.requiresApproval(in: .approveForMe))
        XCTAssertEqual(ownedReview.arguments, ["stop", fixture.ownedID])
        let fence = try NativeWorkspacePublicationFence(grantID: fixture.host.grantID)
        let result = await fixture.host.execute(reviewID: ownedReview.id, authorization: fence)
        XCTAssertTrue(result.success, result.output)
        XCTAssertTrue(result.output.contains("stopped " + fixture.ownedID))
        let duplicate = await fixture.host.execute(reviewID: ownedReview.id, authorization: fence)
        XCTAssertFalse(duplicate.success)
        let unlabelled = try await fixture.host.prepare(command: "docker stop fixture-unlabelled", approvalMode: .approveForMe)
        let review = try XCTUnwrap(unlabelled)
        XCTAssertTrue(review.requiresApproval(in: .approveForMe))
        XCTAssertEqual(review.arguments, ["stop", fixture.unlabelledID])
        await fixture.host.cancelPending(reviewID: review.id)
    }

    func testFullAccessAdmitsComposeDownWithoutReview() async throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        let prepared = try await fixture.host.prepare(command: "docker compose down", approvalMode: .fullAccess)
        let review = try XCTUnwrap(prepared)
        XCTAssertFalse(review.requiresApproval(in: .fullAccess))
        XCTAssertTrue(review.arguments.contains("down"))
        let fence = try NativeWorkspacePublicationFence(grantID: fixture.host.grantID)
        let result = await fixture.host.execute(reviewID: review.id, authorization: fence)
        XCTAssertTrue(result.success, result.output)
        XCTAssertTrue(result.output.contains("fixture compose down"))
    }

    func testFullAccessRefusesProtectedMountsAndPrivilegeBeforeReview() async throws {
        let fixture = try Fixture()
        defer { fixture.trash() }
        for command in [
            "docker run --mount type=bind,source=\(fixture.protected.path),target=/fixture nginx:alpine",
            "docker run --privileged nginx:alpine"
        ] {
            do {
                _ = try await fixture.host.prepare(command: command, approvalMode: .fullAccess)
                XCTFail("A prohibited action reached review")
            } catch {
                XCTAssertTrue(error is NativeAgentDockerActionFailure)
            }
        }
    }

    private final class Fixture {
        let root: URL
        let protected: URL
        let project: URL
        let host: NativeAgentDockerActionHost
        let ownedID: String
        let unlabelledID: String
        private let daemon: Int32

        init() throws {
            let ownedID = String(repeating: "a", count: 64)
            let unlabelledID = String(repeating: "b", count: 64)
            self.ownedID = ownedID
            self.unlabelledID = unlabelledID
            root = URL(fileURLWithPath: "/private/tmp/FusionDockerAccessMode-\(UUID())", isDirectory: true)
            project = root.appendingPathComponent("project", isDirectory: true)
            protected = root.appendingPathComponent("protected", isDirectory: true)
            let cli = root.appendingPathComponent("fake-docker")
            for folder in [project, protected] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try Data("services:\n  fixture:\n    image: nginx:alpine\n".utf8)
                .write(to: project.appendingPathComponent("compose.yaml"))
            let script = """
                #!/bin/sh
                set -eu
                case "$1" in
                  image)
                    [ "$2" = inspect ] || exit 72
                    printf '%s\\n' '{"id":"sha256:\(ownedID)","unsafeEnvironment":false}' ;;
                  container)
                    case "$4" in *HostConfig*|*Config.Env*) exit 77 ;; esac
                    case "$5" in
                      fixture-owned|\(ownedID)) printf '{"id":"\(ownedID)","owner":"%s"}\\n' "$(/bin/cat fixture-owner)" ;;
                      fixture-unlabelled|\(unlabelledID)) printf '{"id":"\(unlabelledID)","owner":null}\\n' ;;
                      *) exit 73 ;;
                    esac ;;
                  stop)
                    [ "$2" = "\(ownedID)" ] || exit 74
                    printf 'stopped %s\\n' "$2" ;;
                  ps|network) exit 0 ;;
                  compose)
                    for argument do
                      case "$argument" in
                        config) printf '%s\\n' '{"services":{"fixture":{"image":"nginx:alpine"}}}'; exit 0 ;;
                        down) printf 'fixture compose down\\n'; exit 0 ;;
                      esac
                    done
                    exit 75 ;;
                  *) exit 76 ;;
                esac
                """
            try Data(script.utf8).write(to: cli)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
            let socketURL = root.appendingPathComponent("daemon.sock")
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            let bytes = Array(socketURL.path.utf8) + [0]
            guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
                close(fd)
                throw CocoaError(.fileWriteInvalidFileName)
            }
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
            guard withUnsafePointer(to: &address, { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }) == 0 else {
                close(fd)
                throw CocoaError(.fileWriteUnknown)
            }
            daemon = fd
            host = try NativeAgentDockerActionHost(rootURL: project, grantID: UUID().uuidString.lowercased(),
                protectedPaths: .init(protectedRoots: [protected]),
                configuration: .testing(executableURL: cli, snapshotRoot: root.appendingPathComponent("snapshots"),
                                        daemonSocketURL: socketURL))
        }

        deinit { close(daemon) }

        func setProjectLabel() async throws {
            let prepared = try await host.prepare(command: "docker run -p 127.0.0.1:18080:8080 fixture/image")
            let review = try XCTUnwrap(prepared)
            let index = try XCTUnwrap(review.arguments.firstIndex(of: "--label"))
            let owner = try XCTUnwrap(review.arguments[index + 1].split(separator: "=").last)
            try Data(owner.utf8).write(to: project.appendingPathComponent("fixture-owner"))
            await host.cancelPending(reviewID: review.id)
        }

        func trash() { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
    }
}
