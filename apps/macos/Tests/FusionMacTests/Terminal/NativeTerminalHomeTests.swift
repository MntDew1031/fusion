import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeTerminalHomeTests: XCTestCase {
    private enum Failure: Error { case timeout, helper }
    private func root() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-terminal-home-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return root
    }
    func testFreshHomesArePrivateUniqueAndOnlyEmptyLeafIsRemoved() throws {
        let root = try root(), first = try NativeTerminalHome.create(in: root), second = try NativeTerminalHome.create(in: root)
        XCTAssertNotEqual(first.url, second.url)
        var info = stat()
        XCTAssertEqual(fstat(first.descriptor, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
        XCTAssertEqual(first.removeIfEmptyAfterSettlement(), .removedEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))
        XCTAssertEqual(second.removeIfEmptyAfterSettlement(), .removedEmpty)
    }
    func testNonemptyHomeAndSymbolicContentsRemainIntactAfterSettlement() throws {
        let root = try root(), home = try NativeTerminalHome.create(in: root)
        let file = home.url.appendingPathComponent("kept.txt"), outside = root.appendingPathComponent("outside.txt")
        try Data("café 🌱".utf8).write(to: file)
        try Data("outside".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: home.url.appendingPathComponent("link"), withDestinationURL: outside)
        XCTAssertEqual(home.removeIfEmptyAfterSettlement(), .retained)
        XCTAssertEqual(home.removeIfEmptyAfterSettlement(), .retained)
        XCTAssertEqual(try Data(contentsOf: file), Data("café 🌱".utf8))
        XCTAssertEqual(try Data(contentsOf: outside), Data("outside".utf8))
    }
    func testChangedHomeEntryIsNeverRemovedAsIfItWereOriginal() throws {
        let root = try root(), home = try NativeTerminalHome.create(in: root)
        let moved = root.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: home.url, to: moved)
        try FileManager.default.createDirectory(at: home.url, withIntermediateDirectories: false)
        XCTAssertEqual(home.removeIfEmptyAfterSettlement(), .retained)
        XCTAssertTrue(FileManager.default.fileExists(atPath: home.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.path))
    }
    func testSymbolicRootAndWritableByOthersRootAreRefused() throws {
        let root = try root(), real = root.appendingPathComponent("real"), alias = root.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: real)
        XCTAssertThrowsError(try NativeTerminalHome.create(in: alias))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: real.path).isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: real.path)
        XCTAssertThrowsError(try NativeTerminalHome.create(in: real))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: real.path)
    }

    func testRealShellHomePersistsFilesAndEmptyHomeIsRemovedOnlyAfterExit() async throws {
        let root = try root()
        let helper = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/debug/FusionTerminalBootstrap")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw Failure.helper }
        for writesHome in [false, true] {
            let session = try await NativeTerminalSession.launch(helper: helper, directory: root, identity: .init(), homeRoot: root)
            addTeardownBlock { try? await session.stop(identity: session.identity) }
            try await until { await session.snapshot().state == .running }
            XCTAssertTrue(FileManager.default.fileExists(atPath: session.privateHome.path))
            let started = await session.snapshot()
            XCTAssertEqual(started.homeDisposition, .inUse)
            let file = session.privateHome.appendingPathComponent("kept.txt")
            if writesHome {
                try await session.write(Data("printf 'café 🌱' > \"$HOME/kept.txt\"\n".utf8), identity: session.identity)
                try await until { (try? Data(contentsOf: file)) == Data("café 🌱".utf8) }
            }
            try await session.stop(identity: session.identity)
            try await until { await session.snapshot().state == .exited }
            let ended = await session.snapshot()
            XCTAssertEqual(ended.homeDisposition, writesHome ? .retained : .removedEmpty)
            XCTAssertEqual(FileManager.default.fileExists(atPath: session.privateHome.path), writesHome)
            if writesHome { XCTAssertEqual(try Data(contentsOf: file), Data("café 🌱".utf8)) }
        }
    }
    private func until(_ condition: () async -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        while !(await condition()) {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw Failure.timeout }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}
