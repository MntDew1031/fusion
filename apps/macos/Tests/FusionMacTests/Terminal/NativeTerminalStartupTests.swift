import Darwin
import Foundation
import XCTest
import FusionCore
@testable import FusionMac

@MainActor
final class NativeTerminalStartupTests: XCTestCase {
    private func profile(command: String = "printf approved", shell: String = "/bin/zsh",
                         environment: [String: String] = [:]) -> NativeTerminalStartupProfile {
        .init(name: "Imported fixture", shell: shell, command: command, environment: environment)
    }
    private func defaults() -> UserDefaults {
        UserDefaults(suiteName: "fusion-terminal-startup-test-\(UUID())")!
    }

    private func scope() throws -> NativeTerminalStartupScope {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-terminal-startup-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return .init(windowID: UUID(), paneID: UUID(), project: .init(project: nil, grantID: nil, directory: root))
    }
    private func consume(_ approval: NativeTerminalStartupApproval) throws -> NativeTerminalStartupProfile {
        let fd = open(approval.scope.project.directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        defer { if fd >= 0 { close(fd) } }
        return try approval.consume(directory: approval.scope.project.directory, descriptor: fd)
    }

    func testImportedProfileRequiresExactOneUseApproval() throws {
        let scope = try scope()
        let store = NativeTerminalStartupStore(defaults: defaults()), candidate = profile()
        XCTAssertEqual(store.decision(for: candidate), .unreviewed)
        XCTAssertThrowsError(try store.consumeApproval(for: candidate, scope: scope))
        try store.approveOnce(candidate, scope: scope)
        XCTAssertEqual(store.decision(for: candidate, scope: scope), .approved)
        XCTAssertThrowsError(try store.consumeApproval(for: profile(command: "printf changed"), scope: scope))
        let approval = try store.consumeApproval(for: candidate, scope: scope)
        XCTAssertEqual(try consume(approval), candidate)
        XCTAssertThrowsError(try consume(approval))
        XCTAssertThrowsError(try store.consumeApproval(for: candidate, scope: scope))
    }

    func testApprovalIsBoundToShellSetupAtReviewAndFinalLaunch() throws {
        let base = try scope(), candidate = profile()
        defer { try? FileManager.default.removeItem(at: base.project.directory) }
        let fd = open(base.project.directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return XCTFail("Disposable directory unavailable") }
        defer { close(fd) }
        for setup in NativeTerminalShellSetup.allCases {
            let store = NativeTerminalStartupStore(defaults: defaults())
            var reviewed = base, other = base
            reviewed.shellSetup = setup
            other.shellSetup = setup == .user ? .isolated : .user
            XCTAssertThrowsError(try store.consumeApproval(for: candidate, scope: reviewed))
            try store.approveOnce(candidate, scope: reviewed)
            XCTAssertThrowsError(try store.consumeApproval(for: candidate, scope: other))
            let approval = try store.consumeApproval(for: candidate, scope: reviewed)
            XCTAssertThrowsError(try approval.consume(directory: base.project.directory, descriptor: fd, shellSetup: other.shellSetup))
            XCTAssertThrowsError(try approval.consume(directory: base.project.directory, descriptor: fd, shellSetup: setup))
            try store.approveOnce(candidate, scope: reviewed)
            let exact = try store.consumeApproval(for: candidate, scope: reviewed)
            XCTAssertEqual(try exact.consume(directory: base.project.directory, descriptor: fd, shellSetup: setup), candidate)
            XCTAssertThrowsError(try exact.consume(directory: base.project.directory, descriptor: fd, shellSetup: setup))
        }
    }

    func testDenialSurvivesRestartAndDoesNotAuthorizeChangedShellOrEnvironment() throws {
        let scope = try scope()
        let preferences = defaults(), candidate = profile()
        let store = NativeTerminalStartupStore(defaults: preferences)
        try store.deny(candidate)
        let restarted = NativeTerminalStartupStore(defaults: preferences)
        XCTAssertEqual(restarted.decision(for: candidate), .denied)
        XCTAssertThrowsError(try restarted.consumeApproval(for: candidate, scope: scope))
        XCTAssertEqual(restarted.decision(for: profile(shell: "/bin/bash")), .unreviewed)
        XCTAssertEqual(restarted.decision(for: profile(environment: ["FUSION_PROFILE_REVIEWED": "changed"])), .unreviewed)
        try restarted.approveOnce(candidate, scope: scope)
        XCTAssertEqual(try restarted.consumeApproval(for: candidate, scope: scope).profile, candidate)
        try restarted.forget(candidate)
        XCTAssertEqual(NativeTerminalStartupStore(defaults: preferences).decision(for: candidate), .unreviewed)
    }

    func testApprovalDoesNotSurviveRestartAndCanBeRevoked() throws {
        let scope = try scope()
        let preferences = defaults(), candidate = profile()
        let store = NativeTerminalStartupStore(defaults: preferences)
        try store.approveOnce(candidate, scope: scope)
        XCTAssertThrowsError(try NativeTerminalStartupStore(defaults: preferences).consumeApproval(for: candidate, scope: scope))
        try store.forget(candidate)
        XCTAssertThrowsError(try store.consumeApproval(for: candidate, scope: scope))
    }

    func testMalformedAndUnboundedProfilesAreRejected() throws {
        let scope = try scope()
        let candidates = [profile(command: "a\0b"), profile(command: "a\tb"), profile(command: "echo \u{202e}hidden"),
            profile(command: "echo \u{200b}hidden"), profile(environment: ["FUSION_PROFILE_VALUE": "\u{2066}hidden"]), profile(command: String(repeating: "x", count: 16_385)),
            profile(shell: "relative-shell"), profile(environment: ["HOME": "/tmp/imported"]),
            profile(environment: ["DYLD_INSERT_LIBRARIES": "injected"]),
            profile(environment: ["BASH_ENV": "injected"]), profile(environment: ["PROMPT_COMMAND": "injected"]), profile(environment: ["A=B": "invalid"])]
        for candidate in candidates {
            let data = try JSONEncoder().encode(candidate)
            XCTAssertThrowsError(try NativeTerminalStartupProfile.decode(data), "Accepted \(candidate.shell)")
            XCTAssertThrowsError(try NativeTerminalStartupStore(defaults: defaults()).approveOnce(candidate, scope: scope))
        }
    }

    func testApprovalIsBoundToWindowPaneProjectGrantAndDirectoryInode() throws {
        let scope = try scope(), store = NativeTerminalStartupStore(defaults: defaults()), candidate = profile()
        try store.approveOnce(candidate, scope: scope)
        let variants: [NativeTerminalStartupScope] = [
            .init(windowID: UUID(), paneID: scope.paneID, project: scope.project),
            .init(windowID: scope.windowID, paneID: UUID(), project: scope.project),
            .init(windowID: scope.windowID, paneID: scope.paneID, project: .init(project: nil, grantID: .init(), directory: scope.project.directory)),
            .init(windowID: scope.windowID, paneID: scope.paneID, project: .init(project: nil, grantID: nil, directory: try self.scope().project.directory))
        ]
        for other in variants {
            XCTAssertEqual(store.decision(for: candidate, scope: other), .unreviewed)
            XCTAssertThrowsError(try store.consumeApproval(for: candidate, scope: other))
        }
        let approval = try store.consumeApproval(for: candidate, scope: scope)
        let moved = scope.project.directory.appendingPathExtension("moved")
        try FileManager.default.moveItem(at: scope.project.directory, to: moved)
        try FileManager.default.createDirectory(at: scope.project.directory, withIntermediateDirectories: false)
        XCTAssertThrowsError(try consume(approval), "Replacing the reviewed directory must invalidate authority")
    }

    func testProfileReaderRejectsFIFOAndSymlinkBeforeReading() throws {
        let root = try scope().project.directory
        let fifo = root.appendingPathComponent("pipe.json")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        XCTAssertThrowsError(try NativeTerminalStartupProfile.read(fifo))
        let regular = root.appendingPathComponent("profile.json")
        try JSONEncoder().encode(profile()).write(to: regular)
        let link = root.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: regular)
        XCTAssertThrowsError(try NativeTerminalStartupProfile.read(link))
        XCTAssertEqual(try NativeTerminalStartupProfile.read(regular), profile())
    }

    func testRealMarkerNeverRunsBeforeApprovalAfterDenialOrRestartThenRunsOnce() async throws {
        let scope = try scope(), root = scope.project.directory
        let marker = root.appendingPathComponent("marker")
        let candidate = profile(command: "printf '%s' \"$FUSION_PROFILE_REVIEWED\" > '\(marker.path)'", shell: "/bin/bash", environment: ["FUSION_PROFILE_REVIEWED": "approved"])
        let helper = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/debug/FusionTerminalBootstrap")
        let preferences = defaults(), store = NativeTerminalStartupStore(defaults: preferences)
        for phase in 0..<3 {
            let current = phase == 2 ? NativeTerminalStartupStore(defaults: preferences) : store
            do {
                let unexpected = try await current.launch(candidate, helper: helper, scope: scope, identity: .init(), homeRoot: root)
                try await unexpected.stop(identity: unexpected.identity)
                XCTFail("Unapproved launch at phase \(phase)")
            } catch NativeTerminalStartupStore.Failure.approvalRequired { }
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
            if phase == 0 { try store.deny(candidate) }
        }
        try store.approveOnce(candidate, scope: scope)
        let session = try await store.launch(candidate, helper: helper, scope: scope, identity: .init(), homeRoot: root)
        do {
            XCTAssertEqual(session.shellPath, "/bin/bash")
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            while !FileManager.default.fileExists(atPath: marker.path), ProcessInfo.processInfo.systemUptime < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "approved")
            XCTAssertThrowsError(try store.consumeApproval(for: candidate, scope: scope))
            try await session.stop(identity: session.identity)
        } catch {
            try? await session.stop(identity: session.identity)
            throw error
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        while await session.snapshot().state != .exited, ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let state = await session.snapshot().state
        XCTAssertEqual(state, .exited)
    }
}
