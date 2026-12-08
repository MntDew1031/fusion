import Darwin
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeLocalCitationStoreTests: XCTestCase {
    func testExpiryRemovesEvidenceFromDiskAndKeepsOnlyAnIdentifierAcrossRestart() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let owner = LocalProfileID()
        let store = fixture.store(owner: owner)
        let key = NativeLocalCitationStore.Key(threadID: UUID(), messageID: UUID())
        let receipt = try NativeMemoryCitationReceipt(vaultID: UUID(), paths: ["shared/Fixture.md"])

        let initial = try await store.load()
        XCTAssertEqual(initial.retention, .thirtyDays)
        let short = try await store.setRetention(.sevenDays)
        let recorded = try await store.record(receipt, for: key, createdAt: fixture.clock.date,
                                              expectedEpoch: short.epoch)
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded.presentation(for: key), .receipt(receipt))
        XCTAssertEqual(recorded.nextExpiry, fixture.clock.date.addingTimeInterval(7 * 86_400))
        fixture.clock.advance(7 * 86_400 - 1)
        let beforeExpiry = try await store.load()
        XCTAssertEqual(beforeExpiry.presentation(for: key), .receipt(receipt))
        XCTAssertEqual(try fixture.mode(fixture.storeRoot(owner)), 0o700)
        XCTAssertEqual(try fixture.mode(fixture.receipts(owner)), 0o600)
        XCTAssertEqual(try fixture.mode(fixture.catalog(owner)), 0o600)

        fixture.clock.advance(1)
        let restarted = fixture.store(owner: owner)
        let expired = try await restarted.load()
        XCTAssertEqual(expired.count, 0)
        XCTAssertEqual(expired.retention, .sevenDays)
        XCTAssertEqual(expired.presentation(for: key), .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.receipts(owner).path))
        let metadata = try String(contentsOf: fixture.catalog(owner), encoding: .utf8)
        XCTAssertFalse(metadata.contains("Fixture.md"))
        XCTAssertFalse(metadata.localizedCaseInsensitiveContains(receipt.vaultID.uuidString))
        let replay = try await restarted.record(receipt, for: key, createdAt: fixture.clock.date,
                                                expectedEpoch: expired.epoch)
        XCTAssertEqual(replay.presentation(for: key), .removed)
    }

    func testRetentionCanBeNinetyDaysAndShorteningCleansExpiredEvidenceImmediately() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = fixture.store(owner: LocalProfileID())
        let key = NativeLocalCitationStore.Key(threadID: UUID(), messageID: UUID())
        let receipt = try NativeMemoryCitationReceipt(vaultID: UUID(), paths: ["shared/Fixture.md"])

        let longer = try await store.setRetention(.ninetyDays)
        _ = try await store.record(receipt, for: key, createdAt: fixture.clock.date,
                                   expectedEpoch: longer.epoch)
        fixture.clock.advance(31 * 86_400)
        let at31 = try await store.load()
        XCTAssertEqual(at31.presentation(for: key), .receipt(receipt))
        let shorter = try await store.setRetention(.thirtyDays)
        XCTAssertEqual(shorter.presentation(for: key), .removed)
        let lengthened = try await store.setRetention(.ninetyDays)
        XCTAssertEqual(lengthened.presentation(for: key), .removed)
    }

    func testDeleteRequiresExactWordsIsOwnerScopedAndFencesEarlierClonedStore() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let owner = LocalProfileID(), other = LocalProfileID()
        let store = fixture.store(owner: owner), otherStore = fixture.store(owner: other)
        let clonedStore = fixture.store(owner: owner)
        let key = NativeLocalCitationStore.Key(threadID: UUID(), messageID: UUID())
        let sharedMessage = NativeLocalCitationStore.Key(threadID: UUID(), messageID: key.messageID)
        let late = NativeLocalCitationStore.Key(threadID: key.threadID, messageID: UUID())
        let receipt = try NativeMemoryCitationReceipt(vaultID: UUID(), paths: ["shared/Fixture.md"])
        let ownerEpoch = try await store.load().epoch
        let otherEpoch = try await otherStore.load().epoch
        _ = try await store.record(receipt, for: key, createdAt: fixture.clock.date, expectedEpoch: ownerEpoch)
        _ = try await store.record(receipt, for: sharedMessage, createdAt: fixture.clock.date, expectedEpoch: ownerEpoch)
        _ = try await otherStore.record(receipt, for: key, createdAt: fixture.clock.date, expectedEpoch: otherEpoch)

        do {
            _ = try await store.deleteAll(confirmation: "delete all local citations", reviewedEpoch: ownerEpoch)
            XCTFail("A lower-case prompt must not authorize permanent deletion")
        } catch NativeLocalCitationStore.Failure.confirmationRequired { }
        let beforeDelete = try await clonedStore.load()
        XCTAssertEqual(beforeDelete.count, 2)
        let deleted = try await store.deleteAll(confirmation: NativeLocalCitationStore.deleteConfirmation,
                                               reviewedEpoch: ownerEpoch)
        XCTAssertEqual(deleted.count, 0)
        XCTAssertEqual(deleted.presentation(for: key), .removed)
        XCTAssertEqual(deleted.presentation(for: sharedMessage), .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.receipts(owner).path))
        let isolated = try await otherStore.load()
        XCTAssertEqual(isolated.presentation(for: key), .receipt(receipt))

        do {
            _ = try await clonedStore.record(receipt, for: late, createdAt: fixture.clock.date,
                                             expectedEpoch: beforeDelete.epoch)
            XCTFail("An earlier operation cannot recreate deleted evidence")
        } catch NativeLocalCitationStore.Failure.staleReview { }
        let restarted = try await fixture.store(owner: owner).load()
        XCTAssertEqual(restarted.presentation(for: key), .removed)
        XCTAssertEqual(restarted.presentation(for: late), .none)
    }

    func testRestartFinishesPurgeAfterTheCatalogWasCommittedBeforeUnlink() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let owner = LocalProfileID()
        let store = fixture.store(owner: owner)
        let key = NativeLocalCitationStore.Key(threadID: UUID(), messageID: UUID())
        let receipt = try NativeMemoryCitationReceipt(vaultID: UUID(), paths: ["shared/Fixture.md"])
        let epoch = try await store.load().epoch
        _ = try await store.record(receipt, for: key, createdAt: fixture.clock.date, expectedEpoch: epoch)
        let evidence = fixture.receipts(owner)
        let prePurgeBytes = try Data(contentsOf: evidence)
        _ = try await store.deleteAll(confirmation: NativeLocalCitationStore.deleteConfirmation, reviewedEpoch: epoch)
        try prePurgeBytes.write(to: evidence)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: evidence.path)

        let restarted = try await fixture.store(owner: owner).load()
        XCTAssertEqual(restarted.presentation(for: key), .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: evidence.path))
    }

    func testMissingEvidenceRetainsAVisibleRemovedReceiptMarker() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let profile = LocalProfileID()
        let store = fixture.store(owner: profile)
        let key = NativeLocalCitationStore.Key(threadID: UUID(), messageID: UUID())
        let receipt = try NativeMemoryCitationReceipt(vaultID: UUID(), paths: ["shared/Fixture.md"])
        let epoch = try await store.load().epoch
        _ = try await store.record(receipt, for: key, createdAt: fixture.clock.date, expectedEpoch: epoch)
        try FileManager.default.removeItem(at: fixture.receipts(profile))
        let reopened = try await fixture.store(owner: profile).load()
        XCTAssertEqual(reopened.presentation(for: key), .removed)
        XCTAssertEqual(reopened.count, 0)
    }

    func testOversizedEvidenceIsRefusedBeforeDecodeAndRetainedWithoutTruncating() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let owner = LocalProfileID()
        let store = fixture.store(owner: owner)
        _ = try await store.load()
        let evidence = fixture.receipts(owner)
        let size = 8 * 1024 * 1024 + 1
        XCTAssertTrue(FileManager.default.createFile(atPath: evidence.path,
            contents: Data(repeating: 0, count: size), attributes: [.posixPermissions: 0o600]))
        do {
            _ = try await store.load()
            XCTFail("An oversized private evidence file must not be loaded")
        } catch NativeLocalCitationStore.Failure.unsafeStorage { }
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: evidence.path)[.size] as? NSNumber)?.intValue, size)
    }

    func testSymlinkToAnotherProfilesReceiptIsRefusedAndDoesNotChangeTarget() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let owner = LocalProfileID(), other = LocalProfileID()
        let store = fixture.store(owner: owner), otherStore = fixture.store(owner: other)
        let key = NativeLocalCitationStore.Key(threadID: UUID(), messageID: UUID())
        let receipt = try NativeMemoryCitationReceipt(vaultID: UUID(), paths: ["shared/Fixture.md"])
        _ = try await store.load()
        let otherEpoch = try await otherStore.load().epoch
        _ = try await otherStore.record(receipt, for: key, createdAt: fixture.clock.date, expectedEpoch: otherEpoch)
        let target = fixture.receipts(other)
        let original = try Data(contentsOf: target)
        try FileManager.default.createSymbolicLink(at: fixture.receipts(owner), withDestinationURL: target)
        do {
            _ = try await store.load()
            XCTFail("Citation profiles must not follow symlinks")
        } catch NativeLocalCitationStore.Failure.unsafeStorage { }
        XCTAssertEqual(try Data(contentsOf: target), original)
    }

    func testNewCompletionsUseSeparateReceiptAndUnchangedChatReaderStillOpensLegacyAndNewMessages() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let profile = LocalProfileID()
        let receipt = try NativeMemoryCitationReceipt(vaultID: UUID(), paths: ["shared/Fixture.md"])
        let storage = NativeChatThreadMemoryStorage()
        let chatProfile = ChatCleanupTestProfile(profile)
        let beforeUpgrade = NativeChatLibraryService(ownerID: profile, profile: chatProfile, storage: storage)
        await beforeUpgrade.load()
        let thread = try await beforeUpgrade.createThread()
        let legacyID = try await complete(beforeUpgrade, threadID: thread.id, receipt: receipt)
        let preserved = try await storage.load(ownerID: profile)

        let afterUpgrade = NativeChatLibraryService(ownerID: profile, profile: chatProfile, storage: storage)
        afterUpgrade.bindLocalCitationStore(appRoot: fixture.root)
        await afterUpgrade.load()
        let newID = try await complete(afterUpgrade, threadID: thread.id, receipt: receipt)
        XCTAssertEqual(afterUpgrade.localCitationPresentation(threadID: thread.id, messageID: newID), .receipt(receipt))
        XCTAssertEqual(afterUpgrade.localCitationPresentation(threadID: UUID(), messageID: newID), .none)
        let inlineCount = try await afterUpgrade.localCitationReceiptCount(reviewedOwner: profile)
        XCTAssertEqual(inlineCount, 1)
        let downgradeDocument = try await storage.load(ownerID: profile)
        let legacyMessage = try XCTUnwrap(downgradeDocument.threads.first?.messages.first { $0.id == legacyID })
        XCTAssertEqual(legacyMessage, preserved.threads.first?.messages.first { $0.id == legacyID })
        XCTAssertEqual(legacyMessage.memoryCitation, receipt)
        let newMessage = try XCTUnwrap(downgradeDocument.threads.first?.messages.first { $0.id == newID })
        XCTAssertNil(newMessage.memoryCitation)

        let reopened = NativeChatLibraryService(ownerID: profile, profile: ChatCleanupTestProfile(profile),
            storage: NativeChatThreadMemoryStorage(document: downgradeDocument))
        reopened.bindLocalCitationStore(appRoot: fixture.root)
        await reopened.load()
        XCTAssertEqual(reopened.localCitationPresentation(threadID: thread.id, messageID: newID), .receipt(receipt))
        let epoch = try XCTUnwrap(reopened.localCitationSnapshot?.epoch)
        try await reopened.deleteAllLocalCitations(confirmation: NativeLocalCitationStore.deleteConfirmation,
                                                  reviewedEpoch: epoch)
        XCTAssertEqual(reopened.localCitationPresentation(threadID: thread.id, messageID: newID), .removed)
        let afterDelete = try await storage.load(ownerID: profile)
        XCTAssertEqual(afterDelete, downgradeDocument, "Citation cleanup never rewrites chats")
    }

    func testRevokedCompletionPublishesNoReceipt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let profile = LocalProfileID()
        let service = NativeChatLibraryService(ownerID: profile, profile: ChatCleanupTestProfile(profile),
            storage: NativeChatThreadMemoryStorage())
        service.bindLocalCitationStore(appRoot: fixture.root)
        await service.load()
        let thread = try await service.createThread()
        let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id,
            selectionGeneration: 1, requestID: UUID().uuidString)
        try service.reserveRun(owner)
        let assistant = UUID()
        _ = try await service.beginExecution(prompt: "Fixture question", userMessageID: UUID(),
            assistantMessageID: assistant, provider: .developerDefault, owner: owner)
        let receipt = try NativeMemoryCitationReceipt(vaultID: UUID(), paths: ["shared/Fixture.md"])
        let revoked = try NativeWorkspacePublicationFence(grantID: UUID().uuidString.lowercased())
        revoked.revoke()
        do {
            _ = try await service.completeExecution(text: "[Memory: shared/Fixture.md]", finishReason: "stop",
                usage: nil, owner: owner, memoryCitation: receipt, publicationFence: revoked)
            XCTFail("A revoked completion must not be published")
        } catch NativeRuntimeError.cancelled { }
        XCTAssertEqual(service.localCitationSnapshot?.count, 0)
        XCTAssertEqual(service.localCitationPresentation(threadID: thread.id, messageID: assistant), .none)
        _ = try await service.terminalizeExecution(owner: owner, status: .cancelled)
        service.releaseRun(owner)
    }

    func testCitationStoreFailuresNeverPreventReplyAndMarkerSurvivesRestart() async throws {
        for failure in ["corrupt", "oversized", "busy", "identifiers", "unsafe", "stale"] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let profile = LocalProfileID()
            let storage = NativeChatThreadMemoryStorage()
            let service = NativeChatLibraryService(ownerID: profile, profile: ChatCleanupTestProfile(profile), storage: storage)
            service.bindLocalCitationStore(appRoot: fixture.root)
            await service.load()
            let thread = try await service.createThread()
            var lock: Int32 = -1
            defer { if lock >= 0 { _ = flock(lock, LOCK_UN); _ = Darwin.close(lock) } }
            switch failure {
            case "corrupt": try Data("broken".utf8).write(to: fixture.catalog(profile))
            case "oversized":
                XCTAssertTrue(FileManager.default.createFile(atPath: fixture.receipts(profile).path,
                    contents: Data(repeating: 0, count: 8 * 1024 * 1024 + 1), attributes: [.posixPermissions: 0o600]))
            case "busy":
                lock = Darwin.open(fixture.storeRoot(profile).appendingPathComponent(".writer.lock").path, O_RDWR)
                XCTAssertGreaterThanOrEqual(lock, 0)
                XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)
            case "unsafe":
                try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fixture.catalog(profile).path)
            case "stale":
                _ = try await fixture.store(owner: profile).deleteAll(
                    confirmation: NativeLocalCitationStore.deleteConfirmation,
                    reviewedEpoch: XCTUnwrap(service.localCitationSnapshot?.epoch))
            default:
                var catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture.catalog(profile))) as? [String: Any])
                catalog["known"] = (0..<65_536).map { _ in ["threadID": thread.id.uuidString, "messageID": UUID().uuidString] }
                try JSONSerialization.data(withJSONObject: catalog).write(to: fixture.catalog(profile))
            }
            let receipt = try NativeMemoryCitationReceipt(vaultID: UUID(), paths: ["shared/Fixture.md"])
            let message = try await complete(service, threadID: thread.id, receipt: receipt)
            XCTAssertEqual(service.localCitationPresentation(threadID: thread.id, messageID: message), .notKept, failure)
            let status = fixture.root.appendingPathComponent("local-citation-status-" + profile.rawValue.uuidString.lowercased())
            XCTAssertEqual(try fixture.mode(status), 0o700)
            XCTAssertEqual(try fixture.mode(status.appendingPathComponent("catalog.json")), 0o600)
            let document = try await storage.load(ownerID: profile)
            XCTAssertEqual(document.threads.first?.messages.last?.id, message, failure)
            XCTAssertEqual(document.threads.first?.executions.last?.status, .complete, failure)
            // The saved transcript remains readable after an independent service reload.
            let reopened = NativeChatLibraryService(ownerID: profile, profile: ChatCleanupTestProfile(profile),
                storage: NativeChatThreadMemoryStorage(document: document))
            reopened.bindLocalCitationStore(appRoot: fixture.root)
            await reopened.load()
            XCTAssertEqual(reopened.localCitationPresentation(threadID: thread.id, messageID: message), .notKept, failure)
        }
    }

    func testReplyStillSavesWhenBothCitationAndFailureStoresAreUnavailable() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let profile = LocalProfileID()
        let storage = NativeChatThreadMemoryStorage()
        let service = NativeChatLibraryService(ownerID: profile, profile: ChatCleanupTestProfile(profile), storage: storage)
        service.bindLocalCitationStore(appRoot: fixture.root)
        await service.load()
        let thread = try await service.createThread()
        try Data("broken".utf8).write(to: fixture.catalog(profile))
        let status = fixture.root.appendingPathComponent("local-citation-status-" + profile.rawValue.uuidString.lowercased())
        try FileManager.default.removeItem(at: status)
        try Data("unavailable".utf8).write(to: status)
        let message = try await complete(service, threadID: thread.id,
            receipt: NativeMemoryCitationReceipt(vaultID: UUID(), paths: ["shared/Fixture.md"]))
        XCTAssertEqual(service.localCitationPresentation(threadID: thread.id, messageID: message), .notKept)
        let saved = try await storage.load(ownerID: profile)
        XCTAssertEqual(saved.threads.first?.messages.last?.id, message)
    }

    func testTombstonesPruneOnlyAfterNinetyDaysPastExpiryAndInterruptedPruneCannotResurrectEvidence() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let owner = LocalProfileID(), store = fixture.store(owner: owner)
        let key = NativeLocalCitationStore.Key(threadID: UUID(), messageID: UUID())
        let receipt = try NativeMemoryCitationReceipt(vaultID: UUID(), paths: ["shared/Fixture.md"])
        let epoch = try await store.setRetention(.sevenDays).epoch
        _ = try await store.record(receipt, for: key, createdAt: fixture.clock.date, expectedEpoch: epoch)
        let oldEvidence = try Data(contentsOf: fixture.receipts(owner))
        fixture.clock.advance(7 * 86_400)
        _ = try await store.load()
        fixture.clock.advance(90 * 86_400)
        let atBoundary = try await store.load()
        XCTAssertEqual(atBoundary.presentation(for: key), .removed)
        // Crash after the catalog tombstone write but before evidence removal.
        try oldEvidence.write(to: fixture.receipts(owner))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fixture.receipts(owner).path)
        fixture.clock.advance(1)
        let restarted = try await fixture.store(owner: owner).load()
        XCTAssertEqual(restarted.presentation(for: key), .none)
        XCTAssertEqual(restarted.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.receipts(owner).path))
    }

    func testLegacyCatalogWithoutDeadlinesIsConservativelyPrunedWithoutExpandingItsIdentifiers() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let owner = LocalProfileID(), store = fixture.store(owner: owner)
        _ = try await store.load()
        let key = NativeLocalCitationStore.Key(threadID: UUID(), messageID: UUID())
        var catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture.catalog(owner))) as? [String: Any])
        catalog.removeValue(forKey: "forgetAfter")
        catalog.removeValue(forKey: "legacyForgetAfter")
        catalog["known"] = [["threadID": key.threadID.uuidString, "messageID": key.messageID.uuidString]]
        try JSONSerialization.data(withJSONObject: catalog).write(to: fixture.catalog(owner))
        let loaded = try await store.load()
        XCTAssertEqual(loaded.presentation(for: key), .removed)
        let upgraded = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture.catalog(owner))) as? [String: Any])
        XCTAssertNotNil(upgraded["legacyForgetAfter"])
        XCTAssertNil(upgraded["forgetAfter"])
        fixture.clock.advance(90 * 86_400 + 1)
        let pruned = try await fixture.store(owner: owner).load()
        XCTAssertEqual(pruned.presentation(for: key), .none)
    }

    func testConfirmedDeletionPrunesOnlyThatThreadAndDeleteAllPrunesExpiredTombstones() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let owner = LocalProfileID(), store = fixture.store(owner: owner)
        let gone = NativeLocalCitationStore.Key(threadID: UUID(), messageID: UUID())
        let archived = NativeLocalCitationStore.Key(threadID: UUID(), messageID: UUID())
        let receipt = try NativeMemoryCitationReceipt(vaultID: UUID(), paths: ["shared/Fixture.md"])
        let epoch = try await store.load().epoch
        for key in [gone, archived] {
            _ = try await store.record(receipt, for: key, createdAt: fixture.clock.date, expectedEpoch: epoch)
        }
        let pruned = try await store.forgetDeletedThread(gone.threadID)
        XCTAssertEqual(pruned.presentation(for: gone), .none)
        XCTAssertEqual(pruned.presentation(for: archived), .receipt(receipt))
        fixture.clock.advance(120 * 86_400 + 1)
        let deleted = try await store.deleteAll(confirmation: NativeLocalCitationStore.deleteConfirmation, reviewedEpoch: epoch)
        XCTAssertEqual(deleted.presentation(for: archived), .none)
        let catalog = try String(contentsOf: fixture.catalog(owner), encoding: .utf8)
        XCTAssertFalse(catalog.contains(gone.messageID.uuidString))
        XCTAssertFalse(catalog.contains(archived.messageID.uuidString))
    }

    func testRecordCountAndEightMegabyteCapsEvictOldestFirst() async throws {
        for byteLimit in [false, true] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let owner = LocalProfileID(), store = fixture.store(owner: owner)
            let epoch = try await store.load().epoch
            let paths = byteLimit ? (0..<32).map { "shared/" + String(repeating: "x", count: 220) + "-\($0).md" } : ["shared/Fixture.md"]
            let receipt = try NativeMemoryCitationReceipt(vaultID: UUID(), paths: paths)
            let receiptObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(receipt))
            let thread = UUID()
            let keys = (0..<2_048).map { _ in NativeLocalCitationStore.Key(threadID: thread, messageID: UUID()) }
            let recordObjects: [[String: Any]] = keys.enumerated().map { index, key in
                ["key": ["threadID": key.threadID.uuidString, "messageID": key.messageID.uuidString],
                 "createdAt": fixture.clock.date.addingTimeInterval(Double(index)).timeIntervalSinceReferenceDate,
                 "receipt": receiptObject]
            }
            var count = 2_048
            func evidence(_ count: Int) throws -> Data {
                try JSONSerialization.data(withJSONObject: ["version": 1, "owner": owner.rawValue.uuidString,
                    "epoch": epoch.uuidString, "records": Array(recordObjects.prefix(count))])
            }
            if byteLimit {
                // Fill to the exact file cap without thousands of disk writes.
                var lower = 1, upper = count
                while lower < upper {
                    let middle = (lower + upper + 1) / 2
                    if try evidence(middle).count <= 8 * 1024 * 1024 { lower = middle }
                    else { upper = middle - 1 }
                }
                count = lower
            }
            var catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixture.catalog(owner))) as? [String: Any])
            catalog["live"] = keys.prefix(count).map { ["threadID": $0.threadID.uuidString, "messageID": $0.messageID.uuidString] }
            try JSONSerialization.data(withJSONObject: catalog).write(to: fixture.catalog(owner))
            try evidence(count).write(to: fixture.receipts(owner))
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fixture.receipts(owner).path)
            let newKey = NativeLocalCitationStore.Key(threadID: thread, messageID: UUID())
            let result = try await store.record(receipt, for: newKey,
                createdAt: fixture.clock.date.addingTimeInterval(3_000), expectedEpoch: epoch)
            XCTAssertEqual(result.presentation(for: keys[0]), .removed)
            XCTAssertEqual(result.presentation(for: keys[count - 1]), .receipt(receipt))
            XCTAssertEqual(result.presentation(for: newKey), .receipt(receipt))
            XCTAssertLessThanOrEqual(result.count, 2_048)
            XCTAssertLessThanOrEqual(try Data(contentsOf: fixture.receipts(owner)).count, 8 * 1024 * 1024)
        }
    }

    private func complete(_ service: NativeChatLibraryService, threadID: UUID,
                          receipt: NativeMemoryCitationReceipt) async throws -> UUID {
        let owner = NativeChatRunOwner(paneID: UUID(), threadID: threadID,
            selectionGeneration: 1, requestID: UUID().uuidString)
        try service.reserveRun(owner)
        defer { service.releaseRun(owner) }
        let assistant = UUID()
        _ = try await service.beginExecution(prompt: "Fixture question", userMessageID: UUID(),
            assistantMessageID: assistant, provider: .developerDefault, owner: owner)
        _ = try await service.completeExecution(text: "[Memory: shared/Fixture.md]", finishReason: "stop",
            usage: nil, owner: owner, memoryCitation: receipt)
        return assistant
    }

    private struct Fixture {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-citation-sidecar-" + UUID().uuidString, isDirectory: true)
        let clock = ControlledClock()
        init() throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        }
        func store(owner: LocalProfileID) -> NativeLocalCitationStore {
            NativeLocalCitationStore(appRoot: root, owner: owner, now: { clock.date })
        }
        func storeRoot(_ owner: LocalProfileID) -> URL {
            root.appendingPathComponent("local-citations-" + owner.rawValue.uuidString.lowercased(), isDirectory: true)
        }
        func receipts(_ owner: LocalProfileID) -> URL { storeRoot(owner).appendingPathComponent("receipts.json") }
        func catalog(_ owner: LocalProfileID) -> URL { storeRoot(owner).appendingPathComponent("catalog.json") }
        func mode(_ url: URL) throws -> Int {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    private final class ControlledClock: @unchecked Sendable {
        private let lock = NSLock()
        private var instant = Date(timeIntervalSince1970: 1_700_000_000)
        var date: Date { lock.withLock { instant } }
        func advance(_ seconds: TimeInterval) { lock.withLock { instant = instant.addingTimeInterval(seconds) } }
    }
}
