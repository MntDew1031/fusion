import AppKit
import ApplicationServices
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

/// Uses the existing production view and disposable folder-library seam.
/// No proposed summary API is needed to compile the pre-change failure.
@MainActor final class Native74CRunLedgerTotalsTests: XCTestCase {
    func testPerThreadLedgerShowsMessageToolCompletedWaitingTotals() async throws {
        let captureRoot = try ProcessInfo.processInfo.environment["FUSION_74C_LEDGER_CAPTURES"].map { path in
            try XCTUnwrap(DisposableTestRoot.isCapturePath(path, prefix: "fusion-74c-ledger-")
                ? URL(fileURLWithPath: path, isDirectory: true) : nil,
                "Use a fresh physical fusion-74c-ledger-UUID directory for 0.1 captures")
        }
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())
        let selected = try ReviewContextFixture.thread(disposition: nil,
            outcome: .init(status: .completed, observedAtMilliseconds: 2))
        let other = try ReviewContextFixture.thread(disposition: nil,
            outcome: .init(status: .completed, observedAtMilliseconds: 2))
        let owner = LocalProfileID()
        // The legacy memory-store schema intentionally refuses tool history.
        // Seed the same folder records that production executionHistory pages.
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("Fusion74CLedger-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.trashItem(at: root, resultingItemURL: nil) }
        let disk = NativeChatFolderStore(rootURL: root, ownerID: owner)
        for thread in [selected, other] {
            var metadata = NativeChatFolderMetadata(ownerID: owner, thread: thread)
            metadata.revision -= 1
            _ = try await disk.create(metadata: metadata, initialRecords: [
                .init(messages: thread.messages, executions: thread.executions,
                    toolRecords: thread.toolHistory?.records ?? [],
                    updatedAtMilliseconds: thread.updatedAtMilliseconds)
            ])
        }
        let storage = NativeChatFolderThreadStorage(rootURL: root, owner: owner)
        let library = NativeChatLibraryService(ownerID: owner,
            profile: Ledger74CProfile(owner), storage: storage)
        await library.load()
        let rows = try await library.executionHistory()
        XCTAssertEqual(rows.count, 2, "The fixture includes another chat to expose unscoped totals")
        let suite = "Fusion74CLedger-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for appearance: NSAppearance.Name in [.aqua, .darkAqua] {
            let view = NativeAgentRunHistoryView(library: library, threadID: selected.id, defaults: defaults)
                .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light)
                .environment(\.appearsActive, true)
            let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 1000, height: 700),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            window.title = "Fusion ledger totals 74C \(UUID().uuidString)"
            let host = NSHostingView(rootView: view)
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil); window.close() }

            let deadline = ContinuousClock.now + .seconds(5)
            var text = ""
            repeat {
                host.layoutSubtreeIfNeeded()
                _ = window.accessibilityChildren()
                text = try sidebarCleanupMatchingAX(windowTitle: window.title, label: nil).flatMap { element in
                    [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].compactMap { attribute -> String? in
                        var value: CFTypeRef?
                        _ = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
                        return value as? String
                    }
                }.joined(separator: "\n")
                if text.contains("1 saved tool receipts") { break }
                try await Task.sleep(for: .milliseconds(25))
            } while ContinuousClock.now < deadline
            XCTAssertTrue(text.contains("1 saved tool receipts"), "Wait for the actual saved row before checking totals")
            for expected in ["2 messages", "1 tool call", "1 completed", "0 waiting"] {
                XCTAssertTrue(text.contains(expected), "Per-thread Run Ledger is missing \(expected): \(text)")
            }
            if let captureRoot {
                let size = host.bounds.size
                let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
                    pixelsWide: max(1, Int(size.width * 0.1)), pixelsHigh: max(1, Int(size.height * 0.1)),
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                bitmap.size = size
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let theme = appearance == .darkAqua ? "dark" : "light"
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: captureRoot.appendingPathComponent("ledger-\(theme)-0.1.png"), options: .withoutOverwriting)
            }
        }
    }
}

private actor Ledger74CProfile: NativeDeviceProfileProviding {
    let owner: LocalProfileID
    var sequence: UInt64 = 0
    init(_ owner: LocalProfileID) { self.owner = owner }
    func bootstrap() -> LocalProfileID { owner }
    func mintChatMutationID(for ownerID: LocalProfileID) throws -> NativeChatMutationID {
        guard ownerID == owner else { throw NativeDeviceProfileError.ownerConflict }
        sequence += 1
        return try NativeChatMutationID(sequence: sequence)
    }
}
