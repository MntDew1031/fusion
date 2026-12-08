import Foundation
import XCTest
@testable import FusionCore

final class EditorIntentTests: XCTestCase {
    func testEverySourceBindingFieldParticipatesInEqualityAndIntentMatching() throws {
        let source = try makeSource(), baseline = try EditorTextCodec.decode(Data("baseline".utf8))
        var document = EditorDocument(source: source, baseline: baseline)
        try document.replaceText("edited")
        let close = document.makeCloseIntent(), save = try XCTUnwrap(document.makeSavePrecondition())
        let variants: [(String, EditorSourceBinding)] = [
            ("profileID", try copy(source, profileID: LocalProfileID())),
            ("windowID", try copy(source, windowID: UUID())),
            ("paneID", try copy(source, paneID: UUID())),
            ("grantID", try copy(source, grantID: ProjectGrantID())),
            ("grantRevision", try copy(source, grantRevision: 2)),
            ("authorityEpoch", try copy(source, authorityEpoch: UUID())),
            ("rootIdentity", try copy(source, rootIdentity: ProjectFileIdentity(bytes: Data([9])))),
            ("relativePath", try copy(source, relativePath: path(Data("other.txt".utf8)))),
            ("fileIdentity", try copy(source, fileIdentity: ProjectFileIdentity(bytes: Data([8]))))
        ]
        XCTAssertEqual(source, try copy(source))
        XCTAssertTrue(document.matches(close)); XCTAssertTrue(document.matches(save))
        for (field, variant) in variants {
            XCTAssertNotEqual(source, variant, field)
            var rebound = EditorDocument(id: document.id, source: variant, baseline: baseline)
            try rebound.replaceText("edited")
            XCTAssertFalse(rebound.matches(close), field)
            XCTAssertFalse(rebound.matches(save), field)
        }
        var unbound = EditorDocument(id: document.id, baseline: baseline)
        try unbound.replaceText("edited")
        XCTAssertFalse(unbound.matches(close)); XCTAssertFalse(unbound.matches(save))
    }

    func testSourceRejectsRootPathAndZeroGrantRevision() throws {
        let source = try makeSource()
        XCTAssertThrowsError(try copy(source, grantRevision: 0)) { XCTAssertEqual($0 as? ProjectError, .invalidRevision) }
        XCTAssertThrowsError(try copy(source, relativePath: .root)) { XCTAssertEqual($0 as? ProjectError, .invalidPath) }
        XCTAssertEqual(try copy(source, grantRevision: UInt64.max).grantRevision, UInt64.max)
    }

    func testSourcePathsRemainByteDistinctWhenUnicodeOrLossyDisplayCollides() throws {
        let original = try makeSource()
        let composed = try copy(original, relativePath: path(Data("é".utf8)))
        let decomposed = try copy(original, relativePath: path(Data("e\u{301}".utf8)))
        XCTAssertEqual(composed.relativePath.components[0].displayName, decomposed.relativePath.components[0].displayName)
        XCTAssertNotEqual(composed, decomposed)
        let invalidA = try copy(original, relativePath: path(Data([0xFF])))
        let invalidB = try copy(original, relativePath: path(Data([0xFE])))
        XCTAssertEqual(invalidA.relativePath.components[0].displayName, invalidB.relativePath.components[0].displayName)
        XCTAssertNotEqual(invalidA, invalidB)
        XCTAssertNotEqual(try copy(original, relativePath: path(Data("A".utf8))),
                          try copy(original, relativePath: path(Data("a".utf8))))
    }

    func testCloseIntentBindsExactRevisionAndCannotDiscardEditsAfterUndoToOriginal() throws {
        var document = EditorDocument(source: try makeSource(), baseline: try EditorTextCodec.decode(Data("baseline".utf8)))
        let initial = document.makeCloseIntent(), otherIntent = document.makeCloseIntent()
        XCTAssertNotEqual(initial.id, otherIntent.id)
        XCTAssertTrue(document.matches(initial)); XCTAssertTrue(document.matches(otherIntent))
        // Matching is only half the contract: the UI owns the outstanding token.
        var outstanding: UUID? = otherIntent.id
        XCTAssertFalse(outstanding == initial.id && document.matches(initial))
        XCTAssertTrue(outstanding == otherIntent.id && document.matches(otherIntent))
        outstanding = nil
        XCTAssertFalse(outstanding == otherIntent.id && document.matches(otherIntent))
        try document.replaceText("edited")
        XCTAssertFalse(document.matches(initial))
        let edited = document.makeCloseIntent()
        try document.replaceText("baseline")
        XCTAssertFalse(document.isModified)
        XCTAssertFalse(document.matches(initial)); XCTAssertFalse(document.matches(edited))
        XCTAssertTrue(document.matches(document.makeCloseIntent()))
    }

    func testWrongDocumentNeverMatchesCloseOrSaveIntentEvenWithIdenticalSourceAndText() throws {
        let source = try makeSource(), baseline = try EditorTextCodec.decode(Data("baseline".utf8))
        var first = EditorDocument(source: source, baseline: baseline)
        var second = EditorDocument(source: source, baseline: baseline)
        try first.replaceText("edited"); try second.replaceText("edited")
        XCTAssertFalse(second.matches(first.makeCloseIntent()))
        XCTAssertFalse(second.matches(try XCTUnwrap(first.makeSavePrecondition())))
    }

    func testSavePreconditionCapturesBytesAndRevisionWithoutMutatingOrMarkingSaved() throws {
        var document = EditorDocument(source: try makeSource(), baseline: try EditorTextCodec.decode(Data("baseline".utf8)))
        XCTAssertNil(document.makeSavePrecondition())
        try document.replaceText("first edit")
        let first = try XCTUnwrap(document.makeSavePrecondition()), duplicate = try XCTUnwrap(document.makeSavePrecondition())
        XCTAssertNotEqual(first.id, duplicate.id); XCTAssertTrue(document.matches(first))
        XCTAssertEqual(first.documentID, document.id); XCTAssertEqual(first.source, document.source)
        XCTAssertEqual(first.baselineBytes, Data("baseline".utf8)); XCTAssertEqual(first.proposedBytes, Data("first edit".utf8))
        XCTAssertEqual(first.evaluate(currentBytes: Data("baseline".utf8)), .matchesBaseline)
        XCTAssertEqual(first.evaluate(currentBytes: Data("externally changed".utf8)), .changed)
        XCTAssertEqual(first.evaluate(currentBytes: nil), .missing)
        XCTAssertEqual(first.evaluate(currentBytes: Data()), .changed)
        XCTAssertTrue(document.isModified); XCTAssertEqual(document.revision, 2)
        try document.replaceText("newer edit")
        XCTAssertFalse(document.matches(first)); XCTAssertEqual(first.proposedBytes, Data("first edit".utf8))
        XCTAssertTrue(document.isModified); XCTAssertEqual(document.text, "newer edit")
        try document.replaceText("first edit")
        XCTAssertFalse(document.matches(first), "Returning to the same bytes does not revive a submitted revision")
    }

    func testByteComparisonDistinguishesMissingEmptyAndCanonicalEquivalentExternalBytes() throws {
        var empty = EditorDocument(baseline: try EditorTextCodec.decode(Data()))
        try empty.replaceText("new")
        let emptySave = try XCTUnwrap(empty.makeSavePrecondition())
        XCTAssertEqual(emptySave.evaluate(currentBytes: Data()), .matchesBaseline)
        XCTAssertEqual(emptySave.evaluate(currentBytes: nil), .missing)
        var unicode = EditorDocument(baseline: try EditorTextCodec.decode(Data("é".utf8)))
        try unicode.replaceText("edited")
        XCTAssertEqual(unicode.makeSavePrecondition()?.evaluate(currentBytes: Data("e\u{301}".utf8)), .changed)
    }

    func testByteMatchDoesNotClaimSourceIdentityOrCommitSuccess() throws {
        let source = try makeSource(), baseline = try EditorTextCodec.decode(Data("baseline".utf8))
        var original = EditorDocument(source: source, baseline: baseline)
        try original.replaceText("proposed")
        let proposal = try XCTUnwrap(original.makeSavePrecondition())
        var replaced = EditorDocument(id: original.id,
            source: try copy(source, fileIdentity: ProjectFileIdentity(bytes: Data([99]))), baseline: baseline)
        try replaced.replaceText("proposed")
        // Equal bytes alone cannot establish an unchanged filesystem object.
        XCTAssertEqual(proposal.evaluate(currentBytes: replaced.baseline.bytes), .matchesBaseline)
        XCTAssertFalse(replaced.matches(proposal))
        XCTAssertTrue(original.isModified); XCTAssertTrue(replaced.isModified)
    }

    func testIntentAndBindingDescriptionsRedactPathsIdentitiesAndContent() throws {
        let source = try makeSource(), baseline = try EditorTextCodec.decode(Data("private-baseline".utf8))
        var document = EditorDocument(source: source, baseline: baseline)
        try document.replaceText("private-edited")
        let close = document.makeCloseIntent(), save = try XCTUnwrap(document.makeSavePrecondition())
        XCTAssertEqual(String(describing: source), "EditorSourceBinding([redacted])")
        XCTAssertEqual(String(reflecting: source), "EditorSourceBinding([redacted])")
        XCTAssertEqual(String(describing: close), "EditorCloseIntent([redacted])")
        XCTAssertEqual(String(reflecting: close), "EditorCloseIntent([redacted])")
        XCTAssertEqual(String(describing: save), "EditorSaveBytePrecondition([redacted])")
        XCTAssertEqual(String(reflecting: save), "EditorSaveBytePrecondition([redacted])")
    }

    private func path(_ name: Data) throws -> ProjectRelativePath {
        try ProjectRelativePath(components: [ProjectRawName(bytes: name)])
    }

    private func makeSource() throws -> EditorSourceBinding {
        try EditorSourceBinding(profileID: LocalProfileID(), windowID: UUID(), paneID: UUID(), grantID: ProjectGrantID(),
            grantRevision: 1, authorityEpoch: UUID(), rootIdentity: ProjectFileIdentity(bytes: Data([1])),
            relativePath: path(Data("private-file.txt".utf8)), fileIdentity: ProjectFileIdentity(bytes: Data([2])))
    }

    private func copy(_ source: EditorSourceBinding, profileID: LocalProfileID? = nil, windowID: UUID? = nil,
                      paneID: UUID? = nil, grantID: ProjectGrantID? = nil, grantRevision: UInt64? = nil,
                      authorityEpoch: UUID? = nil, rootIdentity: ProjectFileIdentity? = nil,
                      relativePath: ProjectRelativePath? = nil, fileIdentity: ProjectFileIdentity? = nil) throws -> EditorSourceBinding {
        try EditorSourceBinding(profileID: profileID ?? source.profileID, windowID: windowID ?? source.windowID,
            paneID: paneID ?? source.paneID, grantID: grantID ?? source.grantID,
            grantRevision: grantRevision ?? source.grantRevision, authorityEpoch: authorityEpoch ?? source.authorityEpoch,
            rootIdentity: rootIdentity ?? source.rootIdentity, relativePath: relativePath ?? source.relativePath,
            fileIdentity: fileIdentity ?? source.fileIdentity)
    }
}
