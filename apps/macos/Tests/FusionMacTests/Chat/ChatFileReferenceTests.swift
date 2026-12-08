import Foundation
import XCTest
@testable import FusionMac

final class ChatFileReferenceTests: XCTestCase {
    func testParsesUnicodeSpacesAndEncodedHashWithoutNormalizingIdentity() throws {
        let decomposed = "Cafe\u{301}"
        let target = try XCTUnwrap(URL(string: "Sources/My%20File%23Cafe%CC%81.swift"))
        let reference = try XCTUnwrap(ChatFileReference.parse(target))

        XCTAssertEqual(reference.relativeComponents, ["Sources", "My File#\(decomposed).swift"])
        XCTAssertEqual(ChatFileReference.decodeInternal(reference.internalURL), reference)

        let composedTarget = try XCTUnwrap(URL(string: "Sources/My%20File%23Caf%C3%A9.swift"))
        let composedReference = try XCTUnwrap(ChatFileReference.parse(composedTarget))
        XCTAssertNotEqual(reference, composedReference)
    }

    func testPercentLiteralsAreDecodedExactlyOnce() throws {
        let target = try XCTUnwrap(URL(string: "folder/100%25complete%252Etxt"))
        let reference = try XCTUnwrap(ChatFileReference.parse(target))

        XCTAssertEqual(reference.relativeComponents, ["folder", "100%complete%2Etxt"])
        XCTAssertEqual(
            reference.internalURL.absoluteString,
            "fusion-project-file://reference/folder/100%25complete%252Etxt"
        )
        XCTAssertEqual(ChatFileReference.decodeInternal(reference.internalURL), reference)
    }

    func testAcceptsBareFilenameAndOneLeadingDotSlash() throws {
        let bare = try XCTUnwrap(ChatFileReference.parse(try XCTUnwrap(URL(string: "README.md"))))
        let dotted = try XCTUnwrap(ChatFileReference.parse(try XCTUnwrap(URL(string: "./Sources/App.swift"))))

        XCTAssertEqual(bare.relativeComponents, ["README.md"])
        XCTAssertEqual(dotted.relativeComponents, ["Sources", "App.swift"])
        XCTAssertEqual(dotted.internalURL.absoluteString, "fusion-project-file://reference/Sources/App.swift")
    }

    func testRejectsSchemesAuthoritiesAndURLMetadata() {
        let rejected = [
            "file:///etc/passwd",
            "https://example.com/Sources/App.swift",
            "fusion-project-file://reference/Sources/App.swift",
            "//user:password@example.com:8443/Sources/App.swift",
            "Sources/App.swift?line=2",
            "Sources/App.swift#L2",
        ]

        for target in rejected {
            XCTAssertNil(ChatFileReference.parse(URL(string: target)!), "Expected \(target) to be rejected")
        }
    }

    func testRejectsTraversalAbsoluteAndUnsafePathForms() {
        let rejected = [
            "/etc/passwd",
            "../secret.txt",
            "Sources/../secret.txt",
            "%2E%2E/secret.txt",
            "Sources/%2e%2e/secret.txt",
            "%2Fetc/passwd",
            "././secret.txt",
            "Sources/./App.swift",
            "Sources//App.swift",
            "Sources/App.swift/",
            "Sources/%5CApp.swift",
            "Sources/%0AApp.swift",
        ]

        for target in rejected {
            XCTAssertNil(ChatFileReference.parse(URL(string: target)!), "Expected \(target) to be rejected")
        }
    }

    func testDecodeInternalRejectsAnythingOutsideTheCanonicalGeneratedShape() {
        let rejected = [
            "fusion-project-file:/reference/Sources/App.swift",
            "fusion-project-file://other/Sources/App.swift",
            "fusion-project-file://reference",
            "fusion-project-file://reference//Sources/App.swift",
            "fusion-project-file://reference/./Sources/App.swift",
            "fusion-project-file://reference/Sources/App.swift?line=2",
            "fusion-project-file://reference/Sources/App.swift#L2",
            "fusion-project-file://user:password@reference/Sources/App.swift",
            "fusion-project-file://reference:8443/Sources/App.swift",
        ]

        for value in rejected {
            XCTAssertNil(ChatFileReference.decodeInternal(URL(string: value)!), "Expected \(value) to be rejected")
        }
    }

    func testDecodeInternalDoesNotDoubleDecodeCanonicalPercentLiterals() throws {
        let source = try XCTUnwrap(URL(string: "%252E%252E/visible.txt"))
        let reference = try XCTUnwrap(ChatFileReference.parse(source))

        XCTAssertEqual(reference.relativeComponents, ["%2E%2E", "visible.txt"])
        XCTAssertEqual(ChatFileReference.decodeInternal(reference.internalURL), reference)
    }

    func testRejectsPathsLongerThan4096UTF8Bytes() {
        let maximum = String(repeating: "a", count: 4_096)
        let tooLong = String(repeating: "a", count: 4_097)

        XCTAssertNotNil(ChatFileReference.parse(URL(string: maximum)!))
        XCTAssertNil(ChatFileReference.parse(URL(string: tooLong)!))
    }

    func testGitPathUsesExactBytesAndRejectsUnsafeOrAmbiguousNames() throws {
        let raw = Data("Sources/Cafe\u{301} #100%.swift".utf8)
        let reference = try XCTUnwrap(ChatFileReference.fromGitPath(raw))
        XCTAssertEqual(Data(reference.relativeComponents.joined(separator: "/").utf8), raw)
        XCTAssertNotEqual(reference, ChatFileReference.fromGitPath(Data("Sources/Café #100%.swift".utf8)))

        for bytes in [Data([0xFF]), Data("../secret".utf8), Data("a//b".utf8),
                      Data("a\\b".utf8), Data(".git/config".utf8), Data("A/.GIT/config".utf8),
                      Data("a\u{202E}b".utf8), Data("a\u{2028}b".utf8), Data("a\nb".utf8)] {
            XCTAssertNil(ChatFileReference.fromGitPath(bytes), "Expected exact unsafe Git path to be rejected")
        }
    }
}
