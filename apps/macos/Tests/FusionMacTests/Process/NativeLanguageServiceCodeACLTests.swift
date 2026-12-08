import Darwin
import Foundation
import XCTest
@testable import FusionMac

final class NativeLanguageServiceCodeACLTests: XCTestCase {
    func testMutationAllowACLsAreRejectedOnFilesAndDirectoriesDespiteSafeModes() throws {
        for directory in [false, true] {
            let fixture = try CodeACLFixture(directory: directory); defer { fixture.close() }
            for permission in [ACL_WRITE_DATA, ACL_APPEND_DATA, ACL_DELETE, ACL_DELETE_CHILD,
                               ACL_WRITE_ATTRIBUTES, ACL_WRITE_EXTATTRIBUTES, ACL_WRITE_SECURITY, ACL_CHANGE_OWNER] {
                try fixture.set(tag: ACL_EXTENDED_ALLOW, permission: permission)
                var metadata = stat()
                XCTAssertEqual(fstat(fixture.fd, &metadata), 0)
                XCTAssertEqual(metadata.st_mode & 0o022, 0)
                XCTAssertThrowsError(try NativeLanguageServiceCodeACL.inspect(descriptor: fixture.fd)) {
                    XCTAssertEqual($0 as? NativeLanguageServiceToolchain.Failure, .invalidOwnership)
                }
            }
        }
    }

    func testReadAllowAndMutationDenyAreAcceptedAndCapturedInIdentity() throws {
        let fixture = try CodeACLFixture(directory: false); defer { fixture.close() }
        let absent = try NativeLanguageServiceCodeACL.inspect(descriptor: fixture.fd)
        try fixture.set(tag: ACL_EXTENDED_ALLOW, permission: ACL_READ_DATA)
        let readable = try NativeLanguageServiceCodeACL.inspect(descriptor: fixture.fd)
        XCTAssertNotEqual(readable, absent)
        XCTAssertEqual(readable, try NativeLanguageServiceCodeACL.inspect(descriptor: fixture.fd))
        try fixture.set(tag: ACL_EXTENDED_DENY, permission: ACL_DELETE)
        let denied = try NativeLanguageServiceCodeACL.inspect(descriptor: fixture.fd)
        XCTAssertNotEqual(denied, readable)
        XCTAssertEqual(denied, try NativeLanguageServiceCodeACL.inspect(descriptor: fixture.fd))
    }

    func testUnreadableDescriptorCannotBeTreatedAsAbsentACL() {
        XCTAssertThrowsError(try NativeLanguageServiceCodeACL.inspect(descriptor: -1))
    }

    func testActualXcodeEnclosingBundleRemainsAdmissible() throws {
        let selection = try NativeLanguageServiceToolchain.inspect(
            developerDirectory: URL(fileURLWithPath: "/Applications/Xcode.app/Contents/Developer"))
        try selection.revalidate()
    }
}

private final class CodeACLFixture {
    let root: URL
    let fd: Int32
    init(directory: Bool) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("fusion-code-acl-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let item = root.appendingPathComponent("item")
        if directory {
            try FileManager.default.createDirectory(at: item, withIntermediateDirectories: false)
            fd = open(item.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        } else {
            fd = open(item.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        }
        guard fd >= 0, fchmod(fd, directory ? 0o755 : 0o444) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
    func set(tag: acl_tag_t, permission: acl_perm_t) throws {
        var acl = acl_init(1)
        guard acl != nil else { throw CocoaError(.fileWriteUnknown) }
        defer { if let acl { acl_free(UnsafeMutableRawPointer(acl)) } }
        var entry: acl_entry_t?
        // The conservative policy must reject mutation for any principal,
        // including a UUID that does not identify the current user.
        var id = UUID().uuid
        guard acl_create_entry(&acl, &entry) == 0, let entry,
              acl_set_tag_type(entry, tag) == 0,
              withUnsafePointer(to: &id, { acl_set_qualifier(entry, $0) }) == 0,
              acl_set_permset_mask_np(entry, acl_permset_mask_t(permission.rawValue)) == 0,
              acl_set_fd_np(fd, acl, ACL_TYPE_EXTENDED) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
    func close() {
        if let empty = acl_init(0) {
            _ = acl_set_fd_np(fd, empty, ACL_TYPE_EXTENDED)
            acl_free(UnsafeMutableRawPointer(empty))
        }
        Darwin.close(fd)
        try? FileManager.default.removeItem(at: root)
    }
}
