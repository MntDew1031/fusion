import Darwin
import XCTest
@testable import FusionMac

final class NativeDeveloperUpdateProfileTests: XCTestCase {
    func testPrivateOptInAcceptsDirectAndGiteaFeedsWithoutChangingBytes() throws {
        for raw in ["https://updates.example.invalid/fusion/latest.json",
                    "https://updates.example.invalid:30008/api/v1/repos/owner/fusion/releases/latest"] {
            let fixture = try Fixture()
            let bytes = try fixture.writeURL(raw)
            XCTAssertEqual(NativeDeveloperUpdateProfile.feedURL(profileDirectory: fixture.profile)?.absoluteString, raw)
            XCTAssertEqual(try Data(contentsOf: fixture.file), bytes)
        }
    }

    func testMissingFileDoesNotCreateAnOptIn() throws {
        let fixture = try Fixture()
        XCTAssertNil(NativeDeveloperUpdateProfile.feedURL(profileDirectory: fixture.profile))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.profile.path), [])
        XCTAssertNil(NativeDeveloperUpdateProfile.feedURL(profileDirectory: fixture.root.appendingPathComponent("missing")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("missing").path))
    }

    func testRequiresPrivateDirectoryAndExactOwnerOnlyFileMode() throws {
        let fixture = try Fixture()
        try fixture.writeURL("https://updates.example.invalid/latest.json")
        for mode in [mode_t(0o644), 0o640, 0o400, 0o700, 0o4600] {
            XCTAssertEqual(chmod(fixture.file.path, mode), 0)
            XCTAssertNil(NativeDeveloperUpdateProfile.feedURL(profileDirectory: fixture.profile), "mode \(mode)")
        }
        XCTAssertEqual(chmod(fixture.file.path, 0o600), 0)
        for mode in [mode_t(0o755), 0o750, 0o500, 0o1700] {
            XCTAssertEqual(chmod(fixture.profile.path, mode), 0)
            XCTAssertNil(NativeDeveloperUpdateProfile.feedURL(profileDirectory: fixture.profile), "mode \(mode)")
        }
        XCTAssertEqual(chmod(fixture.profile.path, 0o700), 0)
        XCTAssertNotNil(NativeDeveloperUpdateProfile.feedURL(profileDirectory: fixture.profile))
    }

    func testRejectsSymbolicFileDirectoryAndAncestor() throws {
        let fixture = try Fixture()
        try fixture.writeURL("https://updates.example.invalid/latest.json")
        let original = fixture.profile.appendingPathComponent("original.json")
        try FileManager.default.moveItem(at: fixture.file, to: original)
        try FileManager.default.createSymbolicLink(at: fixture.file, withDestinationURL: original)
        XCTAssertNil(NativeDeveloperUpdateProfile.feedURL(profileDirectory: fixture.profile))
        try FileManager.default.removeItem(at: fixture.file)
        try FileManager.default.moveItem(at: original, to: fixture.file)
        let alias = fixture.root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.profile)
        XCTAssertNil(NativeDeveloperUpdateProfile.feedURL(profileDirectory: alias))
        let parentAlias = fixture.root.appendingPathComponent("parent-alias")
        try FileManager.default.createSymbolicLink(at: parentAlias, withDestinationURL: fixture.root)
        XCTAssertNil(NativeDeveloperUpdateProfile.feedURL(profileDirectory: parentAlias.appendingPathComponent("Profile")))
    }

    func testRejectsHardLinkedFileDirectoryAndFIFO() throws {
        let linked = try Fixture()
        try linked.writeURL("https://updates.example.invalid/latest.json")
        XCTAssertEqual(link(linked.file.path, linked.profile.appendingPathComponent("alias").path), 0)
        XCTAssertNil(NativeDeveloperUpdateProfile.feedURL(profileDirectory: linked.profile))
        let directory = try Fixture()
        try FileManager.default.createDirectory(at: directory.file, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o600])
        XCTAssertNil(NativeDeveloperUpdateProfile.feedURL(profileDirectory: directory.profile))
        let pipe = try Fixture()
        XCTAssertEqual(mkfifo(pipe.file.path, 0o600), 0)
        XCTAssertNil(NativeDeveloperUpdateProfile.feedURL(profileDirectory: pipe.profile))
    }

    func testRejectsMalformedUnknownDuplicateAndWrongTypedFields() throws {
        let valid = "https://updates.example.invalid/latest.json"
        for text in ["", "{}", "[]", "null", "{", "{\"feedURL\":null}", "{\"feedURL\":1}",
                     "{\"feedURL\":[\"\(valid)\"]}", "{\"feedURL\":\"\(valid)\",\"unknown\":true}",
                     "{\"feedURL\":\"\(valid)\",\"feedURL\":\"\(valid)\"}",
                     "{\"feedURL\":\"\(valid)\",\"feed\\u0055RL\":\"\(valid)\"}",
                     "{\"stable\":\"\(valid)\"}", "{\"beta\":\"\(valid)\"}",
                     "{\"feedURL\":\"\(valid)\",}", "{\"feedURL\":\"\(valid)\"} trailing"] {
            let fixture = try Fixture()
            try fixture.write(Data(text.utf8))
            XCTAssertNil(NativeDeveloperUpdateProfile.feedURL(profileDirectory: fixture.profile), text)
        }
    }

    func testRejectsOversizedAndInvalidUTF8Files() throws {
        for bytes in [Data(repeating: 0x20, count: 4_097), Data([0xff, 0xfe, 0x80])] {
            let fixture = try Fixture()
            try fixture.write(bytes)
            XCTAssertNil(NativeDeveloperUpdateProfile.feedURL(profileDirectory: fixture.profile))
        }
    }

    func testJSONWhitespaceAndEscapedSlashesRemainSafe() throws {
        let fixture = try Fixture()
        try fixture.write(Data(#" { "feedURL" : "https:\/\/updates.example.invalid\/latest.json" } "#.utf8))
        XCTAssertEqual(NativeDeveloperUpdateProfile.feedURL(profileDirectory: fixture.profile)?.absoluteString,
                       "https://updates.example.invalid/latest.json")
    }

    func testRejectsURLsOutsideExistingHTTPSFeedShapes() throws {
        for raw in ["http://updates.example.invalid/latest.json", "file:///tmp/latest.json",
                    "https://user@updates.example.invalid/latest.json", "https://user:password@updates.example.invalid/latest.json",
                    "https://updates.example.invalid/latest.json?token=value", "https://updates.example.invalid/latest.json#fragment",
                    "https://updates.example.invalid/latest.json?", "https://updates.example.invalid/latest.json#",
                    "https://updates.example.invalid:0/latest.json", "https://updates.example.invalid:65536/latest.json",
                    "https://updates.example.invalid/%6catest.json", "https://updates.example.invalid/a/../latest.json",
                    "https://updates.example.invalid/a/./latest.json", "https://updates.example.invalid//latest.json",
                    "https://updates.example.invalid/a\\latest.json", "https://updates.example.invalid/latest.json\n",
                    " https://updates.example.invalid/latest.json", "https://updates.example.invalid/release.dmg",
                    "https://updates.example.invalid/api/v1/repos/owner/fusion/releases/latest/",
                    "https://updates.example.invalid/latest.json/",
                    "https://updates.example.invalid/api/v1/repos/owner/fusion/releases/123",
                    "https://updates.example.invalid", "https://[::1]/latest.json",
                    "https://updates.example.invalid/über.json"] {
            let fixture = try Fixture()
            try fixture.writeURL(raw)
            XCTAssertNil(NativeDeveloperUpdateProfile.feedURL(profileDirectory: fixture.profile), raw)
        }
    }

    private struct Fixture {
        let root: URL
        let profile: URL
        var file: URL { profile.appendingPathComponent(NativeDeveloperUpdateProfile.fileName) }

        init() throws {
            let temporary = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
            let physical = try XCTUnwrap(realpath(temporary, nil))
            defer { free(physical) }
            root = URL(fileURLWithPath: String(cString: physical))
                .appendingPathComponent("FusionDeveloperProfile-\(UUID())")
            profile = root.appendingPathComponent("Profile")
            for directory in [root, profile] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            }
        }

        @discardableResult
        func writeURL(_ raw: String) throws -> Data {
            let bytes = try JSONSerialization.data(withJSONObject: ["feedURL": raw])
            try write(bytes)
            return bytes
        }

        func write(_ bytes: Data) throws {
            try bytes.write(to: file, options: .withoutOverwriting)
            XCTAssertEqual(chmod(file.path, 0o600), 0)
        }
    }
}
