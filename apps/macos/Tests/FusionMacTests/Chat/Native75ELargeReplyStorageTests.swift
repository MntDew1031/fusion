import AppKit
import SwiftUI
import CryptoKit
import Foundation
import FusionCore
import XCTest
@testable import FusionMac

/// Synthetic storage coverage complements native-context-cli's actual loopback POST.
final class Native75ELargeReplyStorageTests: XCTestCase {
    private enum Injected: Error { case stop }
    private struct Fixture {
        let root: URL
        let owner = LocalProfileID()
        init() throws {
            root = URL(fileURLWithPath: "/private/tmp/fusion-75e-reply-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }
        func store(checkpoint: @escaping @Sendable (NativeChatFolderStore.Phase) throws -> Void = { _ in }) -> NativeChatFolderStore {
            .init(rootURL: root, ownerID: owner, checkpoint: checkpoint)
        }
        func chat(_ id: UUID) -> URL { root.appendingPathComponent("chats-v2/\(id.uuidString)") }
        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }
    private func largeRecord() throws -> NativeChatFolderTransaction {
        // Worst-case JSON escaping makes the logical record exceed 8 MiB while
        // the raw answer is exactly 5 MiB. Include scalar/normalization edges.
        let edge = "e\u{301}👩🏽‍💻\r\n"
        let text = edge + String(repeating: "\u{1}", count: 5 * 1_024 * 1_024 - edge.utf8.count)
        return .init(messages: [try .init(id: UUID(), role: .assistant, content: text,
            createdAtMilliseconds: 2_000)], updatedAtMilliseconds: 2_000)
    }
    private func assertExact(_ actual: String?, _ expected: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual?.utf8.count, expected.utf8.count, file: file, line: line)
        XCTAssertEqual(actual.map { Data(SHA256.hash(data: Data($0.utf8))) },
            Data(SHA256.hash(data: Data(expected.utf8))), file: file, line: line)
    }
    func testFiveMiBReplyReloadsExactlyWithBoundedPhysicalRecordsAndIdempotentReplay() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store()
        let metadata = NativeChatFolderMetadata(ownerID: fixture.owner, createdAtMilliseconds: 1_000)
        let created = try await store.create(metadata: metadata)
        let record = try largeRecord()
        let saved = try await store.append(threadID: metadata.id, transaction: record, expectedRevision: created.metadata.revision)
        let log = try Data(contentsOf: fixture.chat(metadata.id).appendingPathComponent("messages.jsonl"))
        let lines = log.split(separator: 10)
        XCTAssertGreaterThan(lines.count, 1)
        XCTAssertTrue(lines.allSatisfy { $0.count < NativeChatFolderStore.maximumRecordBytes })
        let reopened = fixture.store()
        let page = try await reopened.page(threadID: metadata.id)
        assertExact(page.records.first?.messages.first?.content, record.messages[0].content)
        let replay = try await reopened.append(threadID: metadata.id, transaction: record, expectedRevision: 1)
        XCTAssertEqual(replay.metadata, saved.metadata)
        XCTAssertEqual(replay.metadata.messageCount, 1)
    }
    func testFiveMiBReplyAfterLogSyncRepairsMetadataExactlyOnce() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let store = fixture.store { if $0 == .logSynced { throw Injected.stop } }
        let metadata = NativeChatFolderMetadata(ownerID: fixture.owner, createdAtMilliseconds: 1_000)
        let created = try await store.create(metadata: metadata)
        let record = try largeRecord()
        do {
            _ = try await store.append(threadID: metadata.id, transaction: record, expectedRevision: created.metadata.revision)
            XCTFail("Expected injected failure")
        } catch { XCTAssertTrue(error is Injected) }
        let reopened = fixture.store()
        let recovered = try await reopened.metadata(threadID: metadata.id)
        XCTAssertEqual(recovered.messageCount, 1)
        XCTAssertEqual(recovered.revision, created.metadata.revision + 1)
        let page = try await reopened.page(threadID: metadata.id)
        assertExact(page.records.first?.messages.first?.content, record.messages[0].content)
    }
    func testIncompleteMultipartSuffixNeverPublishesAndCanBeRetried() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let metadata = NativeChatFolderMetadata(ownerID: fixture.owner, createdAtMilliseconds: 1_000)
        let created = try await fixture.store().create(metadata: metadata)
        let metaURL = fixture.chat(metadata.id).appendingPathComponent("meta.json")
        let logURL = fixture.chat(metadata.id).appendingPathComponent("messages.jsonl")
        let originalMetadata = try Data(contentsOf: metaURL)
        let record = try largeRecord()
        _ = try await fixture.store().append(threadID: metadata.id, transaction: record, expectedRevision: created.metadata.revision)
        let complete = try Data(contentsOf: logURL)
        let newlines = complete.indices.filter { complete[$0] == 10 }
        XCTAssertGreaterThan(newlines.count, 2)
        // One full part, every part without commit, and a torn commit trailer.
        for cut in [newlines[0] + 1, newlines[newlines.count - 2] + 1, complete.count - 1] {
            try originalMetadata.write(to: metaURL)
            try Data(complete.prefix(cut)).write(to: logURL)
            let reopened = fixture.store()
            let recovered = try await reopened.metadata(threadID: metadata.id)
            XCTAssertEqual(recovered.messageCount, 0)
            XCTAssertEqual(recovered.committedBytes, 0)
            XCTAssertEqual(try Data(contentsOf: logURL).count, 0)
            let saved = try await reopened.append(threadID: metadata.id, transaction: record, expectedRevision: recovered.revision)
            assertExact(saved.page.records.first?.messages.first?.content, record.messages[0].content)
        }
    }
    func testCommittedMultipartCorruptionFailsClosedWithoutRepairingBytes() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let metadata = NativeChatFolderMetadata(ownerID: fixture.owner, createdAtMilliseconds: 1_000)
        let created = try await fixture.store().create(metadata: metadata)
        let record = try largeRecord()
        _ = try await fixture.store().append(threadID: metadata.id, transaction: record, expectedRevision: created.metadata.revision)
        let logURL = fixture.chat(metadata.id).appendingPathComponent("messages.jsonl")
        var bytes = try Data(contentsOf: logURL)
        let marker = try XCTUnwrap(bytes.range(of: Data("\"payload\":\"".utf8)))
        bytes[marker.upperBound] = bytes[marker.upperBound] == 65 ? 66 : 65
        try bytes.write(to: logURL)
        do { _ = try await fixture.store().page(threadID: metadata.id); XCTFail("Corrupt payload accepted") }
        catch { XCTAssertEqual(error as? NativeChatLibraryError, .corrupt) }
        XCTAssertEqual(try Data(contentsOf: logURL), bytes)
    }

    func testRevokedMultipartPublicationLeavesNoVisibleReply() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let metadata = NativeChatFolderMetadata(ownerID: fixture.owner, createdAtMilliseconds: 1_000)
        let created = try await fixture.store().create(metadata: metadata)
        let record = try largeRecord()
        let fence = try NativeWorkspacePublicationFence(grantID: UUID().uuidString.lowercased())
        fence.revoke()
        do {
            _ = try await fixture.store().append(threadID: metadata.id, transaction: record,
                expectedRevision: created.metadata.revision, publicationFence: fence)
            XCTFail("Revoked final publication accepted")
        } catch { XCTAssertEqual(error as? NativeRuntimeError, .cancelled) }
        let reopened = fixture.store()
        let recovered = try await reopened.metadata(threadID: metadata.id)
        XCTAssertEqual(recovered.messageCount, 0)
        XCTAssertEqual(recovered.committedBytes, 0)
        let saved = try await reopened.append(threadID: metadata.id, transaction: record, expectedRevision: recovered.revision)
        assertExact(saved.page.records.first?.messages.first?.content, record.messages[0].content)
    }

    func testUncappedRelayRetainsFiniteDeltaQueueAndAcceptsSingleLargeTerminal() async throws {
        let full = String(repeating: "x", count: 5 * 1_024 * 1_024)
        let relay = NativeRuntimeEventRelay(maximumTextBytes: NativeChatLibraryLimits.maximumStreamedAssistantMessageBytes)
        try relay.yield(.completed(text: full, finishReason: "stop", usage: nil))
        XCTAssertThrowsError(try relay.yield(.completed(text: full, finishReason: "stop", usage: nil))) {
            XCTAssertEqual($0 as? NativeRuntimeError, NativeRuntimeEventRelay.overflow)
        }
        XCTAssertThrowsError(try relay.yield(.delta("late"))) {
            XCTAssertEqual($0 as? NativeRuntimeError, NativeRuntimeEventRelay.overflow)
        }
        relay.finish()
        var iterator = relay.stream(onCancel: {}).makeAsyncIterator()
        guard let event = try await iterator.next(),
              case .completed(let restored, _, _) = event else { return XCTFail("Missing terminal") }
        assertExact(restored, full)
        let blocked = NativeRuntimeEventRelay(maximumTextBytes: NativeChatLibraryLimits.maximumStreamedAssistantMessageBytes)
        let chunk = String(repeating: "x", count: 32 * 1_024)
        for _ in 0..<72 { try blocked.yield(.delta(chunk)) }
        XCTAssertThrowsError(try blocked.yield(.delta("x"))) {
            XCTAssertEqual($0 as? NativeRuntimeError, NativeRuntimeEventRelay.overflow)
        }
    }

    @MainActor
    func testFiveMiBStreamingAndFinishedViewsUseBoundedLosslessPages() throws {
        let text = try largeRecord().messages[0].content
        XCTAssertTrue(ChatMessageContentView(source: text, isStreaming: true).usesPages)
        XCTAssertTrue(ChatMessageContentView(source: text, isStreaming: false).usesPages)
        let start = ContinuousClock.now
        let pages = ChatMessagePages.split(text)
        XCTAssertTrue(pages.allSatisfy { $0.utf8.count <= ChatMessagePages.pageBytes })
        assertExact(pages.joined(), text)
        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
    }

    func testMixedLegacyAndMultipartPagingSurvivesLaterTornReply() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let metadata = NativeChatFolderMetadata(ownerID: fixture.owner, createdAtMilliseconds: 1_000)
        let legacy = NativeChatFolderTransaction(messages: [try .init(id: UUID(), role: .user,
            content: "Earlier legacy row", createdAtMilliseconds: 1_000)], updatedAtMilliseconds: 1_000)
        let large = try largeRecord()
        let initial = try await fixture.store().create(metadata: metadata, initialRecords: [legacy, large])
        let metaURL = fixture.chat(metadata.id).appendingPathComponent("meta.json")
        let logURL = fixture.chat(metadata.id).appendingPathComponent("messages.jsonl")
        let oldMetadata = try Data(contentsOf: metaURL), oldLog = try Data(contentsOf: logURL)
        let next = try largeRecord()
        _ = try await fixture.store().append(threadID: metadata.id, transaction: next,
            expectedRevision: initial.metadata.revision)
        let complete = try Data(contentsOf: logURL)
        try oldMetadata.write(to: metaURL)
        try Data(complete.dropLast()).write(to: logURL)
        let reopened = fixture.store()
        let recovered = try await reopened.metadata(threadID: metadata.id)
        XCTAssertEqual(recovered, initial.metadata)
        XCTAssertEqual(try Data(contentsOf: logURL), oldLog)
        let newest = try await reopened.page(threadID: metadata.id, limit: 1)
        XCTAssertEqual(newest.records.map(\.id), [large.id])
        assertExact(newest.records.first?.messages.first?.content, large.messages[0].content)
        let older = try await reopened.page(threadID: metadata.id, before: XCTUnwrap(newest.nextBefore), limit: 1)
        XCTAssertEqual(older.records, [legacy])
        XCTAssertNil(older.nextBefore)
    }

    func testMalformedMultipartCommitAndPartBindingsAreRefused() async throws {
        let fixture = try Fixture(); defer { fixture.cleanup() }
        let metadata = NativeChatFolderMetadata(ownerID: fixture.owner, createdAtMilliseconds: 1_000)
        _ = try await fixture.store().create(metadata: metadata, initialRecords: [largeRecord()])
        let logURL = fixture.chat(metadata.id).appendingPathComponent("messages.jsonl")
        let original = try Data(contentsOf: logURL)
        let rows = original.split(separator: 10).map { Data($0) }
        for mutation in ["partCount", "partsBytes", "commitID", "partIndex", "partID"] {
            var changed = rows
            let index = mutation.hasPrefix("partI") ? 0 : rows.count - 1
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: changed[index]) as? [String: Any])
            switch mutation {
            case "partCount": object["partCount"] = (object["partCount"] as! Int) + 1
            case "partsBytes": object["partsBytes"] = (object["partsBytes"] as! NSNumber).int64Value - 1
            case "partIndex": object["index"] = 1
            default: object["id"] = UUID().uuidString
            }
            changed[index] = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
            var malformed = Data()
            for row in changed { malformed.append(row); malformed.append(10) }
            XCTAssertEqual(malformed.count, original.count, "Mutation must exercise binding, not length: \(mutation)")
            try malformed.write(to: logURL)
            do { _ = try await fixture.store().page(threadID: metadata.id); XCTFail("Accepted \(mutation)") }
            catch { XCTAssertEqual(error as? NativeChatLibraryError, .corrupt, mutation) }
            XCTAssertEqual(try Data(contentsOf: logURL), malformed)
        }
    }

    @MainActor
    func testMountedFiveMiBReplyHasScrollableBoundedPage() async throws {
        let line = "Synthetic reply line for native scrolling evidence.\n"
        let bytes = 5 * 1_024 * 1_024
        let text = String(repeating: line, count: bytes / line.utf8.count)
            + String(repeating: "x", count: bytes % line.utf8.count)
        let host = NSHostingView(rootView: ScrollView {
            ChatMessageContentView(source: text, isStreaming: false)
                .frame(maxWidth: .infinity, alignment: .leading).padding()
        })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 360),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.orderOut(nil) }
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        var candidate: NSScrollView?
        repeat {
            host.layoutSubtreeIfNeeded()
            candidate = descendants(host).compactMap { $0 as? NSScrollView }.first {
                ($0.documentView?.frame.height ?? 0) > $0.contentView.bounds.height + 1
            }
            if candidate == nil { try await Task.sleep(for: .milliseconds(30)) }
        } while candidate == nil && ContinuousClock.now < deadline
        let scroll = try XCTUnwrap(candidate, "Mounted completed reply page must have real scroll geometry")
        let document = try XCTUnwrap(scroll.documentView)
        let distance = min(300, document.frame.height - scroll.contentView.bounds.height)
        XCTAssertGreaterThan(distance, 0)
        let start = ContinuousClock.now
        scroll.contentView.scroll(to: NSPoint(x: 0, y: distance))
        scroll.reflectScrolledClipView(scroll.contentView)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertGreaterThan(scroll.contentView.bounds.origin.y, 0)
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
    }

}
