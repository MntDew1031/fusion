import Foundation
import FusionCore
import XCTest
@testable import FusionMac

final class NativeGitChangesPresentationTests: XCTestCase {
    func testPartialStageAppearsInBothGroupsButCountsOneFile() throws {
        let model = try presentation([ordinary("MM", path: Data("Sources/App.swift".utf8))])
        XCTAssertEqual(model.sections.map(\.id), [.staged, .unstaged])
        XCTAssertEqual(model.changedFileCount, 1)
        XCTAssertNotEqual(model.sections[0].rows[0].id, model.sections[1].rows[0].id)
        XCTAssertEqual(model.sections[0].rows[0].path, "Sources/App.swift")
        XCTAssertEqual(model.sections[1].rows[0].status, "Modified")
        XCTAssertEqual(model.statusSummary, "1 changed file · 1 staged · 1 unstaged")
    }

    func testConflictsStaySeparateFromOrdinaryStagedAndUnstagedChanges() throws {
        let hash = String(repeating: "1", count: 40)
        let conflict = Data("u UU N... 100644 100644 100644 100644 \(hash) \(hash) \(hash) conflict.txt".utf8)
        let model = try presentation([ordinary("A.", path: Data("new.txt".utf8)),
                                      Data("? unknown.txt".utf8), conflict,
                                      ordinary(".D", path: Data("deleted.txt".utf8))])
        XCTAssertEqual(model.sections.map(\.id), [.conflicts, .staged, .unstaged, .untracked])
        XCTAssertEqual(model.changedFileCount, 4)
        XCTAssertEqual(model.sections[0].rows[0].status, "Conflict")
        XCTAssertEqual(model.sections[1].rows[0].status, "Added")
        XCTAssertEqual(model.sections[2].rows[0].status, "Deleted")
        XCTAssertEqual(model.statusSummary,
                       "4 changed files · 1 conflict · 1 staged · 1 unstaged · 1 untracked")
    }

    func testModeAndRenameAreExplicitStatesWithRawPathIdentity() throws {
        let hash = String(repeating: "1", count: 40)
        let mode = Data("1 .M N... 100644 100644 100755 \(hash) \(hash) executable.txt".utf8)
        let renamed = Data("2 R. N... 100644 100644 100644 \(hash) \(hash) R100 new.txt\0old.txt".utf8)
        let model = try presentation([mode, renamed])
        XCTAssertEqual(model.sections[0].rows[0].status, "Renamed")
        XCTAssertEqual(model.sections[0].rows[0].originalPath, "old.txt")
        XCTAssertEqual(model.sections[1].rows[0].status, "Mode changed")
        XCTAssertEqual(model.sections[1].rows[0].id.path, Data("executable.txt".utf8))
    }

    func testPathsUseRawIdentityAndDisplayControlsLiterally() throws {
        let composed = Data("\u{e9}.txt".utf8), decomposed = Data("e\u{301}.txt".utf8)
        let invalid = Data([0xff, 0x0a, 0x61])
        let model = try presentation([Data("? ".utf8) + composed,
                                      Data("? ".utf8) + decomposed,
                                      Data("? ".utf8) + invalid,
                                      Data("? line\n\u{202e}name".utf8)])
        let rows = try XCTUnwrap(model.sections.first).rows
        XCTAssertEqual(Set(rows.map(\.id)).count, 4)
        XCTAssertEqual(rows[2].path, "\\xFF\\x0Aa")
        XCTAssertEqual(rows[3].path, "line\\u{A}\\u{202E}name")
        XCTAssertEqual(model.changedFileCount, 4)
    }

    func testUnbornEmptySnapshotAndIgnoredFilesHaveNoChangeRows() throws {
        let model = try presentation([Data("! ignored.txt".utf8)])
        XCTAssertEqual(model.branch, "main")
        XCTAssertEqual(model.headDetail, "No commits yet")
        XCTAssertEqual(model.changedFileCount, 0)
        XCTAssertTrue(model.sections.isEmpty)
        XCTAssertEqual(model.statusSummary, "Working tree clean")
    }

    func testRecognizedRecoveryOnlyIsVisibleAndNotReportedClean() throws {
        let path = Data(".fusion-source-save-v1-1234/verified.v1.json".utf8)
        let model = try presentation([Data("? ".utf8) + path], recognizedRecoveryPaths: [path])
        XCTAssertEqual(model.sections.map(\.id), [.recoveryMetadata])
        XCTAssertEqual(model.sections[0].rows[0].id.path, path)
        XCTAssertEqual(model.changedFileCount, 0)
        XCTAssertEqual(model.recoveryMetadataCount, 1)
        XCTAssertEqual(model.statusSummary, "0 changed files · 1 Fusion recovery file")
    }

    func testOnlyRecognizedUntrackedPathsMoveToRecoveryGroup() throws {
        let recovery = Data(".fusion-source-save-v1-1234/verified.v1.json".utf8)
        let lookalike = Data(".fusion-source-save-v1-5678/verified.v1.json".utf8)
        let tracked = Data("tracked.txt".utf8)
        let model = try presentation([
            ordinary(".M", path: tracked),
            Data("? ".utf8) + recovery,
            Data("? ".utf8) + lookalike,
        ], recognizedRecoveryPaths: [recovery, tracked])
        XCTAssertEqual(model.sections.map(\.id), [.unstaged, .untracked, .recoveryMetadata])
        XCTAssertEqual(model.sections[0].rows[0].id.path, tracked)
        XCTAssertEqual(model.sections[1].rows[0].id.path, lookalike)
        XCTAssertEqual(model.sections[2].rows[0].id.path, recovery)
        XCTAssertEqual(model.changedFileCount, 2)
        XCTAssertEqual(model.recoveryMetadataCount, 1)
        XCTAssertEqual(model.statusSummary, "2 changed files · 1 unstaged · 1 untracked · 1 Fusion recovery file")
    }

    func testSummaryUsesStableNonzeroGroupsAndDoesNotLeakNames() throws {
        let secretPath = "private/customer-secret.txt"
        let model = try presentation([
            ordinary("A.", path: Data(secretPath.utf8)),
            ordinary(".M", path: Data("second.txt".utf8)),
            ordinary(".D", path: Data("third.txt".utf8)),
        ])
        XCTAssertEqual(model.statusSummary, "3 changed files · 1 staged · 2 unstaged")
        XCTAssertFalse(model.statusSummary.contains(secretPath))
        XCTAssertFalse(model.statusSummary.contains(model.branch))
    }

    func testDetachedAndUnsafeBranchNamesAreDisplayOnly() throws {
        let oid = String(repeating: "a", count: 40)
        let detached = try GitStatusParser.parse(Data("# branch.oid \(oid)\0# branch.head (detached)\0".utf8))
        let model = NativeGitChangesPresentation(snapshot: detached)
        XCTAssertEqual(model.branch, "Detached HEAD")
        XCTAssertEqual(model.headDetail, "aaaaaaa")
        let escaped = try GitStatusParser.parse(Data("# branch.oid (initial)\0# branch.head topic\u{202e}evil\0".utf8))
        XCTAssertEqual(NativeGitChangesPresentation(snapshot: escaped).branch, "topic\\u{202E}evil")
    }

    private func presentation(_ entries: [Data], recognizedRecoveryPaths: Set<Data> = []) throws -> NativeGitChangesPresentation {
        var wire = Data("# branch.oid (initial)\0# branch.head main\0".utf8)
        for entry in entries { wire.append(entry); wire.append(0) }
        return NativeGitChangesPresentation(snapshot: try GitStatusParser.parse(wire),
                                            recognizedRecoveryPaths: recognizedRecoveryPaths)
    }

    private func ordinary(_ xy: String, path: Data) -> Data {
        let oid = String(repeating: "1", count: 40)
        return Data("1 \(xy) N... 100644 100644 100644 \(oid) \(oid) ".utf8) + path
    }
}
