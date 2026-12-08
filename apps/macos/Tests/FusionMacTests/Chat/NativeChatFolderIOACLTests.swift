import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeChatFolderIOACLTests: XCTestCase {
    func testParentRejectsACLWithoutCreatingChatStorage() throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        try fixture.addACL(to: fixture.root)
        let before = try fixture.aclBytes(fixture.root)
        assertUnsafe { try NativeChatFolderIO.parent(fixture.root, create: false) }
        XCTAssertEqual(try fixture.aclBytes(fixture.root), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path), [])
    }

    func testChildDirectoryRejectsACLWithoutChangingIt() throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let parent = try NativeChatFolderIO.parent(fixture.root)
        defer { close(parent) }
        let child = try NativeChatFolderIO.directory(parent, "chats-v2", create: true)
        close(child)
        let url = fixture.root.appendingPathComponent("chats-v2")
        try fixture.addACL(to: url)
        let before = try fixture.aclBytes(url)
        assertUnsafe { try NativeChatFolderIO.directory(parent, "chats-v2") }
        XCTAssertEqual(try fixture.aclBytes(url), before)
        XCTAssertEqual(try fixture.mode(url), 0o700)
    }

    func testExistingFileAndLockRejectACLWithoutChangingBytes() throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let parent = try NativeChatFolderIO.parent(fixture.root)
        defer { close(parent) }
        for name in ["messages.jsonl", ".lock"] {
            let file = try NativeChatFolderIO.file(parent, name, create: true)
            let bytes = Data("synthetic chat fixture".utf8)
            try NativeChatFolderIO.write(file, bytes, offset: 0)
            close(file)
            let url = fixture.root.appendingPathComponent(name)
            try fixture.addACL(to: url)
            let acl = try fixture.aclBytes(url)
            assertUnsafe { try NativeChatFolderIO.file(parent, name) }
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            XCTAssertEqual(try fixture.aclBytes(url), acl)
            XCTAssertEqual(try fixture.mode(url), 0o600)
        }
    }

    func testNewFileRejectsInheritedACLBeforeAcceptingDescriptor() throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let parent = try NativeChatFolderIO.parent(fixture.root)
        defer { close(parent) }
        try fixture.addACL(to: fixture.root, inheritedByFiles: true)
        assertUnsafe { try NativeChatFolderIO.file(parent, "new.json", create: true) }
        let url = fixture.root.appendingPathComponent("new.json")
        XCTAssertEqual(try Data(contentsOf: url), Data())
        XCTAssertFalse(try fixture.aclBytes(url).isEmpty)
        XCTAssertEqual(try fixture.mode(url), 0o600)
    }

    func testAtomicWriteRejectsInheritedACLAndPreservesDestination() throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let parent = try NativeChatFolderIO.parent(fixture.root)
        defer { close(parent) }
        let original = Data("original synthetic metadata".utf8)
        try NativeChatFolderIO.atomic(parent, name: "meta.json", data: original)
        try fixture.addACL(to: fixture.root, inheritedByFiles: true)
        let before = try fixture.aclBytes(fixture.root)
        XCTAssertThrowsError(try NativeChatFolderIO.atomic(parent, name: "meta.json", data: Data("replacement".utf8))) {
            XCTAssertEqual($0 as? NativeChatLibraryError, .unsafeStorage)
        }
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent("meta.json")), original)
        XCTAssertEqual(try fixture.aclBytes(fixture.root), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path), ["meta.json"])
    }

    func testPlainMetadataAndExistingXattrPolicyRemainAccepted() throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let parent = try NativeChatFolderIO.parent(fixture.root)
        defer { close(parent) }
        let child = try NativeChatFolderIO.directory(parent, "chats-v2", create: true)
        defer { close(child) }
        let file = try NativeChatFolderIO.file(child, "messages.jsonl", create: true)
        defer { close(file) }
        let marker: [UInt8] = [1, 2, 3]
        XCTAssertEqual(marker.withUnsafeBytes {
            fsetxattr(file, "com.fusion.fixture", $0.baseAddress, $0.count, 0, 0)
        }, 0)
        _ = try NativeChatFolderIO.info(file)
        let bytes = Data("synthetic plain content".utf8)
        try NativeChatFolderIO.write(file, bytes, offset: 0)
        XCTAssertEqual(try NativeChatFolderIO.read(file, offset: 0, count: bytes.count), bytes)
        try NativeChatFolderIO.atomic(child, name: "meta.json", data: bytes)
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent("chats-v2/meta.json")), bytes)
    }

    private func assertUnsafe(_ open: () throws -> Int32, file: StaticString = #filePath, line: UInt = #line) {
        do {
            let descriptor = try open()
            close(descriptor)
            XCTFail("Accepted a private storage descriptor with an extended ACL", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? NativeChatLibraryError, .unsafeStorage, file: file, line: line)
        }
    }

    private struct Fixture {
        let root: URL

        init() throws {
            root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
                .appendingPathComponent("fusion-chat-acl-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }

        func cleanup() { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }

        func addACL(to url: URL, inheritedByFiles: Bool = false) throws {
            // Reuse the vault metadata tests' chmod fixture pattern. This grants
            // only this test's own user read access to synthetic scratch data.
            let command = Process()
            command.executableURL = URL(fileURLWithPath: "/bin/chmod")
            let permissions = inheritedByFiles ? "read,file_inherit,only_inherit" : "read"
            command.arguments = ["+a", "user:\(NSUserName()) allow \(permissions)", url.path]
            try command.run()
            command.waitUntilExit()
            XCTAssertEqual(command.terminationStatus, 0)
            XCTAssertFalse(try aclBytes(url).isEmpty)
        }

        func aclBytes(_ url: URL) throws -> Data {
            let acl = try XCTUnwrap(acl_get_file(url.path, ACL_TYPE_EXTENDED))
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            var entry: acl_entry_t?
            XCTAssertEqual(acl_get_entry(acl, ACL_FIRST_ENTRY.rawValue, &entry), 0)
            let size = acl_size(acl)
            XCTAssertGreaterThan(size, 0)
            var data = Data(count: Int(size))
            let copied = data.withUnsafeMutableBytes { acl_copy_ext_native($0.baseAddress, acl, size) }
            XCTAssertEqual(copied, size)
            return data
        }

        func mode(_ url: URL) throws -> mode_t {
            var value = stat()
            XCTAssertEqual(lstat(url.path, &value), 0)
            return value.st_mode & 0o7777
        }
    }
}
