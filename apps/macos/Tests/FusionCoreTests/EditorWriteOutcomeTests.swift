import Foundation
import XCTest
@testable import FusionCore

final class EditorWriteOutcomeTests: XCTestCase {
    func testPreparedAdmissionOnlyAllowsBeginOrTerminalCancellation() throws {
        let original = try makeAttempt()
        XCTAssertEqual(original.phase, .prepared)
        XCTAssertFalse(original.cancellationRequested)
        XCTAssertFalse(original.commitMayHaveHappened)
        XCTAssertNil(original.outcome)

        for event in allEvents {
            var attempt = original
            let accepted = event.apply(to: &attempt, key: original.key)
            switch event {
            case .begin:
                XCTAssertTrue(accepted, event.name)
                assertState(attempt, phase: .running, cancelled: false, risk: false, outcome: nil)
            case .cancel:
                XCTAssertTrue(accepted, event.name)
                assertState(attempt, phase: .finished, cancelled: true, risk: false,
                            outcome: .notCommitted(.cancelled))
            case .risk, .report:
                XCTAssertFalse(accepted, event.name)
                XCTAssertEqual(attempt, original, event.name)
            }
            assertSubmission(attempt, equals: original, event.name)
        }
    }

    func testRunningControlEventsRespectEveryCancellationAndRiskOrdering() throws {
        for fixture in runningFixtures {
            let original = try makeRunningAttempt(fixture)
            for event in [Event.begin, .cancel, .risk] {
                var attempt = original
                let label = "\(fixture.name): \(event.name)"
                let accepted = event.apply(to: &attempt, key: original.key)
                switch event {
                case .begin:
                    XCTAssertFalse(accepted, label)
                    XCTAssertEqual(attempt, original, label)
                case .cancel:
                    XCTAssertEqual(accepted, !fixture.cancelled, label)
                    if fixture.cancelled {
                        XCTAssertEqual(attempt, original, label)
                    } else {
                        assertState(attempt, phase: .running, cancelled: true, risk: fixture.risk,
                                    outcome: nil, label)
                    }
                case .risk:
                    XCTAssertEqual(accepted, !fixture.risk, label)
                    if fixture.risk {
                        XCTAssertEqual(attempt, original, label)
                    } else {
                        assertState(attempt, phase: .running, cancelled: fixture.cancelled, risk: true,
                                    outcome: nil, label)
                    }
                case .report:
                    XCTFail("The control-event matrix must not contain reports")
                }
                assertSubmission(attempt, equals: original, label)
            }
        }
    }

    func testEveryReportResolvesAgainstTheLatchedRiskAndPreservesCancellation() throws {
        for fixture in runningFixtures {
            for report in reportCases {
                var attempt = try makeRunningAttempt(fixture)
                let original = attempt
                let label = "\(fixture.name): \(report.name)"
                XCTAssertTrue(attempt.receive(EditorWriteReport(key: attempt.key,
                                                               disposition: report.disposition)), label)
                assertState(attempt, phase: .finished, cancelled: fixture.cancelled,
                            risk: fixture.risk || report.establishesRisk,
                            outcome: fixture.risk ? report.withRisk : report.withoutRisk, label)
                assertSubmission(attempt, equals: original, label)
            }
        }
    }

    func testLateRiskAfterCancellationUpgradesEveryNegativeReportToUncertainty() throws {
        for report in reportCases.filter({ !$0.establishesRisk }) {
            var attempt = try makeAttempt()
            let original = attempt
            XCTAssertTrue(attempt.begin(expecting: attempt.key))
            XCTAssertTrue(attempt.requestCancellation(expecting: attempt.key))
            assertState(attempt, phase: .running, cancelled: true, risk: false, outcome: nil)

            // This is an observation, not permission to start a commit. The
            // cancellation signal preceded risk, but its report is resolved at risk.
            XCTAssertTrue(attempt.recordCommitMayHaveHappened(expecting: attempt.key), report.name)
            assertState(attempt, phase: .running, cancelled: true, risk: true, outcome: nil)
            XCTAssertTrue(attempt.receive(EditorWriteReport(key: attempt.key,
                                                           disposition: report.disposition)), report.name)
            assertState(attempt, phase: .finished, cancelled: true, risk: true,
                        outcome: report.withRisk, report.name)
            assertSubmission(attempt, equals: original, report.name)
        }
    }

    func testRunningCancellationAndComparisonsNeverManufactureCompletion() throws {
        for riskFirst in [false, true] {
            var attempt = try makeAttempt()
            XCTAssertTrue(attempt.begin(expecting: attempt.key))
            if riskFirst { XCTAssertTrue(attempt.recordCommitMayHaveHappened(expecting: attempt.key)) }
            XCTAssertTrue(attempt.requestCancellation(expecting: attempt.key))
            let cancelled = attempt
            XCTAssertEqual(attempt.evaluateSuppliedBytes(attempt.snapshot.baselineBytes), .matchesBaseline)
            XCTAssertEqual(attempt.evaluateSuppliedBytes(Data("different bytes".utf8)), .changed)
            XCTAssertEqual(attempt.evaluateSuppliedBytes(nil), .missing)
            XCTAssertEqual(attempt, cancelled)
            assertRejected(.begin, on: &attempt)
            assertRejected(.cancel, on: &attempt)
            assertState(attempt, phase: .running, cancelled: true, risk: riskFirst, outcome: nil)
        }
    }

    func testWrongExactKeyFieldsRejectEveryEventWithoutChangingStateOrSnapshot() throws {
        let prepared = try makeAttempt()
        let invalidKeys = try wrongKeys(for: prepared.key)
        let states = [prepared] + runningFixtures.map { fixture in
            var copy = prepared
            XCTAssertTrue(copy.begin(expecting: copy.key))
            applySetup(fixture.setup, to: &copy)
            return copy
        }

        for state in states {
            for (field, wrongKey) in invalidKeys {
                XCTAssertNotEqual(wrongKey, state.key, field)
                for event in allEvents {
                    var attempt = state
                    let label = "\(field): \(event.name)"
                    XCTAssertFalse(event.apply(to: &attempt, key: wrongKey), label)
                    XCTAssertEqual(attempt, state, label)
                    assertSubmission(attempt, equals: state, label)
                }
            }
        }
    }

    func testSiblingAttemptsFromOnePreconditionCannotAcceptEachOthersEvents() throws {
        let document = try makeDocument()
        let precondition = try XCTUnwrap(document.makeSavePrecondition())
        let generation = UUID()
        var first = try EditorWriteAttempt(precondition: precondition, ownerGeneration: generation)
        let sibling = try EditorWriteAttempt(precondition: precondition, ownerGeneration: generation)
        XCTAssertEqual(first.snapshot, sibling.snapshot)
        XCTAssertEqual(first.key.preconditionID, sibling.key.preconditionID)
        XCTAssertNotEqual(first.key.attemptID, sibling.key.attemptID)
        let prepared = first
        for event in allEvents {
            XCTAssertFalse(event.apply(to: &first, key: sibling.key), event.name)
            XCTAssertEqual(first, prepared, event.name)
        }
        XCTAssertTrue(first.begin(expecting: first.key))
        let running = first
        for event in allEvents {
            XCTAssertFalse(event.apply(to: &first, key: sibling.key), event.name)
            XCTAssertEqual(first, running, event.name)
        }
    }

    func testEveryTerminalOutcomeRejectsAllLaterEventsIncludingCancellationAndRisk() throws {
        var cancelledBeforeBegin = try makeAttempt()
        XCTAssertTrue(cancelledBeforeBegin.requestCancellation(expecting: cancelledBeforeBegin.key))
        var terminals = [cancelledBeforeBegin]
        for fixture in runningFixtures {
            for report in reportCases {
                var attempt = try makeRunningAttempt(fixture)
                XCTAssertTrue(attempt.receive(EditorWriteReport(key: attempt.key,
                                                               disposition: report.disposition)))
                terminals.append(attempt)
            }
        }

        for terminal in terminals {
            XCTAssertEqual(terminal.phase, .finished)
            XCTAssertNotNil(terminal.outcome)
            for event in allEvents {
                var attempt = terminal
                assertRejected(event, on: &attempt)
                XCTAssertEqual(attempt, terminal, event.name)
                assertSubmission(attempt, equals: terminal, event.name)
            }
        }
    }

    func testCommittedReportAfterCancellationCannotBeErasedOrCalledRollback() throws {
        for riskFirst in [false, true] {
            var attempt = try makeAttempt()
            let submitted = attempt
            XCTAssertTrue(attempt.begin(expecting: attempt.key))
            if riskFirst { XCTAssertTrue(attempt.recordCommitMayHaveHappened(expecting: attempt.key)) }
            XCTAssertTrue(attempt.requestCancellation(expecting: attempt.key))
            XCTAssertTrue(attempt.receive(EditorWriteReport(key: attempt.key, disposition: .committed)))
            assertState(attempt, phase: .finished, cancelled: true, risk: true, outcome: .committed)
            assertSubmission(attempt, equals: submitted)
            assertRejected(.cancel, on: &attempt)
            for report in reportCases {
                assertRejected(.report(report), on: &attempt)
                XCTAssertEqual(attempt.outcome, .committed)
            }
        }
    }

    func testIndependentValueCopiesKeepSameKeyButDoNotShareMutationOrGlobalAuthority() throws {
        let prepared = try makeAttempt()
        var cancelled = prepared
        var committed = prepared
        var uncertain = prepared
        XCTAssertEqual(cancelled.key, committed.key)
        XCTAssertTrue(cancelled.requestCancellation(expecting: cancelled.key))
        XCTAssertEqual(committed, prepared)
        XCTAssertEqual(uncertain, prepared)

        XCTAssertTrue(committed.begin(expecting: committed.key))
        XCTAssertTrue(committed.receive(EditorWriteReport(key: committed.key, disposition: .committed)))
        XCTAssertEqual(uncertain, prepared)
        XCTAssertTrue(uncertain.begin(expecting: uncertain.key))
        XCTAssertTrue(uncertain.recordCommitMayHaveHappened(expecting: uncertain.key))
        XCTAssertTrue(uncertain.receive(EditorWriteReport(key: uncertain.key,
                                                         disposition: .notCommitted(.failed))))
        assertState(prepared, phase: .prepared, cancelled: false, risk: false, outcome: nil)
        assertState(cancelled, phase: .finished, cancelled: true, risk: false,
                    outcome: .notCommitted(.cancelled))
        assertState(committed, phase: .finished, cancelled: false, risk: true, outcome: .committed)
        assertState(uncertain, phase: .finished, cancelled: false, risk: true,
                    outcome: .uncertain(.failureAfterCommitRisk))
        for copy in [cancelled, committed, uncertain] { assertSubmission(copy, equals: prepared) }
    }

    func testAnyCompletionLeavesCapturedAndNewerDocumentBytesDirtyAndUnchanged() throws {
        let capturedDocument = try makeDocument()
        var newerDocument = capturedDocument
        try newerDocument.replaceText("newer e\u{301} edit\r\n")
        let capturedBytes = try XCTUnwrap(capturedDocument.makeSavePrecondition())
        let newerBytes = try XCTUnwrap(newerDocument.makeSavePrecondition())
        let generation = UUID()

        for fixture in runningFixtures {
            for report in reportCases {
                var attempt = try EditorWriteAttempt(precondition: capturedBytes, ownerGeneration: generation)
                let submitted = attempt
                XCTAssertTrue(attempt.begin(expecting: attempt.key))
                applySetup(fixture.setup, to: &attempt)
                XCTAssertTrue(attempt.receive(EditorWriteReport(key: attempt.key,
                                                               disposition: report.disposition)))
                XCTAssertTrue(attempt.matches(document: capturedDocument, ownerGeneration: generation))
                XCTAssertFalse(attempt.matches(document: newerDocument, ownerGeneration: generation))
                XCTAssertTrue(capturedDocument.isModified)
                XCTAssertTrue(newerDocument.isModified)
                XCTAssertEqual(capturedDocument.revision, capturedBytes.revision)
                XCTAssertEqual(newerDocument.revision, newerBytes.revision)
                XCTAssertEqual(capturedDocument.makeSavePrecondition()?.baselineBytes, capturedBytes.baselineBytes)
                XCTAssertEqual(capturedDocument.makeSavePrecondition()?.proposedBytes, capturedBytes.proposedBytes)
                XCTAssertEqual(newerDocument.makeSavePrecondition()?.baselineBytes, newerBytes.baselineBytes)
                XCTAssertEqual(newerDocument.makeSavePrecondition()?.proposedBytes, newerBytes.proposedBytes)
                assertSubmission(attempt, equals: submitted)
            }
        }
    }

    private struct ReportCase {
        let name: String
        let disposition: EditorWriteReport.Disposition
        let withoutRisk: EditorWriteOutcome
        let withRisk: EditorWriteOutcome
        let establishesRisk: Bool
    }

    // Literal expected outcomes are independently taken from the reviewed table,
    // not obtained from the implementation's resolution code.
    private var reportCases: [ReportCase] {
        [
            ReportCase(name: "cancelled", disposition: .notCommitted(.cancelled),
                       withoutRisk: .notCommitted(.cancelled), withRisk: .uncertain(.cancellationAfterCommitRisk),
                       establishesRisk: false),
            ReportCase(name: "missing", disposition: .notCommitted(.conflict(.missing)),
                       withoutRisk: .notCommitted(.conflict(.missing)), withRisk: .uncertain(.conflictAfterCommitRisk),
                       establishesRisk: false),
            ReportCase(name: "changed", disposition: .notCommitted(.conflict(.changed)),
                       withoutRisk: .notCommitted(.conflict(.changed)), withRisk: .uncertain(.conflictAfterCommitRisk),
                       establishesRisk: false),
            ReportCase(name: "failed", disposition: .notCommitted(.failed),
                       withoutRisk: .notCommitted(.failed), withRisk: .uncertain(.failureAfterCommitRisk),
                       establishesRisk: false),
            ReportCase(name: "committed", disposition: .committed,
                       withoutRisk: .committed, withRisk: .committed, establishesRisk: true),
            ReportCase(name: "reported uncertain", disposition: .uncertain,
                       withoutRisk: .uncertain(.reportedUncertain), withRisk: .uncertain(.reportedUncertain),
                       establishesRisk: true)
        ]
    }

    private enum Event {
        case begin, cancel, risk, report(ReportCase)

        var name: String {
            switch self {
            case .begin: return "begin"
            case .cancel: return "cancel"
            case .risk: return "risk"
            case .report(let report): return "report \(report.name)"
            }
        }

        func apply(to attempt: inout EditorWriteAttempt, key: EditorWriteAttemptKey) -> Bool {
            switch self {
            case .begin: return attempt.begin(expecting: key)
            case .cancel: return attempt.requestCancellation(expecting: key)
            case .risk: return attempt.recordCommitMayHaveHappened(expecting: key)
            case .report(let report):
                return attempt.receive(EditorWriteReport(key: key, disposition: report.disposition))
            }
        }
    }

    private struct RunningFixture {
        let name: String
        let setup: [Event]
        let cancelled: Bool
        let risk: Bool
    }

    private var runningFixtures: [RunningFixture] {
        [
            RunningFixture(name: "running", setup: [], cancelled: false, risk: false),
            RunningFixture(name: "cancel only", setup: [.cancel], cancelled: true, risk: false),
            RunningFixture(name: "risk only", setup: [.risk], cancelled: false, risk: true),
            RunningFixture(name: "cancel then risk", setup: [.cancel, .risk], cancelled: true, risk: true),
            RunningFixture(name: "risk then cancel", setup: [.risk, .cancel], cancelled: true, risk: true)
        ]
    }

    private var allEvents: [Event] { [.begin, .cancel, .risk] + reportCases.map(Event.report) }

    private func makeDocument() throws -> EditorDocument {
        let source = try makeSource()
        var document = try EditorDocument(source: source,
                                          baseline: EditorTextCodec.decode(Data("baseline é\r\n".utf8)))
        try document.replaceText("submitted e\u{301}\n")
        return document
    }

    private func makeAttempt() throws -> EditorWriteAttempt {
        try EditorWriteAttempt(precondition: XCTUnwrap(makeDocument().makeSavePrecondition()),
                               ownerGeneration: UUID())
    }

    private func makeRunningAttempt(_ fixture: RunningFixture) throws -> EditorWriteAttempt {
        var attempt = try makeAttempt()
        XCTAssertTrue(attempt.begin(expecting: attempt.key))
        applySetup(fixture.setup, to: &attempt)
        assertState(attempt, phase: .running, cancelled: fixture.cancelled, risk: fixture.risk,
                    outcome: nil, fixture.name)
        return attempt
    }

    private func applySetup(_ events: [Event], to attempt: inout EditorWriteAttempt) {
        for event in events {
            let key = attempt.key
            XCTAssertTrue(event.apply(to: &attempt, key: key), event.name)
        }
    }

    private func assertState(_ attempt: EditorWriteAttempt, phase: EditorWriteAttempt.Phase,
                             cancelled: Bool, risk: Bool, outcome: EditorWriteOutcome?, _ label: String = "",
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(attempt.phase, phase, label, file: file, line: line)
        XCTAssertEqual(attempt.cancellationRequested, cancelled, label, file: file, line: line)
        XCTAssertEqual(attempt.commitMayHaveHappened, risk, label, file: file, line: line)
        XCTAssertEqual(attempt.outcome, outcome, label, file: file, line: line)
    }

    private func assertSubmission(_ attempt: EditorWriteAttempt, equals original: EditorWriteAttempt,
                                  _ label: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(attempt.key, original.key, label, file: file, line: line)
        XCTAssertEqual(attempt.snapshot, original.snapshot, label, file: file, line: line)
        XCTAssertEqual(attempt.snapshot.baselineBytes, original.snapshot.baselineBytes, label, file: file, line: line)
        XCTAssertEqual(attempt.snapshot.proposedBytes, original.snapshot.proposedBytes, label, file: file, line: line)
    }

    private func assertRejected(_ event: Event, on attempt: inout EditorWriteAttempt,
                                file: StaticString = #filePath, line: UInt = #line) {
        let before = attempt
        XCTAssertFalse(event.apply(to: &attempt, key: before.key), event.name, file: file, line: line)
        XCTAssertEqual(attempt, before, event.name, file: file, line: line)
    }

    private func makeSource() throws -> EditorSourceBinding {
        try EditorSourceBinding(profileID: LocalProfileID(), windowID: UUID(), paneID: UUID(),
            grantID: ProjectGrantID(), grantRevision: 1, authorityEpoch: UUID(),
            rootIdentity: ProjectFileIdentity(bytes: Data([1])),
            relativePath: ProjectRelativePath(components: [ProjectRawName(bytes: Data("source-é.txt".utf8))]),
            fileIdentity: ProjectFileIdentity(bytes: Data([2])))
    }

    private func wrongKeys(for key: EditorWriteAttemptKey) throws -> [(String, EditorWriteAttemptKey)] {
        let source = try XCTUnwrap(key.source)
        func replacing(attemptID: UUID? = nil, preconditionID: UUID? = nil, documentID: UUID? = nil,
                       revision: UInt64? = nil, source: EditorSourceBinding? = nil,
                       ownerGeneration: UUID? = nil) -> EditorWriteAttemptKey {
            EditorWriteAttemptKey(attemptID: attemptID ?? key.attemptID,
                preconditionID: preconditionID ?? key.preconditionID, documentID: documentID ?? key.documentID,
                revision: revision ?? key.revision, source: source ?? key.source,
                ownerGeneration: ownerGeneration ?? key.ownerGeneration)
        }
        func changedSource(profileID: LocalProfileID? = nil, windowID: UUID? = nil, paneID: UUID? = nil,
                           grantID: ProjectGrantID? = nil, grantRevision: UInt64? = nil,
                           authorityEpoch: UUID? = nil, rootIdentity: ProjectFileIdentity? = nil,
                           relativePath: ProjectRelativePath? = nil,
                           fileIdentity: ProjectFileIdentity? = nil) throws -> EditorSourceBinding {
            try EditorSourceBinding(profileID: profileID ?? source.profileID, windowID: windowID ?? source.windowID,
                paneID: paneID ?? source.paneID, grantID: grantID ?? source.grantID,
                grantRevision: grantRevision ?? source.grantRevision,
                authorityEpoch: authorityEpoch ?? source.authorityEpoch,
                rootIdentity: rootIdentity ?? source.rootIdentity, relativePath: relativePath ?? source.relativePath,
                fileIdentity: fileIdentity ?? source.fileIdentity)
        }

        var variants: [(String, EditorWriteAttemptKey)] = [
            ("attemptID", replacing(attemptID: UUID())),
            ("preconditionID", replacing(preconditionID: UUID())),
            ("documentID", replacing(documentID: UUID())),
            ("revision", replacing(revision: key.revision + 1)),
            ("ownerGeneration", replacing(ownerGeneration: UUID())),
            ("nil source", EditorWriteAttemptKey(attemptID: key.attemptID, preconditionID: key.preconditionID,
                documentID: key.documentID, revision: key.revision, source: nil, ownerGeneration: key.ownerGeneration))
        ]
        let sources: [(String, EditorSourceBinding)] = [
            ("source profile", try changedSource(profileID: LocalProfileID())),
            ("source window", try changedSource(windowID: UUID())),
            ("source pane", try changedSource(paneID: UUID())),
            ("source grant", try changedSource(grantID: ProjectGrantID())),
            ("source grant revision", try changedSource(grantRevision: 2)),
            ("source recovery epoch", try changedSource(authorityEpoch: UUID())),
            ("source root", try changedSource(rootIdentity: ProjectFileIdentity(bytes: Data([3])))),
            ("source exact path bytes", try changedSource(relativePath: ProjectRelativePath(components: [
                ProjectRawName(bytes: Data("source-e\u{301}.txt".utf8))
            ]))),
            ("source file", try changedSource(fileIdentity: ProjectFileIdentity(bytes: Data([4]))))
        ]
        variants.append(contentsOf: sources.map { ($0.0, replacing(source: $0.1)) })
        return variants
    }
}
