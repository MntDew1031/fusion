import AppKit
import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeLinkedLibraryNoticeTests: XCTestCase {
    func testThePairingTextNamesTheSharedProjects() {
        let start = "This device will see chats that are not in a project"
        let end = ". You can change shared projects later by right-clicking them."
        for (projects, middle) in [
            (nil, ", and your shared projects"),
            (["fusion"], ", and this shared project: fusion"),
            (["fusion", "website"], ", and these shared projects: fusion and website"),
            (["fusion", "website", "notes"], ", and these shared projects: fusion, website, and notes"),
            (["fusion", "website", "a", "b", "c"], ", and these shared projects: fusion, website, and 3 more"),
        ] as [([String]?, String)] {
            XCTAssertEqual(NativeLinkedLibraryText.pairing(projects: projects), start + middle + end)
        }
        XCTAssertEqual(NativeLinkedLibraryText.pairing(projects: []), start + ". No projects are shared.")
    }

    func testAViewCountsAsSeenOnlyAfterStayingInFront() async throws {
        var inFront = false, waits = 0, seen = 0
        var hideAfter: Int? = 2
        let view = NativeSeenView(isInFront: { _ in inFront }, wait: {
            waits += 1
            if waits == hideAfter { inFront = false }
            await Task.yield()
        }, action: { seen += 1 })

        view.watch()
        try await settle()
        XCTAssertEqual(waits, 0, "Nothing runs while the view is covered")

        inFront = true
        view.watch()
        try await settle()
        XCTAssertEqual(waits, 2)
        XCTAssertEqual(seen, 0, "It was covered too soon")

        hideAfter = nil
        inFront = true
        view.watch()
        view.watch()
        try await settle()
        XCTAssertEqual(waits, 6, "The time starts again")
        XCTAssertEqual(seen, 1)
        view.watch()
        try await settle()
        XCTAssertEqual(seen, 1)
    }

    func testAWindowThatIsNotInFrontCountsAsUnseen() throws {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered,
                              defer: true)
        window.isReleasedWhenClosed = false
        let view = NativeSeenView(action: { XCTFail("Nobody saw this") })
        view.frame = .init(x: 0, y: 0, width: 100, height: 40)
        window.contentView?.addSubview(view)
        XCTAssertFalse(NativeSeenView.isInFront(view))
        window.close()
    }

    func testTheExplanationIsSavedForEachProfile() throws {
        let suite = "FusionLinkedLibraryNotice-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = LocalProfileID(), second = LocalProfileID()
        NativeLinkedLibraryConsent.markExplained(to: first, defaults: defaults)
        XCTAssertTrue(NativeLinkedLibraryConsent.wasExplained(to: first, defaults: defaults))
        XCTAssertFalse(NativeLinkedLibraryConsent.wasExplained(to: second, defaults: defaults))
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(60)) }
}
