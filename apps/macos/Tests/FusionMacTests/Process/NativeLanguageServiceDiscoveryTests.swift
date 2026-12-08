import Foundation
import XCTest
@testable import FusionMac

final class NativeLanguageServiceDiscoveryTests: XCTestCase {
    func testStrictOutputAcceptsOneAbsolutePathWithoutTrimmingRealSpaces() throws {
        for suffix in ["", "\n"] {
            let path = "/Applications/Xcode Beta.app/Contents/Developer"
            XCTAssertEqual(try NativeLanguageServiceDiscovery.decodeDirectory(Data((path + suffix).utf8)).path, path)
        }
    }
    func testMalformedAndOversizedOutputCannotSelectDeveloperCode() {
        let invalid = [Data(), Data([0xff]), Data("relative/path\n".utf8), Data("/valid\n/other\n".utf8),
                       Data("/valid\n\n".utf8), Data("/valid\r\n".utf8), Data("/valid\0suffix".utf8),
                       Data(("/" + String(repeating: "x", count: 4096)).utf8)]
        for bytes in invalid { XCTAssertThrowsError(try NativeLanguageServiceDiscovery.decodeDirectory(bytes)) }
    }
    func testActualSystemSelectionPassesSignedToolchainInspection() async throws {
        let selection = try await NativeLanguageServiceDiscovery.discover()
        try selection.revalidate()
        XCTAssertFalse(selection.libraryCodeDirectoryHash.isEmpty)
        XCTAssertEqual(selection.sandboxExecutable.path, "/usr/bin/sandbox-exec")
        print("Native discovered developer directory: \(selection.developerDirectory.path)")
    }
    func testAlreadyCancelledCallerCannotStartDiscovery() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await NativeLanguageServiceDiscovery.discover()
        }
        do { _ = try await task.value; XCTFail("Cancelled discovery returned a selection") }
        catch { XCTAssertTrue(error is CancellationError) }
    }
}
