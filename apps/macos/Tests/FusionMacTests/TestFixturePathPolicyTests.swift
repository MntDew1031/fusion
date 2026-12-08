import Foundation
import XCTest

final class TestFixturePathPolicyTests: XCTestCase {
    func testNativeTestsDoNotPinDeveloperHome() throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: tests,
            includingPropertiesForKeys: nil))
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        // These user names appear only as synthetic path data in parser,
        // presentation, and SSH protocol assertions; none is a write target.
        let pinnedUser = try NSRegularExpression(
            pattern: #"(?<![A-Za-z0-9._-])/(?:Users|home)/(?!test(?:/|\b)|synthetic(?:/|\b)|example(?:/|\b)|owned(?:/|\b)|fusionregress(?:/|\b)|fusionqa(?:/|\b))[A-Za-z0-9._-]+(?:/|\b)"#)
        let tildeFixture = try NSRegularExpression(pattern: #"~/(?:Documents|Library)/test(?:/|\b)"#)
        let sourceFixture = tests.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FusionMac/App/NativeQASourceInspectionFixture.swift")
        var files: [URL] = [sourceFixture]
        for case let file as URL in enumerator where file.pathExtension == "swift" { files.append(file) }
        var violations: [String] = []
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            for (offset, line) in source.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let text = String(line)
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                if pinnedUser.firstMatch(in: text, range: range) != nil ||
                    tildeFixture.firstMatch(in: text, range: range) != nil ||
                    (home != "/" && text.contains(home)) {
                    violations.append("\(file.lastPathComponent):\(offset + 1)")
                }
            }
        }
        XCTAssertTrue(violations.isEmpty, "Developer home paths in test source: \(violations.joined(separator: ", "))")
    }
}
