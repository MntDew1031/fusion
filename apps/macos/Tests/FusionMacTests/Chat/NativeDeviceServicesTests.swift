import Foundation
import FusionCore
import XCTest
@testable import FusionMac

private actor EmptyDeviceProjectStore: ProjectGrantStoring {
    func load() -> ProjectGrantDocument? { nil }
    func replace(_: ProjectGrantRecord, expecting _: ProjectGrantRecord?) -> Bool { false }
    func remove(_: ProjectGrantRecord) -> Bool { false }
}

private actor FixedDeviceProfileProvider: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    init(owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        return try NativeChatMutationID(sequence: 1)
    }
}

private actor FailingDeviceChatStore: NativeChatThreadStoring {
    let error: NativeChatLibraryError
    init(_ error: NativeChatLibraryError) { self.error = error }
    func load(ownerID _: LocalProfileID) throws -> NativeChatLibraryDocument { throw error }
    func mutate(ownerID _: LocalProfileID, mutationID _: NativeChatMutationID,
                mutation _: NativeChatStorageMutation) throws -> NativeChatStorageMutationResult {
        throw error
    }
}

@MainActor
final class NativeDeviceServicesTests: XCTestCase {
    func testUsageReservesModelRequestUnderExplicitPhysicalProfileRoot() async throws {
        let appRoot = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("fusion-physical-usage-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: appRoot, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.trashItem(at: appRoot, resultingItemURL: nil) }

        let device = NativeDeviceServices(rootURL: appRoot)
        await device.start()

        XCTAssertEqual(device.state, .ready)
        let usage = try XCTUnwrap(device.chats?.modelUsage)
        let reservation = try usage.reserve(modelID: "synthetic", route: "custom",
                                            estimatedInputTokens: 1, requestID: "synthetic-start", createdAt: Date())
        await usage.flush()
        XCTAssertNil(usage.errorMessage)
        await usage.cancel(reservation)
    }

    func testDefaultStartupRemovesEmptyFolderChatAcrossReopen() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let appRoot = fixture.root.appendingPathComponent("application", isDirectory: true)
        let ownerID: LocalProfileID
        let createdID: UUID
        do {
            let first = NativeDeviceServices(rootURL: appRoot)
            await first.start()
            XCTAssertEqual(first.state, .ready)
            ownerID = try XCTUnwrap(first.profileID)
            let chat = try XCTUnwrap(first.chats)
            let created = try await chat.createThread()
            createdID = created.id
            XCTAssertTrue(FileManager.default.fileExists(atPath: appRoot
                .appendingPathComponent("chats-v2/\(createdID.uuidString)").path))
            let quit = try XCTUnwrap(first.prepareForNativeQuit())
            XCTAssertTrue(quit.freeze())
            let drained = await quit.drain()
            XCTAssertTrue(drained)
        }

        let reopened = NativeDeviceServices(rootURL: appRoot)
        await reopened.start()
        XCTAssertEqual(reopened.state, .ready)
        XCTAssertEqual(reopened.profileID, ownerID)
        XCTAssertNil(reopened.chats?.thread(id: createdID))
    }

    func testStartupProtectsSavedDraftAcrossWindowsAndMessagedNewChat() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let owner = LocalProfileID(), profile = FixedDeviceProfileProvider(owner: owner)
        let created = Date(timeIntervalSince1970: 2_000_000_000)
        let abandoned = try NativeChatThreadRecord(createdAt: created)
        let drafted = try NativeChatThreadRecord(createdAt: created)
        let attached = try NativeChatThreadRecord(createdAt: created)
        let message = try NativeChatMessageRecord(role: .user, content: "Sent once", createdAt: created)
        let sent = try NativeChatThreadRecord(createdAt: created, messages: [message])
        let chatStorage = NativeChatThreadMemoryStorage(document: try NativeChatLibraryDocument(
            ownerID: owner, threads: [abandoned, drafted, attached, sent]))
        let layout = WorkspaceLayout()
        let paneID = try XCTUnwrap(layout.panes.first?.id)
        let draft = try WorkspaceComposerDraft(ownerID: owner, paneID: paneID, threadID: drafted.id,
            revision: UUID(), text: "Keep my unsent prompt")
        let attachmentMarker = try WorkspaceComposerDraft(ownerID: owner, paneID: paneID,
            threadID: attached.id, revision: UUID(), text: "", hasAttachments: true)
        let scene = try WorkspaceScenePresentation(sceneID: UUID(), revision: 1, layout: layout,
            chatSelections: [WorkspaceChatSelection(paneID: paneID, threadID: drafted.id)],
            composerDrafts: [draft, attachmentMarker])
        let presentation = try WorkspacePresentationDocument(profileID: owner, revision: 1,
            preferredSceneID: scene.sceneID, scenes: [scene])
        let device = NativeDeviceServices(rootURL: fixture.root.appendingPathComponent("application"),
            projectStorage: EmptyDeviceProjectStore(), profileStore: profile,
            chatStorage: chatStorage, presentationStorage: WorkspacePresentationMemoryStorage(presentation))

        await device.start()

        XCTAssertEqual(device.state, .ready)
        XCTAssertNil(device.chats?.thread(id: abandoned.id))
        XCTAssertNotNil(device.chats?.thread(id: drafted.id))
        XCTAssertNotNil(device.chats?.thread(id: attached.id))
        XCTAssertEqual(device.chats?.thread(id: sent.id)?.messages, [message])
    }

    func testPublishesProjectAndChatServicesOnlyAfterExactOwnerBootstrap() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let owner = LocalProfileID(), profile = FixedDeviceProfileProvider(owner: owner)
        let services = NativeDeviceServices(
            rootURL: fixture.root.appendingPathComponent("application", isDirectory: true),
            projectStorage: EmptyDeviceProjectStore(),
            profileStore: profile,
            chatStorage: NativeChatThreadMemoryStorage()
        )

        XCTAssertEqual(services.state, .loading)
        XCTAssertNil(services.projects)
        XCTAssertNil(services.chats)
        await services.start()

        XCTAssertEqual(services.state, .ready)
        XCTAssertEqual(services.profileID, owner)
        XCTAssertEqual(services.chats?.ownerID, owner)
        let projectOwner = try await services.projects?.access.loadProfile()
        XCTAssertEqual(projectOwner, owner)
    }

    func testOwnerConflictFailsBeforeEitherAuthorityIsPublished() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let owner = LocalProfileID(), foreign = LocalProfileID()
        let services = NativeDeviceServices(
            rootURL: fixture.root.appendingPathComponent("application", isDirectory: true),
            projectStorage: EmptyDeviceProjectStore(),
            profileStore: FixedDeviceProfileProvider(owner: owner),
            chatStorage: NativeChatThreadMemoryStorage(
                document: try NativeChatLibraryDocument(ownerID: foreign)
            )
        )

        await services.start()

        guard case .failed = services.state else { return XCTFail("Owner conflict was published") }
        XCTAssertNil(services.profileID)
        XCTAssertNil(services.projects)
        XCTAssertNil(services.chats)
    }

    func testChatLoadFailurePublishesExactPreservationErrorInsteadOfLoadingMessage() async throws {
        let fixture = try ProjectDirectoryFixture(); defer { try? fixture.remove() }
        let owner = LocalProfileID()
        let services = NativeDeviceServices(
            rootURL: fixture.root.appendingPathComponent("application", isDirectory: true),
            projectStorage: EmptyDeviceProjectStore(),
            profileStore: FixedDeviceProfileProvider(owner: owner),
            chatStorage: FailingDeviceChatStore(.corrupt)
        )

        await services.start()

        XCTAssertEqual(
            services.state,
            .failed("The local chat library is corrupt and was left unchanged.")
        )
        XCTAssertNotEqual(services.state, .failed("The local chat library is still loading."))
        XCTAssertNil(services.profileID)
        XCTAssertNil(services.projects)
        XCTAssertNil(services.chats)
    }
}
