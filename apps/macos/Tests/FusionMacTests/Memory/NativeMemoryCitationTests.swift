import Foundation
import FusionCore
import XCTest
@testable import FusionMac

@MainActor final class NativeMemoryCitationTests: XCTestCase {
    func testCitationDocumentCheckUsesOnlyCurrentScopedRegularFile() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-citation-document-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = try NativeMemoryVault(url: root)
        _ = try await vault.save("shared/Saved.md", text: "Synthetic saved note", expectedHash: nil)
        let saved = try await vault.containsCitationDocument("shared/Saved.md")
        let missing = try await vault.containsCitationDocument("shared/Missing.md")
        let privatePath = try await vault.containsCitationDocument("private/Secret.md")
        XCTAssertTrue(saved)
        XCTAssertFalse(missing)
        XCTAssertFalse(privatePath)
        try Data("Synthetic outside note".utf8).write(to: root.appendingPathComponent("Outside.md"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("shared/Link.md"),
            withDestinationURL: root.appendingPathComponent("Outside.md"))
        let linked = try await vault.containsCitationDocument("shared/Link.md")
        XCTAssertFalse(linked)
    }

    func testLegacyInlineCitationSurvivesDocumentReloadOnlyForExactVaultSelection() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-citation-restart-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "fusion.citation.restart.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = LocalProfileID()
        let bookmarks = NativeMemoryGalaxyBookmarks(defaults: defaults)
        let access = NativeMemoryVaultAccess(bookmarks: bookmarks)
        let vaultRoot = root.appendingPathComponent("Vault", isDirectory: true)
        try FileManager.default.createDirectory(at: vaultRoot, withIntermediateDirectories: false)
        try await access.choose(vaultRoot, profile: profile)
        let vault = try await access.vault(profile)
        _ = try await vault.save("shared/Read.md", text: "Synthetic citation body", expectedHash: nil)
        let binding = try NativeMemoryRunBinding(profile: profile, record: XCTUnwrap(access.grant(profile)),
            destination: nil, workspaceKey: "", access: access)
        binding.recordPublishedRead("shared/Read.md")
        let published = try XCTUnwrap(binding.citationReceipt())
        let receipt = try NativeMemoryCitationReceipt(vaultID: published.vaultID, paths: published.paths)
        let storage = NativeChatThreadMemoryStorage()
        let service = NativeChatLibraryService(ownerID: profile, profile: ChatCleanupTestProfile(profile), storage: storage)
        await service.load()
        let thread = try await service.createThread()
        let owner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id,
            selectionGeneration: 1, requestID: "citation-restart")
        try service.reserveRun(owner)
        let assistantID = UUID()
        _ = try await service.beginExecution(prompt: "Synthetic question", userMessageID: UUID(),
            assistantMessageID: assistantID, provider: .developerDefault, owner: owner)
        _ = try await service.completeExecution(text: "[Memory: shared/Read.md]", finishReason: "stop",
            usage: nil, owner: owner, memoryCitation: receipt, publicationFence: binding.selectionFence)
        service.releaseRun(owner)
        let saved = try await storage.load(ownerID: profile)

        func restartedPane() async throws -> NativeChatPaneStore {
            let restarted = NativeChatLibraryService(ownerID: profile, profile: ChatCleanupTestProfile(profile),
                storage: NativeChatThreadMemoryStorage(document: saved))
            await restarted.load()
            let pane = NativeChatPaneStore(paneID: UUID(), runtime: CitationRestartRuntime(),
                provider: .developerDefault, library: restarted)
            pane.select(threadID: thread.id)
            return pane
        }
        let pane = try await restartedPane()
        let restored = try XCTUnwrap(pane.memoryCitations[assistantID], "Verified turn provenance must survive restart")
        XCTAssertEqual(restored, receipt)
        XCTAssertTrue(restored.permits("shared/Read.md", vaultID: access.grant(profile)?.id))
        XCTAssertFalse(restored.permits("shared/Unread.md", vaultID: access.grant(profile)?.id))
        let reopenedNote = try await vault.read("shared/Read.md")
        XCTAssertEqual(reopenedNote.text, "Synthetic citation body")
        let rendered = ChatMarkdownParser.parse("[Memory: shared/Read.md]").presentingMemoryCitations(restored)
        XCTAssertFalse(rendered.visibleText.contains("unverified"))
        bookmarks.forget(profile)
        let forgotten = try await restartedPane()
        XCTAssertFalse(try XCTUnwrap(forgotten.memoryCitations[assistantID])
            .permits("shared/Read.md", vaultID: access.grant(profile)?.id))
        try await access.choose(vaultRoot, profile: profile)
        let replaced = try await restartedPane()
        XCTAssertFalse(try XCTUnwrap(replaced.memoryCitations[assistantID])
            .permits("shared/Read.md", vaultID: access.grant(profile)?.id),
            "Reselecting the same directory is a new vault selection")

        let revokedOwner = NativeChatRunOwner(paneID: UUID(), threadID: thread.id,
            selectionGeneration: 2, requestID: "citation-revoked")
        try service.reserveRun(revokedOwner)
        _ = try await service.beginExecution(prompt: "Synthetic revoked completion", userMessageID: UUID(),
            assistantMessageID: UUID(), provider: .developerDefault, owner: revokedOwner)
        let before = try await storage.load(ownerID: profile)
        do {
            _ = try await service.completeExecution(text: "[Memory: shared/Read.md]", finishReason: "stop",
                usage: nil, owner: revokedOwner, memoryCitation: receipt, publicationFence: binding.selectionFence)
            XCTFail("A revoked selection must not publish its response or citation metadata")
        } catch NativeRuntimeError.cancelled { }
        let after = try await storage.load(ownerID: profile)
        XCTAssertEqual(before, after)
        _ = try await service.terminalizeExecution(owner: revokedOwner, status: .cancelled)
        service.releaseRun(revokedOwner)
    }

    func testPersistedReceiptIncludesOnlyExactRenderedCitations() throws {
        let receipt = try NativeMemoryCitationReceipt(vaultID: UUID(),
            paths: ["shared/Read.md", "shared/Unused.md", "shared/Code.md", "shared/Café.md"])
        let text = "[Memory: shared/Read.md] [Memory: shared/Read.md] [Memory: shared/Guess.md] " +
            "`[Memory: shared/Code.md]` [Memory: shared/Cafe\u{301}.md]"
        XCTAssertEqual(NativeMemoryCitationReceipt.capture(vaultID: receipt.vaultID,
            paths: receipt.paths + ["shared/Unsupported.csv", "../unsafe.md"], text: text)?.paths, ["shared/Read.md"])
        XCTAssertNil(NativeMemoryCitationReceipt.capture(vaultID: receipt.vaultID,
            paths: receipt.paths, text: "No citations in this response."))
        XCTAssertNil(NativeMemoryCitationReceipt.capture(vaultID: receipt.vaultID,
            paths: ["shared/Unsupported.csv"], text: "[Memory: shared/Unsupported.csv]"))
        XCTAssertNil(NativeMemoryCitationReceipt.capture(vaultID: receipt.vaultID,
            paths: receipt.paths, text: String(repeating: "x", count: 16_384) + text))
    }

    func testCitationMetadataStaysWithinLegacyAssistantReservation() throws {
        let path = "shared/a.md"
        let receipt = try NativeMemoryCitationReceipt(vaultID: UUID(), paths: [path])
        let citation = "[Memory: \(path)]"
        let limit = NativeChatLibraryLimits.maximumAssistantMessageBytes
        let content = String(repeating: "\u{0}", count: limit - citation.utf8.count) + citation
        let message = try NativeChatMessageRecord(id: UUID(), role: .assistant, content: content,
            createdAtMilliseconds: 0, memoryCitation: receipt)
        let legacyMaximum = try NativeChatMessageRecord(id: message.id, role: .assistant,
            content: String(repeating: "\u{0}", count: limit), createdAtMilliseconds: 0)
        let encoder = JSONEncoder()
        XCTAssertLessThanOrEqual(try encoder.encode(message).count, try encoder.encode(legacyMaximum).count)
        XCTAssertEqual(try JSONDecoder().decode(NativeChatMessageRecord.self, from: encoder.encode(message)), message)
        XCTAssertNoThrow(try NativeChatMessageRecord(role: .assistant,
            content: String(repeating: "\u{0}", count: limit), memoryCitation: receipt))
        XCTAssertThrowsError(try NativeChatMessageRecord(role: .user, content: citation, memoryCitation: receipt))
        XCTAssertFalse(String(decoding: try encoder.encode(legacyMaximum), as: UTF8.self).contains("memoryCitation"))
    }

    func testMalformedPersistedCitationMetadataIsRejected() throws {
        for paths in [["/tmp/a.md"], ["shared/../a.md"], ["shared/.hidden.md"], ["other/a.md"],
                      ["workspaces/bad key/a.md"], ["shared/a.md", "shared/a.md"],
                      ["shared/" + String(repeating: "a", count: 240) + ".md"],
                      (0..<33).map { "shared/\($0).md" }] {
            XCTAssertThrowsError(try NativeMemoryCitationReceipt(vaultID: UUID(), paths: paths))
        }
        let message = try NativeChatMessageRecord(role: .assistant, content: "[Memory: shared/a.md]",
            memoryCitation: NativeMemoryCitationReceipt(vaultID: UUID(), paths: ["shared/a.md"]))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any])
        var receipt = try XCTUnwrap(object["memoryCitation"] as? [String: Any])
        receipt["bookmark"] = "must not be accepted"
        object["memoryCitation"] = receipt
        XCTAssertThrowsError(try JSONDecoder().decode(NativeChatMessageRecord.self,
            from: JSONSerialization.data(withJSONObject: object)))
        object["memoryCitation"] = NSNull()
        XCTAssertThrowsError(try JSONDecoder().decode(NativeChatMessageRecord.self,
            from: JSONSerialization.data(withJSONObject: object)))
    }

    func testOnlyExactReceiptPathsLinkAndCodeStaysInert() throws {
        let receipt = try NativeMemoryCitationReceipt(vaultID: UUID(), paths: ["shared/Read.md", "shared/Café.md"])
        let message = "[Memory: shared/Read.md] [Memory: shared/Guess.md] [Memory: shared/Cafe\u{301}.md] `[Memory: shared/Read.md]`"
        let parsed = ChatMarkdownParser.parse(message).presentingMemoryCitations(receipt)
        guard case .paragraph(let body) = try XCTUnwrap(parsed.blocks.first) else { return XCTFail("Expected prose") }
        let links = body.runs.compactMap(\.link)
        XCTAssertEqual(links.count, 1)
        XCTAssertEqual(NativeMemoryCitationReceipt.path(from: links[0]), "shared/Read.md")
        XCTAssertTrue(parsed.visibleText.contains("[Memory: shared/Guess.md] (unverified)"))
        XCTAssertTrue(parsed.visibleText.contains("[Memory: shared/Cafe\u{301}.md] (unverified)"))
    }

    func testPastedCitationRequiresExactAssistantReceiptBeforeLinking() throws {
        let citation = "[Memory: shared/Saved.md]"
        let pasted = ChatMarkdownParser.parse(citation).presentingMemoryCitations(nil)
        guard case .paragraph(let unverified) = try XCTUnwrap(pasted.blocks.first) else {
            return XCTFail("Expected pasted citation prose")
        }
        XCTAssertTrue(unverified.runs.compactMap(\.link).isEmpty)
        XCTAssertEqual(pasted.visibleText, citation + " (unverified)")

        let receipt = try NativeMemoryCitationReceipt(vaultID: UUID(), paths: ["shared/Saved.md"])
        let verified = ChatMarkdownParser.parse(citation + " [Memory: private/Secret.md]")
            .presentingMemoryCitations(receipt)
        guard case .paragraph(let body) = try XCTUnwrap(verified.blocks.first) else {
            return XCTFail("Expected verified citation prose")
        }
        XCTAssertEqual(body.runs.compactMap(\.link).compactMap(NativeMemoryCitationReceipt.path(from:)),
                       ["shared/Saved.md"])
    }

    func testPinnedTextFilesRoundTripInPersistedCitationReceipts() throws {
        let vaultID = UUID()
        let paths = ["shared/One.txt", "handoffs/Two.JSON", "workspaces/project/Three.yaml", "shared/Four.yml"]
        let text = paths.map { "[Memory: \($0)]" }.joined(separator: " ") + " [Memory: shared/Guess.json]"
        let receipt = try XCTUnwrap(NativeMemoryCitationReceipt.capture(vaultID: vaultID, paths: paths, text: text))
        let restored = try JSONDecoder().decode(NativeMemoryCitationReceipt.self, from: JSONEncoder().encode(receipt))
        let parsed = ChatMarkdownParser.parse(text).presentingMemoryCitations(restored)
        guard case .paragraph(let rendered) = try XCTUnwrap(parsed.blocks.first) else { return XCTFail("Expected prose") }
        XCTAssertEqual(rendered.runs.compactMap(\.link).compactMap(NativeMemoryCitationReceipt.path(from:)), paths)
        XCTAssertTrue(parsed.visibleText.contains("[Memory: shared/Guess.json] (unverified)"))
        XCTAssertFalse(restored.permits(paths[0], vaultID: UUID()))
        XCTAssertThrowsError(try NativeMemoryCitationReceipt(vaultID: vaultID, paths: ["shared/program.command"]))
    }

    func testUnverifiedCitationLabelCannotDisguiseWebLink() throws {
        let parsed = ChatMarkdownParser.parse(#"[\[Memory: shared/Guess.md\]](https://example.test)"#)
            .presentingMemoryCitations(nil)
        guard case .paragraph(let body) = try XCTUnwrap(parsed.blocks.first) else { return XCTFail("Expected prose") }
        XCTAssertTrue(body.runs.compactMap(\.link).isEmpty)
        XCTAssertEqual(parsed.visibleText, "[Memory: shared/Guess.md] (unverified)")
    }

    func testForgottenReceiptCannotOpenNoteInReplacementVault() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/fusion-citations-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "fusion.citation.test.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let bookmarks = NativeMemoryGalaxyBookmarks(defaults: defaults)
        let access = NativeMemoryVaultAccess(bookmarks: bookmarks)
        let profile = LocalProfileID()
        try await access.choose(root, profile: profile)
        let record = try XCTUnwrap(access.grant(profile))
        let citation = try NativeMemoryCitationReceipt(vaultID: record.id, paths: ["shared/Read.md"])
        XCTAssertTrue(citation.permits("shared/Read.md", vaultID: record.id))
        bookmarks.forget(profile)
        XCTAssertFalse(citation.permits("shared/Read.md", vaultID: bookmarks.record(profile)?.id))
        try await access.choose(root, profile: profile)
        XCTAssertFalse(citation.permits("shared/Read.md", vaultID: bookmarks.record(profile)?.id))
    }
}

private struct CitationRestartRuntime: NativeChatRuntime {
    func cancel(requestID: String) async {}
    func events(for request: NativeRuntimeGenerateRequest) -> AsyncThrowingStream<NativeRuntimeEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: NativeRuntimeError.cancelled) }
    }
}

actor ChatCleanupTestProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    private var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try .init(sequence: sequence)
    }
}
