import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Headless ownership tests only. No picker, URL, security scope or filesystem
/// write is created by these fixtures.
@MainActor
final class ProjectFileWriteConsentBrokerTests: XCTestCase {
    func testReservationPrecedesCaptureAndActualBufferDocumentAliasIsRetained() async throws {
        let budget = ProjectResourceBudget(), fixture = try WriteConsentFixture()
        let ticket = try fixture.requireTicket()
        var captureObserved = false
        let broker = ProjectFileWriteConsentBroker(budget: budget, captureAttempt: {
            captureObserved = true
            XCTAssertEqual(budget.snapshot().count(.activeSourceSave), 1)
            XCTAssertEqual(budget.snapshot().count(.retainedSourceSaveByte), 3_571_712)
        })
        let consent = try broker.request(ticket: ticket)
        XCTAssertTrue(captureObserved)
        XCTAssertEqual(consent.context.bufferID, consent.context.documentID,
                       "EditorBufferStore deliberately aliases these semantic fields")
        let authorization = try broker.confirmConsent(id: consent.id)
        var mint: ProjectFileWriteAuthorization.Mint? = try await authorization.claimMint()
        XCTAssertEqual(mint?.context, consent.context)
        XCTAssertEqual(mint?.key, authorization.attemptKey)
        XCTAssertEqual(budget.snapshot().count(.activeSourceSave), 1)
        mint = nil
        assertBalanced(budget)
    }

    func testNoQueueAndForeignCallbacksDoNotDisturbCurrentConsent() throws {
        let budget = ProjectResourceBudget(), first = try WriteConsentFixture(), second = try WriteConsentFixture()
        let broker = ProjectFileWriteConsentBroker(budget: budget)
        let consent = try broker.request(ticket: first.requireTicket())
        XCTAssertThrowsError(try broker.request(ticket: second.requireTicket())) {
            XCTAssertEqual($0 as? ProjectFileWriteConsentError, .busy)
        }
        XCTAssertThrowsError(try broker.confirmConsent(id: UUID())) {
            XCTAssertEqual($0 as? ProjectFileWriteConsentError, .staleCallback)
        }
        XCTAssertFalse(broker.cancelConsent(id: UUID()))
        XCTAssertEqual(broker.consent?.id, consent.id)
        XCTAssertTrue(broker.cancelConsent(id: consent.id))
        XCTAssertThrowsError(try broker.confirmConsent(id: consent.id))
        assertBalanced(budget)
    }

    func testSharedBudgetMakesSaveSlotProcessWideAcrossBrokers() throws {
        let budget = ProjectResourceBudget(), first = try WriteConsentFixture(), second = try WriteConsentFixture()
        let brokerA = ProjectFileWriteConsentBroker(budget: budget)
        let brokerB = ProjectFileWriteConsentBroker(budget: budget)
        let consent = try brokerA.request(ticket: first.requireTicket())
        XCTAssertThrowsError(try brokerB.request(ticket: second.requireTicket())) {
            XCTAssertEqual($0 as? ProjectResourceBudget.Failure, .capacity(.activeSourceSave, .process))
        }
        XCTAssertEqual(brokerB.state, .idle)
        XCTAssertTrue(brokerA.cancelConsent(id: consent.id))
        assertBalanced(budget)
    }

    func testTicketIssuanceRejectsWrongDocumentMissingSourceAndSourceSideMismatches() throws {
        let fixture = try WriteConsentFixture()
        XCTAssertNil(fixture.ticket(documentID: UUID()))
        XCTAssertNil(fixture.ticket(bufferID: UUID()))
        XCTAssertNil(fixture.ticket(sourceGeneration: UUID()))
        XCTAssertNil(try WriteConsentFixture(includeSource: false).ticket())
        let detached = try WriteConsentFixture()
        detached.store.detachSource()
        XCTAssertNil(detached.ticket())
        XCTAssertNil(try WriteConsentFixture(sourceProfileID: LocalProfileID()).ticket())
        XCTAssertNil(try WriteConsentFixture(sourceWindowID: UUID()).ticket())
        XCTAssertNil(try WriteConsentFixture(sourcePaneID: UUID()).ticket())
        XCTAssertNil(try WriteConsentFixture(sourceGrantID: ProjectGrantID()).ticket())
        XCTAssertNil(try WriteConsentFixture(sourceGrantRevision: 99).ticket())
        XCTAssertNil(try WriteConsentFixture(
            sourceRootIdentity: ProjectFileIdentity(bytes: Data([99]))).ticket())
    }

    func testTicketIsOneUseAndCannotBeReplayedAfterCancellation() throws {
        let budget = ProjectResourceBudget(), fixture = try WriteConsentFixture()
        let ticket = try fixture.requireTicket()
        let broker = ProjectFileWriteConsentBroker(budget: budget)
        let consent = try broker.request(ticket: ticket)
        XCTAssertTrue(broker.cancelConsent(id: consent.id))
        XCTAssertThrowsError(try broker.request(ticket: ticket)) {
            XCTAssertEqual($0 as? ProjectFileWriteConsentError, .staleOwner)
        }
        assertBalanced(budget)
    }

    func testEveryOwnerTupleMismatchFailsRealStoreTicketValidation() throws {
        let budget = ProjectResourceBudget(), fixture = try WriteConsentFixture()
        let ticket = try fixture.requireTicket(), broker = ProjectFileWriteConsentBroker(budget: budget)
        let consent = try broker.request(ticket: ticket), context = consent.context
        let otherSourceEpoch = try context.source.replacing(authorityEpoch: UUID())
        let otherSourceProfile = try context.source.replacing(profileID: LocalProfileID())
        let otherSourceWindow = try context.source.replacing(windowID: UUID())
        let otherSourcePane = try context.source.replacing(paneID: UUID())
        let otherSourceGrant = try context.source.replacing(grantID: ProjectGrantID())
        let otherSourceRevision = try context.source.replacing(grantRevision: 99)
        let otherSourceRoot = try context.source.replacing(rootIdentity: ProjectFileIdentity(bytes: Data([66])))
        let otherPath = try ProjectRelativePath(components: [ProjectRawName(bytes: Data("other.swift".utf8))])
        let otherSourcePath = try context.source.replacing(relativePath: otherPath)
        let otherSourceIdentity = try context.source.replacing(fileIdentity: ProjectFileIdentity(bytes: Data([77])))
        let mutations = [
            context.replacing(selection: context.selection.replacing(requestID: UUID())),
            context.replacing(selection: context.selection.replacing(profileID: LocalProfileID())),
            context.replacing(selection: context.selection.replacing(windowID: UUID())),
            context.replacing(selection: context.selection.replacing(grantID: ProjectGrantID())),
            context.replacing(selection: context.selection.replacing(grantRevision: 8)),
            context.replacing(selection: context.selection.replacing(
                rootIdentity: try ProjectFileIdentity(bytes: Data([88])))),
            context.replacing(paneID: UUID()), context.replacing(bufferID: UUID()),
            context.replacing(documentID: UUID()), context.replacing(sourceGeneration: UUID()),
            context.replacing(attemptOwnerGeneration: UUID()), context.replacing(preconditionID: UUID()),
            context.replacing(revision: context.revision + 1),
            context.replacing(source: otherSourceProfile), context.replacing(source: otherSourceWindow),
            context.replacing(source: otherSourcePane), context.replacing(source: otherSourceGrant),
            context.replacing(source: otherSourceRevision), context.replacing(source: otherSourceRoot),
            context.replacing(source: otherSourceEpoch), context.replacing(source: otherSourcePath),
            context.replacing(source: otherSourceIdentity),
        ]
        XCTAssertTrue(ticket.matchesCurrent(context))
        for mutation in mutations { XCTAssertFalse(ticket.matchesCurrent(mutation)) }
        XCTAssertTrue(broker.cancelConsent(id: consent.id))
        assertBalanced(budget)
    }

    func testTicketWeaklyReferencesRealBufferStore() throws {
        let budget = ProjectResourceBudget(), broker = ProjectFileWriteConsentBroker(budget: budget)
        var fixture: WriteConsentFixture? = try WriteConsentFixture()
        let ticket = try XCTUnwrap(fixture).requireTicket()
        fixture = nil
        XCTAssertThrowsError(try broker.request(ticket: ticket)) {
            XCTAssertEqual($0 as? ProjectFileWriteConsentError, .staleOwner)
        }
        assertBalanced(budget)
    }

    func testDetachOrEditAfterRequestInvalidatesConfirmation() throws {
        for mutate in ["detach", "edit"] {
            let budget = ProjectResourceBudget(), fixture = try WriteConsentFixture()
            let broker = ProjectFileWriteConsentBroker(budget: budget)
            let consent = try broker.request(ticket: fixture.requireTicket())
            if mutate == "detach" { fixture.store.detachSource() }
            else { try fixture.store.session.replaceText("newer") }
            XCTAssertThrowsError(try broker.confirmConsent(id: consent.id)) {
                XCTAssertEqual($0 as? ProjectFileWriteConsentError, .staleOwner)
            }
            assertBalanced(budget)
        }
    }

    func testCaptureFailureRollsBackFullEnvelope() throws {
        let budget = ProjectResourceBudget(), fixture = try WriteConsentFixture()
        let broker = ProjectFileWriteConsentBroker(budget: budget, captureAttempt: {
            XCTAssertEqual(budget.snapshot().count(.retainedSourceSaveByte), 3_571_712)
            throw EditorWriteAttemptError.invalidPrecondition
        })
        XCTAssertThrowsError(try broker.request(ticket: fixture.requireTicket()))
        assertBalanced(budget)
    }

    func testEditOrDetachDuringValidationCannotReachReservationOrPublishConsent() throws {
        for mutation in ["edit", "detach"] {
            let budget = ProjectResourceBudget(), fixture = try WriteConsentFixture()
            let broker = ProjectFileWriteConsentBroker(budget: budget, validationCheckpoint: {
                if mutation == "edit" {
                    do { try fixture.store.session.replaceText("changed-during-validation") }
                    catch { XCTFail("Unexpected edit failure: \(error)") }
                } else { fixture.store.detachSource() }
            })
            XCTAssertThrowsError(try broker.request(ticket: fixture.requireTicket())) {
                XCTAssertEqual($0 as? ProjectFileWriteConsentError, .staleOwner)
            }
            XCTAssertNil(broker.consent)
            XCTAssertEqual(broker.state, .idle)
            assertBalanced(budget)
        }
    }

    func testEditOrDetachDuringReservedCaptureCannotPublishConsentAndReleasesEnvelope() throws {
        for mutation in ["edit", "detach"] {
            let budget = ProjectResourceBudget(), fixture = try WriteConsentFixture()
            let broker = ProjectFileWriteConsentBroker(budget: budget, captureAttempt: {
                XCTAssertEqual(budget.snapshot().count(.activeSourceSave), 1)
                XCTAssertEqual(budget.snapshot().count(.retainedSourceSaveByte), 3_571_712)
                if mutation == "edit" {
                    do { try fixture.store.session.replaceText("changed-during-capture") }
                    catch { XCTFail("Unexpected edit failure: \(error)") }
                } else { fixture.store.detachSource() }
            })
            XCTAssertThrowsError(try broker.request(ticket: fixture.requireTicket())) {
                XCTAssertEqual($0 as? ProjectFileWriteConsentError, .staleOwner)
            }
            XCTAssertNil(broker.consent)
            XCTAssertEqual(broker.state, .idle)
            assertBalanced(budget)
        }
    }

    func testReentrantRetireDuringValidationCannotResurrectRequest() throws {
        let budget = ProjectResourceBudget(), fixture = try WriteConsentFixture()
        var broker: ProjectFileWriteConsentBroker!
        broker = ProjectFileWriteConsentBroker(budget: budget, validationCheckpoint: { broker.retire() })
        XCTAssertThrowsError(try broker.request(ticket: fixture.requireTicket())) {
            XCTAssertEqual($0 as? ProjectFileWriteConsentError, .retired)
        }
        XCTAssertEqual(broker.state, .retired)
        assertBalanced(budget)
    }

    func testReentrantRetireDuringCaptureCannotPublishReleasedToken() throws {
        let budget = ProjectResourceBudget(), fixture = try WriteConsentFixture()
        var broker: ProjectFileWriteConsentBroker!
        broker = ProjectFileWriteConsentBroker(budget: budget, captureAttempt: {
            XCTAssertEqual(budget.snapshot().count(.activeSourceSave), 1)
            broker.retire()
        })
        XCTAssertThrowsError(try broker.request(ticket: fixture.requireTicket())) {
            XCTAssertEqual($0 as? ProjectFileWriteConsentError, .retired)
        }
        XCTAssertEqual(broker.state, .retired)
        assertBalanced(budget)
    }

    func testReentrantCancelDuringConfirmationCannotIssueAuthorization() throws {
        let budget = ProjectResourceBudget(), fixture = try WriteConsentFixture()
        var broker: ProjectFileWriteConsentBroker!
        broker = ProjectFileWriteConsentBroker(budget: budget, confirmationCheckpoint: { id in
            XCTAssertTrue(broker.cancelConsent(id: id))
        })
        let consent = try broker.request(ticket: fixture.requireTicket())
        XCTAssertThrowsError(try broker.confirmConsent(id: consent.id)) {
            XCTAssertEqual($0 as? ProjectFileWriteConsentError, .staleCallback)
        }
        XCTAssertEqual(broker.state, .idle)
        assertBalanced(budget)
    }

    func testReentrantRetireDuringConfirmationCannotIssueAuthorization() throws {
        let budget = ProjectResourceBudget(), fixture = try WriteConsentFixture()
        var broker: ProjectFileWriteConsentBroker!
        broker = ProjectFileWriteConsentBroker(budget: budget, confirmationCheckpoint: { _ in broker.retire() })
        let consent = try broker.request(ticket: fixture.requireTicket())
        XCTAssertThrowsError(try broker.confirmConsent(id: consent.id)) {
            XCTAssertEqual($0 as? ProjectFileWriteConsentError, .retired)
        }
        XCTAssertEqual(broker.state, .retired)
        assertBalanced(budget)
    }

    func testNestedConfirmCannotDuplicateAuthorization() throws {
        let budget = ProjectResourceBudget(), fixture = try WriteConsentFixture()
        var broker: ProjectFileWriteConsentBroker!, nestedError: Error?
        broker = ProjectFileWriteConsentBroker(budget: budget, confirmationCheckpoint: { id in
            do { _ = try broker.confirmConsent(id: id) } catch { nestedError = error }
        })
        let consent = try broker.request(ticket: fixture.requireTicket())
        let authorization = try broker.confirmConsent(id: consent.id)
        XCTAssertEqual(nestedError as? ProjectFileWriteConsentError, .staleCallback)
        XCTAssertTrue(broker.cancelAuthorization(id: authorization.id))
        assertBalanced(budget)
    }

    func testCancelledAuthorizationCannotReplay() async throws {
        let budget = ProjectResourceBudget(), fixture = try WriteConsentFixture()
        let broker = ProjectFileWriteConsentBroker(budget: budget)
        let consent = try broker.request(ticket: fixture.requireTicket())
        let authorization = try broker.confirmConsent(id: consent.id)
        XCTAssertTrue(broker.cancelAuthorization(id: authorization.id))
        do { _ = try await authorization.claimMint(); XCTFail("Revoked authorization replay must fail") }
        catch { XCTAssertEqual(error as? ProjectAccessError, .staleSelection) }
        assertBalanced(budget)
    }

    func testSimultaneousClaimsProduceExactlyOneMintAndOneLifetime() async throws {
        let budget = ProjectResourceBudget(), fixture = try WriteConsentFixture()
        let broker = ProjectFileWriteConsentBroker(budget: budget)
        let consent = try broker.request(ticket: fixture.requireTicket())
        let authorization = try broker.confirmConsent(id: consent.id)
        let successes = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    do { return try await authorization.claimMint().key == authorization.attemptKey }
                    catch { return false }
                }
            }
            var count = 0
            for await value in group where value { count += 1 }
            return count
        }
        XCTAssertEqual(successes, 1)
        assertBalanced(budget)
    }

    func testClaimedAuthorizationCannotReplayWhileMintOwnsReservation() async throws {
        let budget = ProjectResourceBudget(), fixture = try WriteConsentFixture()
        let broker = ProjectFileWriteConsentBroker(budget: budget)
        let consent = try broker.request(ticket: fixture.requireTicket())
        let authorization = try broker.confirmConsent(id: consent.id)
        var mint: ProjectFileWriteAuthorization.Mint? = try await authorization.claimMint()
        XCTAssertEqual(mint?.key, authorization.attemptKey)
        do { _ = try await authorization.claimMint(); XCTFail("An authorization must mint exactly once") }
        catch { XCTAssertEqual(error as? ProjectAccessError, .staleSelection) }
        XCTAssertEqual(budget.snapshot().count(.activeSourceSave), 1)
        mint = nil
        assertBalanced(budget)
    }

    func testCancellationAfterOwnerValidationPreventsMintAndReleasesReservation() async throws {
        let budget = ProjectResourceBudget(), fixture = try WriteConsentFixture()
        let broker = ProjectFileWriteConsentBroker(budget: budget, claimOwnerValidationCheckpoint: {
            withUnsafeCurrentTask { $0?.cancel() }
        })
        let consent = try broker.request(ticket: fixture.requireTicket())
        let authorization = try broker.confirmConsent(id: consent.id)
        let observedCancellation = await Task {
            do { _ = try await authorization.claimMint(); return false }
            catch is CancellationError { return true }
            catch { return false }
        }.value
        XCTAssertTrue(observedCancellation)
        XCTAssertEqual(broker.state, .idle)
        assertBalanced(budget)
    }

    func testEditOrDetachAtClaimRevalidatesAndPreventsMint() async throws {
        for mutation in ["edit", "detach"] {
            let budget = ProjectResourceBudget(), fixture = try WriteConsentFixture()
            let broker = ProjectFileWriteConsentBroker(budget: budget, claimOwnerValidationCheckpoint: {
                if mutation == "edit" {
                    do { try fixture.store.session.replaceText("changed-at-claim") }
                    catch { XCTFail("Unexpected edit failure: \(error)") }
                } else { fixture.store.detachSource() }
            })
            let consent = try broker.request(ticket: fixture.requireTicket())
            let authorization = try broker.confirmConsent(id: consent.id)
            do {
                _ = try await authorization.claimMint()
                XCTFail("A store mutation during claim must prevent minting")
            } catch {
                XCTAssertEqual(error as? ProjectFileWriteConsentError, .staleOwner)
            }
            XCTAssertEqual(broker.state, .idle)
            assertBalanced(budget)
        }
    }

    func testRetireAndBrokerDeinitRevokeUnclaimedAuthorization() async throws {
        for useRetire in [true, false] {
            let budget = ProjectResourceBudget(), fixture = try WriteConsentFixture()
            var broker: ProjectFileWriteConsentBroker? = ProjectFileWriteConsentBroker(budget: budget)
            let consent = try XCTUnwrap(broker).request(ticket: fixture.requireTicket())
            let authorization = try XCTUnwrap(broker).confirmConsent(id: consent.id)
            if useRetire { broker?.retire() }
            broker = nil
            do { _ = try await authorization.claimMint(); XCTFail("Teardown must revoke authorization") }
            catch { XCTAssertEqual(error as? ProjectAccessError, .staleSelection) }
            assertBalanced(budget)
        }
    }

    func testBrokerDeinitReleasesPendingConsent() throws {
        let budget = ProjectResourceBudget(), fixture = try WriteConsentFixture()
        var broker: ProjectFileWriteConsentBroker? = ProjectFileWriteConsentBroker(budget: budget)
        _ = try XCTUnwrap(broker).request(ticket: fixture.requireTicket())
        broker = nil
        assertBalanced(budget)
    }

    func testDescriptionsAreRedactedAcrossTicketConsentAuthorizationAndMint() async throws {
        let budget = ProjectResourceBudget(), fixture = try WriteConsentFixture()
        let ticket = try fixture.requireTicket(), broker = ProjectFileWriteConsentBroker(budget: budget)
        let consent = try broker.request(ticket: ticket)
        let authorization = try broker.confirmConsent(id: consent.id)
        var mint: ProjectFileWriteAuthorization.Mint? = try await authorization.claimMint()
        for value in [String(describing: ticket), String(reflecting: ticket),
                      String(describing: consent.context), String(reflecting: consent),
                      String(describing: authorization), String(reflecting: authorization),
                      String(describing: authorization.attemptKey), String(reflecting: mint)] {
            XCTAssertFalse(value.contains("Secret Project"))
            XCTAssertFalse(value.contains("private.swift"))
            XCTAssertTrue(value.contains("redacted"))
        }
        mint = nil
        assertBalanced(budget)
    }

    private func assertBalanced(_ budget: ProjectResourceBudget,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(budget.snapshot().count(.activeSourceSave), 0, file: file, line: line)
        XCTAssertEqual(budget.snapshot().count(.retainedSourceSaveByte), 0, file: file, line: line)
        XCTAssertEqual(budget.snapshot().reservations, 0, file: file, line: line)
    }
}

@MainActor
private struct WriteConsentFixture {
    let selection: ProjectSelectionContext
    let paneID: UUID
    let store: EditorBufferStore

    init(includeSource: Bool = true, sourceProfileID: LocalProfileID? = nil,
         sourceWindowID: UUID? = nil, sourcePaneID: UUID? = nil,
         sourceGrantID: ProjectGrantID? = nil, sourceGrantRevision: UInt64? = nil,
         sourceRootIdentity: ProjectFileIdentity? = nil) throws {
        let profile = LocalProfileID(), windowID = UUID(), grantID = ProjectGrantID()
        paneID = UUID()
        let root = try ProjectFileIdentity(bytes: Data([1, 2, 3]))
        selection = ProjectSelectionContext(requestID: UUID(), windowID: windowID, profileID: profile,
            grantID: grantID, grantRevision: 7, rootIdentity: root, displayName: "Secret Project",
            persistence: .sessionOnly)
        let source: EditorSourceBinding?
        if includeSource {
            let path = try ProjectRelativePath(components: [ProjectRawName(bytes: Data("private.swift".utf8))])
            source = try EditorSourceBinding(profileID: sourceProfileID ?? profile,
                windowID: sourceWindowID ?? windowID, paneID: sourcePaneID ?? paneID,
                grantID: sourceGrantID ?? grantID, grantRevision: sourceGrantRevision ?? 7,
                authorityEpoch: UUID(), rootIdentity: sourceRootIdentity ?? root,
                relativePath: path, fileIdentity: ProjectFileIdentity(bytes: Data([4, 5, 6])))
        } else { source = nil }
        var document = EditorDocument(source: source, baseline: try EditorTextCodec.decode(Data("old".utf8)))
        try document.replaceText("new")
        store = EditorBufferStore(document: document, displayName: "private.swift")
    }

    func ticket(selection: ProjectSelectionContext? = nil, paneID: UUID? = nil,
                bufferID: UUID? = nil, documentID: UUID? = nil,
                sourceGeneration: UUID? = nil)
        -> ProjectFileWriteConsentOwnerTicket? {
        store.makeFileWriteConsentOwnerTicket(selection: selection ?? self.selection,
            paneID: paneID ?? self.paneID, bufferID: bufferID ?? store.id,
            documentID: documentID ?? store.document.id,
            sourceGeneration: sourceGeneration ?? store.sourceGeneration)
    }

    func requireTicket() throws -> ProjectFileWriteConsentOwnerTicket { try XCTUnwrap(ticket()) }
}

private extension ProjectSelectionContext {
    func replacing(requestID: UUID? = nil, windowID: UUID? = nil, profileID: LocalProfileID? = nil,
                   grantID: ProjectGrantID? = nil, grantRevision: UInt64? = nil,
                   rootIdentity: ProjectFileIdentity? = nil) -> Self {
        Self(requestID: requestID ?? self.requestID, windowID: windowID ?? self.windowID,
            profileID: profileID ?? self.profileID, grantID: grantID ?? self.grantID,
            grantRevision: grantRevision ?? self.grantRevision,
            rootIdentity: rootIdentity ?? self.rootIdentity, displayName: displayName, persistence: persistence)
    }
}

private extension ProjectFileWriteConsentContext {
    func replacing(selection: ProjectSelectionContext? = nil, paneID: UUID? = nil, bufferID: UUID? = nil,
                   documentID: UUID? = nil, sourceGeneration: UUID? = nil,
                   attemptOwnerGeneration: UUID? = nil, preconditionID: UUID? = nil,
                   revision: UInt64? = nil, source: EditorSourceBinding? = nil) -> Self {
        Self(selection: selection ?? self.selection, paneID: paneID ?? self.paneID,
            bufferID: bufferID ?? self.bufferID, documentID: documentID ?? self.documentID,
            sourceGeneration: sourceGeneration ?? self.sourceGeneration,
            attemptOwnerGeneration: attemptOwnerGeneration ?? self.attemptOwnerGeneration,
            preconditionID: preconditionID ?? self.preconditionID, revision: revision ?? self.revision,
            source: source ?? self.source)
    }
}

private extension EditorSourceBinding {
    func replacing(profileID: LocalProfileID? = nil, windowID: UUID? = nil, paneID: UUID? = nil,
                   grantID: ProjectGrantID? = nil, grantRevision: UInt64? = nil,
                   authorityEpoch: UUID? = nil, rootIdentity: ProjectFileIdentity? = nil,
                   relativePath: ProjectRelativePath? = nil, fileIdentity: ProjectFileIdentity? = nil) throws -> Self {
        try Self(profileID: profileID ?? self.profileID, windowID: windowID ?? self.windowID,
            paneID: paneID ?? self.paneID, grantID: grantID ?? self.grantID,
            grantRevision: grantRevision ?? self.grantRevision,
            authorityEpoch: authorityEpoch ?? self.authorityEpoch,
            rootIdentity: rootIdentity ?? self.rootIdentity, relativePath: relativePath ?? self.relativePath,
            fileIdentity: fileIdentity ?? self.fileIdentity)
    }
}
