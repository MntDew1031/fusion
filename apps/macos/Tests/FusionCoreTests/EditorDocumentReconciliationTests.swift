import CryptoKit
import Foundation
import XCTest
@testable import FusionCore

final class EditorDocumentReconciliationTests: XCTestCase {
    func testSubmittedBaselinePreservesCurrentBytesRevisionAndOriginalReadProvenance() throws {
        for current in ["B", "C", "A"] {
            let source = try source()
            var document = EditorDocument(source: source, baseline: snapshot("A"))
            try document.replaceText("B")
            try document.replaceText(current)
            let revision = document.revision, intent = document.makeCloseIntent()
            let target = try ProjectFileIdentity(bytes: Data([3]))
            XCTAssertTrue(document.reconcileSubmittedBaseline(documentID: document.id,
                expectedBaselineByteCount: 1, expectedBaselineSHA256: hash(Data("A".utf8)),
                expectedSource: source, submitted: snapshot("B"), committedFileIdentity: target))
            XCTAssertEqual(document.text, current)
            XCTAssertEqual(document.revision, revision)
            XCTAssertEqual(document.baseline.bytes, Data("B".utf8))
            XCTAssertEqual(document.isModified, current != "B")
            XCTAssertEqual(document.originalReadSource, source)
            XCTAssertEqual(document.source?.fileIdentity, target)
            XCTAssertEqual(document.source?.profileID, source.profileID)
            XCTAssertEqual(document.source?.windowID, source.windowID)
            XCTAssertEqual(document.source?.paneID, source.paneID)
            XCTAssertEqual(document.source?.grantID, source.grantID)
            XCTAssertEqual(document.source?.grantRevision, source.grantRevision)
            XCTAssertEqual(document.source?.authorityEpoch, source.authorityEpoch)
            XCTAssertEqual(document.source?.rootIdentity, source.rootIdentity)
            XCTAssertEqual(document.source?.relativePath, source.relativePath)
            XCTAssertFalse(document.matches(intent))
            if current != "B" {
                XCTAssertEqual(document.makeSavePrecondition()?.source?.fileIdentity, target)
                XCTAssertEqual(document.makeSavePrecondition()?.baselineBytes, Data("B".utf8))
            }
        }
    }

    func testForeignDocumentBaselineTargetAndFormatRejectWithoutMutation() throws {
        let original = try source(), target = try ProjectFileIdentity(bytes: Data([3]))
        var document = EditorDocument(source: original, baseline: snapshot("A"))
        try document.replaceText("C")
        let intent = document.makeCloseIntent(), revision = document.revision
        let variants: [(UUID, Int, String, EditorSourceBinding, EditorTextSnapshot, ProjectFileIdentity)] = [
            (UUID(), 1, hash(Data("A".utf8)), original, snapshot("B"), target),
            (document.id, 2, hash(Data("A".utf8)), original, snapshot("B"), target),
            (document.id, 1, hash(Data("X".utf8)), original, snapshot("B"), target),
            (document.id, 1, hash(Data("A".utf8)), try source(), snapshot("B"), target),
            (document.id, 1, hash(Data("A".utf8)), original, snapshot("B", format: .utf8WithBOM), target),
            (document.id, 1, hash(Data("A".utf8)), original, snapshot("B"), original.fileIdentity)
        ]
        for (id, count, digest, prior, submitted, next) in variants {
            XCTAssertFalse(document.reconcileSubmittedBaseline(documentID: id,
                expectedBaselineByteCount: count, expectedBaselineSHA256: digest,
                expectedSource: prior, submitted: submitted, committedFileIdentity: next))
            XCTAssertEqual(document.text, "C")
            XCTAssertEqual(document.baseline.bytes, Data("A".utf8))
            XCTAssertEqual(document.source, original)
            XCTAssertEqual(document.revision, revision)
            XCTAssertTrue(document.matches(intent))
        }
        var draft = EditorDocument(baseline: snapshot("A"))
        XCTAssertFalse(draft.reconcileSubmittedBaseline(documentID: draft.id,
            expectedBaselineByteCount: 1, expectedBaselineSHA256: hash(Data("A".utf8)),
            expectedSource: original, submitted: snapshot("B"), committedFileIdentity: target))
        XCTAssertNil(draft.source)
    }

    func testRepeatedReconciliationPreservesExplicitFormatAndRejectsOldReplay() throws {
        for format in [EditorTextFormat.utf8, .utf8WithBOM] {
            let original = try source()
            var document = EditorDocument(source: original, baseline: snapshot("A", format: format))
            let originalBaseline = document.baseline
            for (index, text) in ["\u{FEFF}e\u{301}\r\né\n", "\u{FEFF}\u{FEFF}x\ry\n", ""].enumerated() {
                try document.replaceText(text)
                let before = document.baseline, prior = try XCTUnwrap(document.source)
                let proposal = snapshot(text, format: format)
                XCTAssertTrue(document.reconcileSubmittedBaseline(documentID: document.id,
                    expectedBaselineByteCount: before.bytes.count, expectedBaselineSHA256: hash(before.bytes),
                    expectedSource: prior, submitted: proposal,
                    committedFileIdentity: try ProjectFileIdentity(bytes: Data([UInt8(index + 3)]))))
                XCTAssertFalse(document.isModified)
                XCTAssertEqual(Array(document.text.utf8), Array(text.utf8))
                XCTAssertEqual(document.baseline.format, format)
                XCTAssertEqual(document.baseline.bytes, try EditorTextCodec.encode(text, format: format))
                XCTAssertEqual(document.originalReadSource, original)
            }
            XCTAssertFalse(document.reconcileSubmittedBaseline(documentID: document.id,
                expectedBaselineByteCount: originalBaseline.bytes.count, expectedBaselineSHA256: hash(originalBaseline.bytes),
                expectedSource: original, submitted: snapshot("B", format: format),
                committedFileIdentity: try ProjectFileIdentity(bytes: Data([3]))))
        }
    }

    func testMaximumSubmittedSnapshotAdoptsExactPayloadWithoutChangingNewerText() throws {
        let original = try source()
        var document = EditorDocument(source: original, baseline: snapshot("A"))
        try document.replaceText("newer")
        let owned = Data(repeating: 0x61, count: EditorTextLimits.maximumFileBytes)
        let submitted = try EditorTextCodec.decodeOwnedSubmittedBytes(owned, format: .utf8)
        XCTAssertTrue(document.reconcileSubmittedBaseline(documentID: document.id,
            expectedBaselineByteCount: 1, expectedBaselineSHA256: hash(Data("A".utf8)),
            expectedSource: original, submitted: submitted,
            committedFileIdentity: try ProjectFileIdentity(bytes: Data([3]))))
        XCTAssertEqual(document.text, "newer")
        XCTAssertTrue(document.isModified)
        owned.withUnsafeBytes { a in document.baseline.bytes.withUnsafeBytes { b in XCTAssertEqual(a.baseAddress, b.baseAddress) } }
    }

    private func snapshot(_ text: String, format: EditorTextFormat = .utf8) -> EditorTextSnapshot {
        try! EditorTextCodec.decodeOwnedSubmittedBytes(EditorTextCodec.encode(text, format: format), format: format)
    }
    private func hash(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }
    private func source() throws -> EditorSourceBinding {
        try EditorSourceBinding(profileID: LocalProfileID(), windowID: UUID(), paneID: UUID(), grantID: ProjectGrantID(),
            grantRevision: 1, authorityEpoch: UUID(), rootIdentity: ProjectFileIdentity(bytes: Data([1])),
            relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data("file.txt".utf8))]),
            fileIdentity: ProjectFileIdentity(bytes: Data([2])))
    }
}
