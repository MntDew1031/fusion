import Foundation
import XCTest
@testable import FusionMac

final class NativeLanguageServiceToolchainTests: XCTestCase {
    typealias Toolchain = NativeLanguageServiceToolchain

    func testCommandLineToolsSelectionCanonicalizesAndRevalidates() throws {
        let developer = URL(fileURLWithPath: "/Library/Developer/CommandLineTools", isDirectory: true)
        let selection = try Toolchain.inspect(developerDirectory: developer)

        XCTAssertEqual(selection.developerDirectory.path, developer.path)
        for path in [selection.library, selection.libraryDirectory, selection.sdkDirectory, selection.resourceDirectory] {
            XCTAssertEqual(path.path, path.resolvingSymlinksInPath().path)
            XCTAssertTrue(FileManager.default.fileExists(atPath: path.path), path.path)
        }
        XCTAssertTrue(selection.library.path.hasPrefix(selection.libraryDirectory.path + "/"))
        XCTAssertTrue(selection.resourceDirectory.path.hasPrefix(selection.libraryDirectory.path + "/"))
        XCTAssertFalse(selection.libraryCodeDirectoryHash.isEmpty)
        XCTAssertTrue(selection.executableLibraries.contains(selection.library))
        XCTAssertTrue(selection.executableLibraries.contains { $0.lastPathComponent == "lib_CompilerSwiftSyntax.dylib" })
        XCTAssertTrue(selection.executableLibraries.allSatisfy { $0.path.hasPrefix(selection.libraryDirectory.path + "/") })
        XCTAssertFalse(selection.executableLibraries.contains { $0.lastPathComponent == "libclang.dylib" })
        XCTAssertEqual(selection.sandboxExecutable.path, "/usr/bin/sandbox-exec")
        try selection.revalidate()
    }

    func testMissingUnsupportedAndNonfileInputsCannotSelectToolchain() throws {
        let fixture = try ToolchainFixture(); defer { fixture.remove() }
        assertRejected { _ = try Toolchain.inspect(developerDirectory: fixture.root.appendingPathComponent("missing")) }
        assertRejected { _ = try Toolchain.inspect(developerDirectory: fixture.root) }
        assertRejected { try Toolchain.validateSourceKitBinaryForTesting(fixture.root) }
    }

    func testRemoteAndDecoratedFileURLsAreRejectedBeforeToolchainAccess() throws {
        let remote = try XCTUnwrap(URL(string: "https://example.invalid/Developer"))
        let developer = URL(fileURLWithPath: "/Library/Developer/CommandLineTools", isDirectory: true)
        var query = URLComponents(url: developer, resolvingAgainstBaseURL: false)
        query?.query = "fixture=1"
        var fragment = URLComponents(url: developer, resolvingAgainstBaseURL: false)
        fragment?.fragment = "fixture"
        let queryURL = try XCTUnwrap(query?.url)
        let fragmentURL = try XCTUnwrap(fragment?.url)

        assertFailure(.invalidPath) { _ = try Toolchain.inspect(developerDirectory: remote) }
        assertFailure(.invalidPath) { _ = try Toolchain.inspect(developerDirectory: queryURL) }
        assertFailure(.invalidPath) { _ = try Toolchain.inspect(developerDirectory: fragmentURL) }
    }

    func testUserOwnedFakeXcodeLayoutCannotSelectToolchain() throws {
        let fixture = try ToolchainFixture(); defer { fixture.remove() }
        let developer = fixture.root.appendingPathComponent("Fake Xcode.app/Contents/Developer", isDirectory: true)
        let sdk = try syntheticXcodeLayout(developer: developer)
        try FileManager.default.createDirectory(at: sdk, withIntermediateDirectories: true)

        assertFailure(.invalidOwnership) { _ = try Toolchain.inspect(developerDirectory: developer) }
    }

    func testSyntheticXcodeSDKSymlinkEscapeFailsComponentContainmentBeforeOwnership() throws {
        let fixture = try ToolchainFixture(); defer { fixture.remove() }
        let developer = fixture.root.appendingPathComponent("Fake Xcode.app/Contents/Developer", isDirectory: true)
        let sdkAlias = try syntheticXcodeLayout(developer: developer)
        let escapedSDK = developer.deletingLastPathComponent().appendingPathComponent("Developer-escape/MacOSX.sdk", isDirectory: true)
        try FileManager.default.createDirectory(at: escapedSDK, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: sdkAlias, withDestinationURL: escapedSDK)

        assertFailure(.invalidPath) { _ = try Toolchain.inspect(developerDirectory: developer) }
    }

    func testSymbolicDeveloperAndLibraryInputsAreRejected() throws {
        let fixture = try ToolchainFixture(); defer { fixture.remove() }
        let developer = URL(fileURLWithPath: "/Library/Developer/CommandLineTools", isDirectory: true)
        let selection = try Toolchain.inspect(developerDirectory: developer)
        let developerLink = fixture.root.appendingPathComponent("CommandLineTools-link", isDirectory: true)
        let libraryLink = fixture.root.appendingPathComponent("sourcekitdInProc-link")
        try FileManager.default.createSymbolicLink(at: developerLink, withDestinationURL: developer)
        try FileManager.default.createSymbolicLink(at: libraryLink, withDestinationURL: selection.library)

        assertRejected { _ = try Toolchain.inspect(developerDirectory: developerLink) }
        assertRejected { try Toolchain.validateSourceKitBinaryForTesting(libraryLink) }
    }

    func testUnsignedWritableFixtureAndForeignAppleBinaryCannotValidateAsSourceKit() throws {
        let fixture = try ToolchainFixture(); defer { fixture.remove() }
        let unsigned = fixture.root.appendingPathComponent("sourcekitdInProc")
        try Data("fixture only".utf8).write(to: unsigned, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unsigned.path)

        assertRejected { try Toolchain.validateSourceKitBinaryForTesting(unsigned) }
        assertRejected { try Toolchain.validateSourceKitBinaryForTesting(URL(fileURLWithPath: "/usr/bin/true")) }
    }

    private func assertRejected(_ operation: () throws -> Void,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try operation(), file: file, line: line) { error in
            XCTAssertNotNil(error as? Toolchain.Failure, "Unexpected error: \(error)", file: file, line: line)
        }
    }

    private func assertFailure(_ expected: Toolchain.Failure, _ operation: () throws -> Void,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try operation(), file: file, line: line) {
            XCTAssertEqual($0 as? Toolchain.Failure, expected, file: file, line: line)
        }
    }

    private func syntheticXcodeLayout(developer: URL) throws -> URL {
        let libraryBase = developer.appendingPathComponent("Toolchains/XcodeDefault.xctoolchain/usr/lib", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryBase.appendingPathComponent("swift", isDirectory: true),
                                                withIntermediateDirectories: true)
        let library = libraryBase.appendingPathComponent("sourcekitdInProc.framework/sourcekitdInProc")
        try FileManager.default.createDirectory(at: library.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a signed framework".utf8).write(to: library, options: .withoutOverwriting)
        let sdk = developer.appendingPathComponent("Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk", isDirectory: true)
        try FileManager.default.createDirectory(at: sdk.deletingLastPathComponent(), withIntermediateDirectories: true)
        return sdk
    }
}

private final class ToolchainFixture {
    let root: URL

    init() throws {
        root = URL(fileURLWithPath: "/private/tmp/fusion-language-service-toolchain-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    deinit { remove() }
}
