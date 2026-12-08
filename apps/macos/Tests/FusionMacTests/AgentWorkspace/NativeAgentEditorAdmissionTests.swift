import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Exercise actual preview consent and source-editor admission with explicit
/// inert content dependencies. These tests do not mint editor write tickets.
@MainActor
final class NativeAgentEditorAdmissionTests: XCTestCase {
    func testMutationLeaseInvalidatesPreparedPreviewBeforeSourceEditorTransfer() async throws {
        let fixture = try await makeFixture(holdRead: false)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let preview = try XCTUnwrap(fixture.window.filePreview)
        let previewID = try beginPreview(fixture)
        await preview.drain()
        let documentID = try XCTUnwrap(preview.document?.id)
        XCTAssertEqual(preview.state, .preview)

        let lease = try fixture.services.acquireAgentMutation(selection: fixture.selection, review: fixture.review)
        XCTAssertTrue(fixture.window.editors.isEditingSuspended)
        XCTAssertNil(preview.document)
        lease.release()

        XCTAssertThrowsError(try preview.openInEditor(into: fixture.window.editors,
            previewID: previewID, documentID: documentID, paneID: fixture.paneID))
        XCTAssertTrue(fixture.window.editors.pane(paneID: fixture.paneID)?.buffers.isEmpty == true)
        _ = await fixture.window.close()
    }

    func testLateNoncooperativePreviewReadCannotPublishAfterMutationLeaseSettles() async throws {
        let fixture = try await makeFixture(holdRead: true)
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let preview = try XCTUnwrap(fixture.window.filePreview)
        _ = try beginPreview(fixture)
        await fixture.reader.waitUntilStarted()

        let lease = try fixture.services.acquireAgentMutation(selection: fixture.selection, review: fixture.review)
        lease.release()
        await fixture.reader.release()
        await preview.drain()

        XCTAssertNil(preview.document)
        XCTAssertNil(preview.consent)
        XCTAssertEqual(preview.state, .idle)
        XCTAssertTrue(fixture.window.editors.pane(paneID: fixture.paneID)?.buffers.isEmpty == true)
        _ = await fixture.window.close()
    }

    private struct Fixture {
        let services: NativeProjectServices
        let window: ProjectWindowStore
        let reader: AgentAdmissionContentReader
        let selection: ProjectSelectionContext
        let paneID: UUID
        let review: NativeAgentMutationReview
        let directory: URL
    }

    private func makeFixture(holdRead: Bool) async throws -> Fixture {
        let gates = RecoveryTestGates()
        let access = RecoveryAccessStub(gates: gates)
        let reader = AgentAdmissionContentReader(hold: holdRead)
        let services = NativeProjectServices(profileID: access.profile, access: access,
            contentAccess: AgentAdmissionContentAccess(), fileContentReader: reader,
            readerFactory: { _ in RecoveryReaderStub(label: "agent-admission", gates: gates) })
        let window = services.makeWindow()
        let request = try XCTUnwrap(window.chooseFolder())
        window.pickerCompleted(.success([URL(fileURLWithPath: "/synthetic/agent-admission")]), request: request)
        window.confirmConsent()
        await window.waitForOpening()
        let selection = try XCTUnwrap(window.selection)
        let paneID = UUID()
        try window.editors.ensurePane(paneID: paneID)

        // An actual host prepares an inert new-file review. This test invokes
        // only service admission; it never commits or writes a project source.
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("FusionAgentAdmission-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let host = try NativeAgentWorkspaceHost(rootURL: directory, allowsEditing: true)
        let review = try await host.prepareMutation(.init(callID: UUID().uuidString.lowercased(),
            grantID: host.grantID, toolName: "createFile", arguments: .init(path: "new.txt", text: "new")))
        await host.revoke()
        return .init(services: services, window: window, reader: reader, selection: selection,
            paneID: paneID, review: review, directory: directory)
    }

    private func beginPreview(_ fixture: Fixture) throws -> UUID {
        let preview = try XCTUnwrap(fixture.window.filePreview)
        let path = try ProjectRelativePath(components: [ProjectRawName(bytes: Data("source.txt".utf8))])
        let entry = try ProjectEntry(id: .init(grantID: fixture.selection.grantID, relativePath: path),
            kind: .regularFile, fileIdentity: ProjectFileIdentity(bytes: Data([7])))
        XCTAssertTrue(preview.request(selection: fixture.selection, entry: entry, paneID: fixture.paneID,
            authorityEpoch: UUID(), isCurrent: { true }))
        let id = try XCTUnwrap(preview.consent?.id)
        XCTAssertTrue(preview.confirmConsent(id: id))
        return id
    }
}

private struct AgentAdmissionContentAccess: ProjectContentAccessServing {
    func contentLease(authorization: ProjectFileReadAuthorization) async throws -> any ProjectContentReadLease {
        try authorization.claimMint()
        try await authorization.validateOwner()
        return AgentAdmissionContentLease(source: authorization.source)
    }
}

private actor AgentAdmissionContentLease: ProjectContentReadLease {
    nonisolated let source: EditorSourceBinding
    nonisolated let descriptor: Int32 = -1
    private var claimed = false
    init(source: EditorSourceBinding) { self.source = source }
    func claim() async throws {
        guard !claimed else { throw ProjectError.cancelled }
        claimed = true
    }
    func validate() async throws {}
    func close() async {}
}

private actor AgentAdmissionContentReader: ProjectFileContentReading {
    let hold: Bool
    private var started = false
    private var readContinuation: CheckedContinuation<Void, Never>?
    private var startedContinuations: [CheckedContinuation<Void, Never>] = []
    init(hold: Bool) { self.hold = hold }
    func read(consuming lease: any ProjectContentReadLease) async throws -> EditorDocument {
        try await lease.claim()
        if hold {
            await withCheckedContinuation { continuation in
                readContinuation = continuation; started = true
                let waiting = startedContinuations; startedContinuations = []
                waiting.forEach { $0.resume() }
            }
        }
        // Deliberately ignore task cancellation to prove that the preview
        // owner's generation checks reject bytes returned by late dependencies.
        let result = EditorDocument(source: lease.source, baseline: try EditorTextCodec.decode(Data("old source".utf8)))
        await lease.close()
        return result
    }
    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startedContinuations.append($0) }
    }
    func release() { let continuation = readContinuation; readContinuation = nil; continuation?.resume() }
}
