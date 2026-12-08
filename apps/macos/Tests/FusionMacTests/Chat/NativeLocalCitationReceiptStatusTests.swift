import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeLocalCitationReceiptStatusTests: XCTestCase {
    func testCountIncludesLoadedFolderHistoryOnlyForReviewedProfileWithoutChangingItsJournal() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-citation-count-\(UUID())", isDirectory: true)
        let otherRoot = URL(fileURLWithPath: "/private/tmp/fusion-citation-count-\(UUID())", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: otherRoot)
        }
        let owner = LocalProfileID(), other = LocalProfileID()
        let receipt = try NativeMemoryCitationReceipt(vaultID: UUID(), paths: ["shared/one.md"])
        let store = NativeChatFolderStore(rootURL: root, ownerID: owner)
        let first = try await store.create(metadata: .init(ownerID: owner, createdAtMilliseconds: 1),
            initialRecords: [.init(messages: [
                try .init(id: UUID(), role: .user, content: "Question", createdAtMilliseconds: 2),
                try .init(id: UUID(), role: .assistant, content: "First citation", createdAtMilliseconds: 3, memoryCitation: receipt),
            ], updatedAtMilliseconds: 3), .init(messages: [
                try .init(id: UUID(), role: .user, content: "Another question", createdAtMilliseconds: 4),
                try .init(id: UUID(), role: .assistant, content: "Second citation", createdAtMilliseconds: 5, memoryCitation: receipt),
            ], updatedAtMilliseconds: 5)]).metadata.id
        let second = try await store.create(metadata: .init(ownerID: owner, createdAtMilliseconds: 6),
            initialRecords: [.init(messages: [try .init(id: UUID(), role: .user, content: "No citation", createdAtMilliseconds: 7)],
                                   updatedAtMilliseconds: 7)]).metadata.id
        let otherStore = NativeChatFolderStore(rootURL: otherRoot, ownerID: other)
        let otherThread = try await otherStore.create(metadata: .init(ownerID: other, createdAtMilliseconds: 1),
            initialRecords: [.init(messages: [try .init(id: UUID(), role: .user, content: "Other profile", createdAtMilliseconds: 2)],
                                   updatedAtMilliseconds: 2)]).metadata.id
        let library = NativeChatLibraryService(ownerID: owner, profile: ChatCleanupTestProfile(owner),
            storage: NativeChatFolderThreadStorage(rootURL: root, owner: owner))
        let otherLibrary = NativeChatLibraryService(ownerID: other, profile: ChatCleanupTestProfile(other),
            storage: NativeChatFolderThreadStorage(rootURL: otherRoot, owner: other))
        await library.load()
        await otherLibrary.load()
        try await library.hydrateFolderThread(first)
        try await library.hydrateFolderThread(second)
        try await otherLibrary.hydrateFolderThread(otherThread)
        let file = root.appendingPathComponent("chats-v2", isDirectory: true)
            .appendingPathComponent(first.uuidString, isDirectory: true)
            .appendingPathComponent("messages.jsonl")
        let before = try Data(contentsOf: file)
        let localCount = try await library.localCitationReceiptCount(reviewedOwner: owner)
        let otherCount = try await otherLibrary.localCitationReceiptCount(reviewedOwner: other)
        XCTAssertEqual(localCount, 2)
        XCTAssertEqual(otherCount, 0)
        do {
            _ = try await library.localCitationReceiptCount(reviewedOwner: other)
            XCTFail("A foreign profile must not receive a citation count")
        } catch {
            XCTAssertEqual(error as? NativeChatLibraryError, .wrongOwner)
        }
        XCTAssertEqual(try Data(contentsOf: file), before)
    }
}
