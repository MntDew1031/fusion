import Foundation
import XCTest
import FusionCore
@testable import FusionMac

@MainActor
final class EditorSourcePathPresentationTests: XCTestCase {
    private func relative(_ components: String...) throws -> ProjectRelativePath {
        try ProjectRelativePath(components: components.map { try ProjectRawName(bytes: Data($0.utf8)) })
    }

    private func item(_ name: String, capturedPath: String? = nil,
                      relativePath: ProjectRelativePath? = nil, id: UUID = UUID())
        -> EditorSourcePathPresentation.Item {
        EditorSourcePathPresentation.Item(id: id, capturedPath: capturedPath,
                                          relativePath: relativePath, displayName: name)
    }

    func testUniqueFileUsesConciseTabAndCompleteCapturedLocationRow() throws {
        let source = item("main.swift", capturedPath: "/Users/test/Project/Sources/main.swift",
                          relativePath: try relative("Sources", "main.swift"))
        let label = EditorSourcePathPresentation.label(origin: .source, item: source, peers: [source])

        XCTAssertEqual(label.tabText, "main.swift")
        XCTAssertEqual(label.text, "/Users/test/Project/Sources/main.swift")
        XCTAssertTrue(label.detail.contains(label.text))
        XCTAssertEqual(label.accessibility, "at /Users/test/Project/Sources/main.swift")
        XCTAssertTrue(label.isCapturedLocation)
    }

    func testDuplicateBasenamesUseShortestDistinctRelativeSuffix() throws {
        let first = item("Config.swift", capturedPath: "/Users/test/Project/Sources/App/Config.swift",
                         relativePath: try relative("Sources", "App", "Config.swift"))
        let second = item("Config.swift", capturedPath: "/Users/test/Project/Tests/App/Config.swift",
                          relativePath: try relative("Tests", "App", "Config.swift"))

        let firstLabel = EditorSourcePathPresentation.label(origin: .source, item: first, peers: [first, second])
        let secondLabel = EditorSourcePathPresentation.label(origin: .source, item: second, peers: [first, second])

        XCTAssertEqual(firstLabel.tabText, "Sources/App/Config.swift")
        XCTAssertEqual(secondLabel.tabText, "Tests/App/Config.swift")
        XCTAssertNotEqual(firstLabel.tabText, secondLabel.tabText)
    }

    func testSameRelativePathAcrossProjectsUsesCapturedParentToStayDistinct() throws {
        let path = try relative("Sources", "main.swift")
        let first = item("main.swift", capturedPath: "/Users/test/alpha/Sources/main.swift", relativePath: path)
        let second = item("main.swift", capturedPath: "/Users/test/beta/Sources/main.swift", relativePath: path)

        let firstLabel = EditorSourcePathPresentation.label(origin: .detached, item: first, peers: [first, second])
        let secondLabel = EditorSourcePathPresentation.label(origin: .source, item: second, peers: [first, second])

        XCTAssertEqual(firstLabel.tabText, "alpha/Sources/main.swift")
        XCTAssertEqual(secondLabel.tabText, "beta/Sources/main.swift")
        XCTAssertNotEqual(firstLabel.text, secondLabel.text)
    }

    func testDuplicateRootFilesNeverFormInvalidRangeAndRemainDistinct() throws {
        let path = try relative("README.md")
        let first = item("README.md", capturedPath: "/Users/test/alpha/README.md", relativePath: path)
        let second = item("README.md", capturedPath: "/Users/test/beta/README.md", relativePath: path)

        let labels = [first, second].map {
            EditorSourcePathPresentation.label(origin: .source, item: $0, peers: [first, second])
        }

        XCTAssertEqual(labels.map(\.tabText), ["alpha/README.md", "beta/README.md"])
    }

    func testTwoBuffersForExactSameSourceKeepOrdinalsWhenReordered() throws {
        let path = try relative("README.md")
        let captured = "/Users/test/Project/README.md"
        let first = item("README.md", capturedPath: captured, relativePath: path,
                         id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let second = item("README.md", capturedPath: captured, relativePath: path,
                          id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!)
        let peers = [first, second]

        XCTAssertEqual(EditorSourcePathPresentation.label(origin: .source, item: first, peers: peers).tabText,
                       "README.md (1)")
        XCTAssertEqual(EditorSourcePathPresentation.label(origin: .source, item: second, peers: peers).tabText,
                       "README.md (2)")
        XCTAssertEqual(EditorSourcePathPresentation.label(origin: .source, item: first,
                                                           peers: Array(peers.reversed())).tabText,
                       "README.md (1)")
        XCTAssertEqual(EditorSourcePathPresentation.label(origin: .source, item: second,
                                                           peers: Array(peers.reversed())).tabText,
                       "README.md (2)")
    }

    func testSourceAndDraftWithSameDisplayNameRemainDistinct() throws {
        let source = item("README.md", capturedPath: "/Users/test/Project/README.md",
                          relativePath: try relative("README.md"))
        let draft = item("README.md")
        let peers = [source, draft]

        XCTAssertEqual(EditorSourcePathPresentation.label(origin: .source, item: source,
                                                           peers: peers).tabText,
                       "Project/README.md")
        XCTAssertEqual(EditorSourcePathPresentation.label(origin: .draft, item: draft,
                                                           peers: peers).tabText,
                       "README.md")
    }

    func testGeneratedOrdinalsDoNotCollideWithLiteralFileNames() throws {
        let path = try relative("README.md")
        let captured = "/Users/test/Project/README.md"
        let first = item("README.md", capturedPath: captured, relativePath: path,
                         id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let second = item("README.md", capturedPath: captured, relativePath: path,
                          id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!)
        let literal = item("README.md (1)", capturedPath: "/Users/test/Project/README.md (1)",
                           relativePath: try relative("README.md (1)"))
        let peers = [first, second, literal]

        let labels = peers.map {
            EditorSourcePathPresentation.label(origin: .source, item: $0, peers: peers).tabText
        }
        XCTAssertEqual(labels, ["README.md (2)", "README.md (3)", "README.md (1)"])
        XCTAssertEqual(Set(labels).count, labels.count)
    }

    func testCapturedLocationIsUsedVerbatimAndNotResanitized() throws {
        let captured = #"/Users/test/My Projects/back\slash/naïve/test.yaml"#
        let source = item("test.yaml", capturedPath: captured, relativePath: try relative("test.yaml"))
        let label = EditorSourcePathPresentation.label(origin: .source, item: source, peers: [source])

        XCTAssertEqual(label.text, captured)
        XCTAssertTrue(label.detail.contains(captured))
        XCTAssertTrue(label.accessibility.contains(captured))
    }

    func testLongCapturedLocationStaysCompleteForTooltipAndAccessibility() throws {
        let captured = "/Users/test/" + String(repeating: "deeply-nested-directory/", count: 20) + "test.yaml"
        let source = item("test.yaml", capturedPath: captured, relativePath: try relative("test.yaml"))
        let label = EditorSourcePathPresentation.label(origin: .source, item: source, peers: [source])

        XCTAssertEqual(label.text, captured)
        XCTAssertTrue(label.detail.contains(captured))
        XCTAssertTrue(label.accessibility.contains(captured))
    }

    func testMissingCapturedLocationFallsBackHonestlyToRelativePath() throws {
        let source = item("test.yaml", relativePath: try relative("config", "test.yaml"))
        let label = EditorSourcePathPresentation.label(origin: .source, item: source, peers: [source])

        XCTAssertEqual(label.tabText, "test.yaml")
        XCTAssertEqual(label.text, "config › test.yaml")
        XCTAssertFalse(label.isCapturedLocation)
        XCTAssertTrue(label.detail.contains("no absolute location was captured"))
    }

    func testDraftNeverClaimsAFileLocation() throws {
        let draft = item("Untitled", capturedPath: "/Users/test/Project/Untitled",
                         relativePath: try relative("Untitled"))
        let label = EditorSourcePathPresentation.label(origin: .draft, item: draft, peers: [draft])

        XCTAssertEqual(label.tabText, "Untitled")
        XCTAssertEqual(label.text, "Untitled")
        XCTAssertEqual(label.accessibility, "no file location")
        XCTAssertFalse(label.detail.contains("/Users/test"))
    }

    func testDetachedBufferRetainsItsCapturedOriginAndStateWording() throws {
        let captured = "/Users/test/alpha/test.yaml"
        let source = item("test.yaml", capturedPath: captured, relativePath: try relative("test.yaml"))
        let label = EditorSourcePathPresentation.label(origin: .detached, item: source, peers: [source])

        XCTAssertEqual(label.text, captured)
        XCTAssertTrue(label.detail.contains("Detached copy"))
        XCTAssertTrue(label.detail.contains("no longer bound"))
        XCTAssertEqual(label.accessibility, "origin \(captured)")
    }

    func testSourceWithoutAnyRetainedPathFallsBackToDisplayName() {
        let source = item("test.yaml")
        let label = EditorSourcePathPresentation.label(origin: .source, item: source, peers: [source])

        XCTAssertEqual(label.tabText, "test.yaml")
        XCTAssertEqual(label.text, "test.yaml")
        XCTAssertTrue(label.detail.contains("No location was captured"))
        XCTAssertEqual(label.accessibility, "no captured location")
    }

    func testOriginMirrorsAdmissionSoUnadmittedSourceIsDetached() {
        XCTAssertEqual(EditorSourcePathPresentation.origin(hasSource: false, isAdmittedSource: false), .draft)
        XCTAssertEqual(EditorSourcePathPresentation.origin(hasSource: false, isAdmittedSource: true), .draft)
        XCTAssertEqual(EditorSourcePathPresentation.origin(hasSource: true, isAdmittedSource: true), .source)
        XCTAssertEqual(EditorSourcePathPresentation.origin(hasSource: true, isAdmittedSource: false), .detached)
    }
}
