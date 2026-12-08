import Foundation
import XCTest
@testable import FusionCore

final class EditorWriteAttemptTests: XCTestCase {
    func testCapturePreservesExactOriginalPreconditionIdentityAndBytes() throws {
        let source = try makeSource(), owner = UUID()
        var document = try makeDocument(source: source)
        try document.replaceText("proposed\r\nnext\n")
        let precondition = try XCTUnwrap(document.makeSavePrecondition())
        let attempt = try EditorWriteAttempt(precondition: precondition, ownerGeneration: owner)
        XCTAssertEqual(attempt.snapshot.preconditionID, precondition.id)
        XCTAssertEqual(attempt.snapshot.documentID, precondition.documentID)
        XCTAssertEqual(attempt.snapshot.revision, precondition.revision)
        XCTAssertEqual(attempt.snapshot.source, source)
        XCTAssertEqual(attempt.snapshot.baselineBytes, precondition.baselineBytes)
        XCTAssertEqual(attempt.snapshot.proposedBytes, precondition.proposedBytes)
        XCTAssertEqual(attempt.key.preconditionID, precondition.id)
        XCTAssertEqual(attempt.key.documentID, document.id)
        XCTAssertEqual(attempt.key.revision, document.revision)
        XCTAssertEqual(attempt.key.source, source)
        XCTAssertEqual(attempt.key.ownerGeneration, owner)
        XCTAssertEqual(attempt.phase, .prepared)
        XCTAssertFalse(attempt.cancellationRequested)
        XCTAssertFalse(attempt.commitMayHaveHappened)
        XCTAssertNil(attempt.outcome)
        XCTAssertTrue(document.isModified)
    }

    func testSamePreconditionCreatesFreshAttemptIDsWithoutReplacingCapturedID() throws {
        var document = try makeDocument()
        try document.replaceText("proposed")
        let precondition = try XCTUnwrap(document.makeSavePrecondition()), owner = UUID()
        let first = try EditorWriteAttempt(precondition: precondition, ownerGeneration: owner)
        let second = try EditorWriteAttempt(precondition: precondition, ownerGeneration: owner)
        XCTAssertNotEqual(first.key.attemptID, second.key.attemptID)
        XCTAssertNotEqual(first.key, second.key)
        XCTAssertEqual(first.snapshot, second.snapshot)
        XCTAssertEqual(first.key.preconditionID, precondition.id)
        XCTAssertEqual(second.key.preconditionID, precondition.id)
        let originalKey = first.key
        for _ in 0..<4 {
            XCTAssertNotEqual(document.makeSavePrecondition()?.id, precondition.id)
            XCTAssertTrue(first.matches(document: document, ownerGeneration: owner))
            XCTAssertTrue(second.matches(document: document, ownerGeneration: owner))
            XCTAssertEqual(first.key, originalKey)
        }
    }

    func testCapturePreservesEmptyMixedLineEndingAndCanonicalEquivalentByteChanges() throws {
        let cases: [(Data, Data)] = [
            (Data(), Data("new".utf8)),
            (Data("old".utf8), Data()),
            (Data("line\r\nnext\nlast\r".utf8), Data("line\nnext\r\nlast\r".utf8)),
            (Data("é".utf8), Data("e\u{301}".utf8)),
            (Data("e\u{301}".utf8), Data("é".utf8)),
        ]
        for (baseline, proposed) in cases {
            let attempt = try capture(baseline: baseline, proposed: proposed)
            XCTAssertEqual(attempt.snapshot.baselineBytes, baseline)
            XCTAssertEqual(attempt.snapshot.proposedBytes, proposed)
            XCTAssertEqual(attempt.evaluateSuppliedBytes(baseline), .matchesBaseline)
            XCTAssertEqual(attempt.evaluateSuppliedBytes(proposed), .changed)
        }
    }

    func testDifferingBOMInterpretationAndRepeatedLeadingFEFFRemainValidByteChanges() throws {
        let bom = Data([0xEF, 0xBB, 0xBF]), text = Data("same text\r\n".utf8)
        var baseline = text
        for _ in 0..<4 {
            let proposed = bom + baseline
            let attempt = try capture(baseline: baseline, proposed: proposed)
            XCTAssertEqual(attempt.snapshot.baselineBytes, baseline)
            XCTAssertEqual(attempt.snapshot.proposedBytes, proposed)
            XCTAssertEqual(attempt.evaluateSuppliedBytes(proposed), .changed)
            baseline = proposed
        }
    }

    func testBothPayloadsAcceptTheExactOneMiBEncodedByteBoundary() throws {
        let maximum = EditorTextLimits.maximumFileBytes
        let baseline = Data(repeating: 0x61, count: maximum)
        let proposed = Data([0xEF, 0xBB, 0xBF]) + Data(repeating: 0x62, count: maximum - 3)
        let attempt = try capture(baseline: baseline, proposed: proposed)
        XCTAssertEqual(attempt.snapshot.baselineBytes.count, maximum)
        XCTAssertEqual(attempt.snapshot.proposedBytes.count, maximum)
        XCTAssertEqual(attempt.snapshot.baselineBytes, baseline)
        XCTAssertEqual(attempt.snapshot.proposedBytes, proposed)
    }

    func testEitherOversizedPayloadRejectsBeforeTextValidation() throws {
        let tooLarge = Data(repeating: 0, count: EditorTextLimits.maximumFileBytes + 1)
        expectCaptureError(.byteLimit, baseline: tooLarge, proposed: Data("valid".utf8))
        expectCaptureError(.byteLimit, baseline: Data("valid".utf8), proposed: tooLarge)
        expectCaptureError(.byteLimit, baseline: tooLarge, proposed: tooLarge)
    }

    func testZeroRevisionAndBytewiseNoOpRejectAsInvalidPreconditions() throws {
        expectCaptureError(.invalidPrecondition, baseline: Data("base".utf8), proposed: Data("edit".utf8), revision: 0)
        for bytes in [Data(), Data("same\r\n".utf8), Data([0xEF, 0xBB, 0xBF]) + Data("same".utf8)] {
            expectCaptureError(.invalidPrecondition, baseline: bytes, proposed: bytes)
        }
        XCTAssertEqual(try capture(baseline: Data("base".utf8), proposed: Data("edit".utf8), revision: UInt64.max).snapshot.revision, UInt64.max)
    }

    func testEitherInvalidTextPayloadRejectsWithConstantInvalidTextError() throws {
        let invalid: [Data] = [Data([0xFF]), Data([0xC0, 0xAF]), Data([0xE2, 0x82]),
            Data([0xED, 0xA0, 0x80]), Data([0xF4, 0x90, 0x80, 0x80]),
            Data([0xFF, 0xFE, 0x61]), Data([0xFE, 0xFF, 0x61]),
            Data([0]), Data("before\0after".utf8), Data([0xEF, 0xBB, 0xBF, 0xFF])]
        for bytes in invalid {
            expectCaptureError(.invalidText, baseline: bytes, proposed: Data("valid".utf8))
            expectCaptureError(.invalidText, baseline: Data("valid".utf8), proposed: bytes)
        }
    }

    func testMutableFoundationBackingAliasesCannotMutateCapturedPayloads() throws {
        let size = 64
        let mutableBaseline = NSMutableData(data: Data(repeating: 0x61, count: size))
        let mutableProposed = NSMutableData(data: Data(repeating: 0x62, count: size))
        // No-copy aliases deliberately expose mutable Foundation storage. Keep
        // its owners alive until after every alias is no longer used.
        let baseline = Data(bytesNoCopy: mutableBaseline.mutableBytes, count: size, deallocator: .none)
        let proposed = Data(bytesNoCopy: mutableProposed.mutableBytes, count: size, deallocator: .none)
        let precondition = EditorSaveBytePrecondition(documentID: UUID(), revision: 2, source: nil,
            baselineBytes: baseline, proposedBytes: proposed)
        let attempt = try EditorWriteAttempt(precondition: precondition, ownerGeneration: UUID())
        let before = attempt
        mutableBaseline.resetBytes(in: NSRange(location: 0, length: size))
        mutableProposed.resetBytes(in: NSRange(location: 0, length: size))
        XCTAssertEqual(precondition.baselineBytes, Data(repeating: 0, count: size), "The fixture must actually mutate the input alias")
        XCTAssertEqual(precondition.proposedBytes, Data(repeating: 0, count: size))
        XCTAssertEqual(attempt.snapshot.baselineBytes, Data(repeating: 0x61, count: size))
        XCTAssertEqual(attempt.snapshot.proposedBytes, Data(repeating: 0x62, count: size))
        XCTAssertEqual(attempt, before)
        withExtendedLifetime((mutableBaseline, mutableProposed)) {}
    }

    func testReturnedPayloadCopiesAndAttemptCopiesHaveIndependentValueState() throws {
        var original = try capture(baseline: Data("baseline".utf8), proposed: Data("proposed".utf8))
        var copy = original
        var bytes = copy.snapshot.proposedBytes
        bytes.replaceSubrange(bytes.startIndex..<bytes.endIndex, with: Data("different".utf8))
        XCTAssertEqual(copy.snapshot.proposedBytes, Data("proposed".utf8))
        XCTAssertTrue(copy.begin(expecting: copy.key))
        XCTAssertTrue(copy.recordCommitMayHaveHappened(expecting: copy.key))
        XCTAssertEqual(original.phase, .prepared)
        XCTAssertFalse(original.commitMayHaveHappened)
        XCTAssertTrue(original.requestCancellation(expecting: original.key))
        XCTAssertEqual(original.outcome, .notCommitted(.cancelled))
        XCTAssertEqual(copy.phase, .running)
        XCTAssertNil(copy.outcome)
        XCTAssertEqual(copy.snapshot, original.snapshot)
    }

    func testNilSourceIsValidSuppliedContentWithoutAddingTargetOrSource() throws {
        var document = try makeDocument()
        try document.replaceText("proposed")
        let owner = UUID(), precondition = try XCTUnwrap(document.makeSavePrecondition())
        let attempt = try EditorWriteAttempt(precondition: precondition, ownerGeneration: owner)
        XCTAssertNil(attempt.snapshot.source); XCTAssertNil(attempt.key.source)
        XCTAssertTrue(attempt.matches(document: document, ownerGeneration: owner))
        XCTAssertFalse(attempt.matches(document: document, ownerGeneration: UUID()))
        XCTAssertTrue(document.isModified)
    }

    func testEveryKeyIdentityMismatchRejectsEveryEventWithoutMutation() throws {
        let source = try makeSource()
        var document = try makeDocument(source: source); try document.replaceText("proposed")
        let prepared = try EditorWriteAttempt(precondition: XCTUnwrap(document.makeSavePrecondition()), ownerGeneration: UUID())
        let key = prepared.key
        let variants: [(String, EditorWriteAttemptKey)] = [
            ("attempt", copy(key, attemptID: UUID())),
            ("precondition", copy(key, preconditionID: UUID())),
            ("document", copy(key, documentID: UUID())),
            ("revision", copy(key, revision: key.revision + 1)),
            ("source", copy(key, source: try copy(source, paneID: UUID()))),
            ("generation", copy(key, ownerGeneration: UUID())),
            ("nil source", EditorWriteAttemptKey(attemptID: key.attemptID, preconditionID: key.preconditionID,
                documentID: key.documentID, revision: key.revision, source: nil, ownerGeneration: key.ownerGeneration)),
        ]
        var running = prepared; XCTAssertTrue(running.begin(expecting: key))
        for initial in [prepared, running] {
            for (field, wrong) in variants {
                var candidate = initial
                XCTAssertFalse(candidate.begin(expecting: wrong), field)
                XCTAssertFalse(candidate.requestCancellation(expecting: wrong), field)
                XCTAssertFalse(candidate.recordCommitMayHaveHappened(expecting: wrong), field)
                XCTAssertFalse(candidate.receive(EditorWriteReport(key: wrong, disposition: .committed)), field)
                XCTAssertEqual(candidate, initial, field)
            }
        }
    }

    func testEverySourceFieldInvalidatesDocumentMatchingAndExactEventKey() throws {
        let source = try makeSource(), owner = UUID()
        var document = try makeDocument(source: source); try document.replaceText("proposed")
        let attempt = try EditorWriteAttempt(precondition: XCTUnwrap(document.makeSavePrecondition()), ownerGeneration: owner)
        let variants: [(String, EditorSourceBinding)] = [
            ("profile", try copy(source, profileID: LocalProfileID())),
            ("window", try copy(source, windowID: UUID())),
            ("pane", try copy(source, paneID: UUID())),
            ("grant", try copy(source, grantID: ProjectGrantID())),
            ("grant revision", try copy(source, grantRevision: 2)),
            ("authority epoch", try copy(source, authorityEpoch: UUID())),
            ("root identity", try copy(source, rootIdentity: ProjectFileIdentity(bytes: Data([9])))),
            ("raw relative path", try copy(source, relativePath: path(Data("other.txt".utf8)))),
            ("file identity", try copy(source, fileIdentity: ProjectFileIdentity(bytes: Data([8])))),
        ]
        for (field, variant) in variants {
            var rebound = EditorDocument(id: document.id, source: variant, baseline: document.baseline)
            try rebound.replaceText(document.text)
            XCTAssertEqual(rebound.revision, document.revision)
            XCTAssertFalse(attempt.matches(document: rebound, ownerGeneration: owner), field)
            var changed = attempt
            XCTAssertFalse(changed.begin(expecting: copy(attempt.key, source: variant)), field)
            XCTAssertEqual(changed, attempt, field)
        }
    }

    func testMatchesChecksDocumentRevisionBaselineProposedBytesAndOwnerDetachment() throws {
        let owner = UUID(), source = try makeSource()
        var document = try makeDocument(source: source); try document.replaceText("proposed")
        let attempt = try EditorWriteAttempt(precondition: XCTUnwrap(document.makeSavePrecondition()), ownerGeneration: owner)
        XCTAssertTrue(attempt.matches(document: document, ownerGeneration: owner))
        XCTAssertFalse(attempt.matches(document: document, ownerGeneration: UUID()), "Detachment must invalidate the owner stamp even when bytes stay equal")
        var wrongID = EditorDocument(source: source, baseline: document.baseline)
        try wrongID.replaceText(document.text)
        XCTAssertFalse(attempt.matches(document: wrongID, ownerGeneration: owner))
        var wrongBaseline = EditorDocument(id: document.id, source: source, baseline: try EditorTextCodec.decode(Data("other base".utf8)))
        try wrongBaseline.replaceText(document.text)
        XCTAssertFalse(attempt.matches(document: wrongBaseline, ownerGeneration: owner))
        var wrongProposal = EditorDocument(id: document.id, source: source, baseline: document.baseline)
        try wrongProposal.replaceText("other proposal")
        XCTAssertEqual(wrongProposal.revision, document.revision)
        XCTAssertFalse(attempt.matches(document: wrongProposal, ownerGeneration: owner))
        var detached = EditorDocument(id: document.id, baseline: document.baseline)
        try detached.replaceText(document.text)
        XCTAssertFalse(attempt.matches(document: detached, ownerGeneration: owner))
        try document.replaceText("later")
        XCTAssertFalse(attempt.matches(document: document, ownerGeneration: owner))
        try document.replaceText("proposed")
        XCTAssertFalse(attempt.matches(document: document, ownerGeneration: owner), "Revision ABA cannot revive a submission")
        try document.replaceText(document.baseline.text)
        XCTAssertNil(document.makeSavePrecondition())
        XCTAssertFalse(attempt.matches(document: document, ownerGeneration: owner))
    }

    func testSuppliedComparisonIsExactAndDoesNotChangeStateForOversizedInput() throws {
        let attempt = try capture(baseline: Data("é".utf8), proposed: Data("edited".utf8))
        let before = attempt
        XCTAssertEqual(attempt.evaluateSuppliedBytes(nil), .missing)
        XCTAssertEqual(attempt.evaluateSuppliedBytes(Data("é".utf8)), .matchesBaseline)
        XCTAssertEqual(attempt.evaluateSuppliedBytes(Data("e\u{301}".utf8)), .changed)
        XCTAssertEqual(attempt.evaluateSuppliedBytes(Data()), .changed)
        XCTAssertEqual(attempt.evaluateSuppliedBytes(Data([0xFF])), .changed)
        XCTAssertEqual(attempt.evaluateSuppliedBytes(Data(repeating: 0x61, count: EditorTextLimits.maximumFileBytes + 1)), .changed)
        XCTAssertEqual(attempt, before)
        let empty = try capture(baseline: Data(), proposed: Data("new".utf8))
        XCTAssertEqual(empty.evaluateSuppliedBytes(Data()), .matchesBaseline)
        XCTAssertEqual(empty.evaluateSuppliedBytes(nil), .missing)
    }

    func testAllSuppliedReportsLeaveOriginalAndLaterDocumentBytesAndDirtyStateUnchanged() throws {
        var document = try makeDocument(source: makeSource()); try document.replaceText("proposed")
        let owner = UUID(), captured = try XCTUnwrap(document.makeSavePrecondition())
        var later = document; try later.replaceText("later text")
        let originalRevision = document.revision, laterRevision = later.revision
        let reports: [EditorWriteReport.Disposition] = [.notCommitted(.cancelled), .notCommitted(.conflict(.missing)),
            .notCommitted(.conflict(.changed)), .notCommitted(.failed), .committed, .uncertain]
        for disposition in reports {
            var attempt = try EditorWriteAttempt(precondition: captured, ownerGeneration: owner)
            XCTAssertTrue(attempt.begin(expecting: attempt.key))
            XCTAssertTrue(attempt.receive(EditorWriteReport(key: attempt.key, disposition: disposition)))
            XCTAssertTrue(document.matches(captured))
            XCTAssertTrue(document.isModified); XCTAssertEqual(document.revision, originalRevision)
            XCTAssertEqual(document.text, "proposed")
            XCTAssertEqual(document.baseline.bytes, Data("baseline".utf8))
            XCTAssertTrue(later.isModified); XCTAssertEqual(later.revision, laterRevision)
            XCTAssertEqual(later.text, "later text")
            XCTAssertEqual(later.baseline.bytes, document.baseline.bytes)
            XCTAssertEqual(attempt.snapshot.proposedBytes, Data("proposed".utf8))
            XCTAssertFalse(attempt.matches(document: later, ownerGeneration: owner))
        }
    }

    func testDescriptionsAndErrorsNeverExposeSentinelPayloadPathOrIdentity() throws {
        let source = try makeSource()
        var document = try makeDocument(source: source); try document.replaceText("secret-proposed-sentinel")
        let attempt = try EditorWriteAttempt(precondition: XCTUnwrap(document.makeSavePrecondition()), ownerGeneration: UUID())
        let report = EditorWriteReport(key: attempt.key, disposition: .notCommitted(.conflict(.changed)))
        assertRedacted(attempt, "EditorWriteAttempt")
        assertRedacted(attempt.snapshot, "EditorWriteCapturedSnapshot")
        assertRedacted(attempt.key, "EditorWriteAttemptKey")
        assertRedacted(report, "EditorWriteReport")
        assertRedacted(report.disposition, "EditorWriteReport.Disposition")
        assertRedacted(EditorWriteFailure.conflict(.changed), "EditorWriteFailure")
        assertRedacted(EditorWriteConflict.changed, "EditorWriteConflict")
        assertRedacted(EditorWriteUncertainty.failureAfterCommitRisk, "EditorWriteUncertainty")
        for outcome in [EditorWriteOutcome.notCommitted(.failed), .committed, .uncertain(.reportedUncertain)] {
            assertRedacted(outcome, "EditorWriteOutcome")
        }
        for error in [EditorWriteAttemptError.invalidPrecondition, .byteLimit, .invalidText] {
            for output in [String(describing: error), String(reflecting: error)] {
                XCTAssertFalse(output.contains("sentinel"))
                XCTAssertFalse(output.contains(document.id.uuidString))
                XCTAssertFalse(output.contains(attempt.key.attemptID.uuidString))
            }
        }
    }

    private func makeDocument(source: EditorSourceBinding? = nil) throws -> EditorDocument {
        EditorDocument(source: source, baseline: try EditorTextCodec.decode(Data("baseline".utf8)))
    }

    private func capture(baseline: Data, proposed: Data, revision: UInt64 = 2) throws -> EditorWriteAttempt {
        try EditorWriteAttempt(precondition: EditorSaveBytePrecondition(documentID: UUID(), revision: revision,
            source: nil, baselineBytes: baseline, proposedBytes: proposed), ownerGeneration: UUID())
    }

    private func expectCaptureError(_ expected: EditorWriteAttemptError, baseline: Data, proposed: Data,
                                    revision: UInt64 = 2, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try capture(baseline: baseline, proposed: proposed, revision: revision), file: file, line: line) {
            XCTAssertEqual($0 as? EditorWriteAttemptError, expected, file: file, line: line)
        }
    }

    private func assertRedacted<T>(_ value: T, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(String(describing: value), "\(name)([redacted])", file: file, line: line)
        XCTAssertEqual(String(reflecting: value), "\(name)([redacted])", file: file, line: line)
    }

    private func copy(_ key: EditorWriteAttemptKey, attemptID: UUID? = nil, preconditionID: UUID? = nil,
                      documentID: UUID? = nil, revision: UInt64? = nil, source: EditorSourceBinding? = nil,
                      ownerGeneration: UUID? = nil) -> EditorWriteAttemptKey {
        EditorWriteAttemptKey(attemptID: attemptID ?? key.attemptID, preconditionID: preconditionID ?? key.preconditionID,
            documentID: documentID ?? key.documentID, revision: revision ?? key.revision,
            source: source ?? key.source, ownerGeneration: ownerGeneration ?? key.ownerGeneration)
    }

    private func path(_ bytes: Data) throws -> ProjectRelativePath {
        try ProjectRelativePath(components: [ProjectRawName(bytes: bytes)])
    }

    private func makeSource() throws -> EditorSourceBinding {
        try EditorSourceBinding(profileID: LocalProfileID(), windowID: UUID(), paneID: UUID(), grantID: ProjectGrantID(),
            grantRevision: 1, authorityEpoch: UUID(), rootIdentity: ProjectFileIdentity(bytes: Data([1])),
            relativePath: path(Data("private-path-sentinel.txt".utf8)), fileIdentity: ProjectFileIdentity(bytes: Data([2])))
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
