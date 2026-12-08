import AppKit
import XCTest
@testable import FusionMac

@MainActor final class NativeMemoryGalaxyWindowTests: XCTestCase {
    func testOnlyExactWindowCloseRetiresSynchronouslyWithoutReplacingItsDelegate() {
        let first = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 300),
                             styleMask: [.titled], backing: .buffered, defer: false)
        let second = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        first.isReleasedWhenClosed = false; second.isReleasedWhenClosed = false
        defer { first.close(); second.close() }
        let delegate = WindowDelegate()
        first.delegate = delegate
        var retirements = 0
        let observer = NativeMemoryGalaxyWindowObserver.ObserverView { retirements += 1 }
        first.contentView = observer
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: second)
        XCTAssertEqual(retirements, 0)
        XCTAssertTrue(first.delegate === delegate)
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: first)
        XCTAssertEqual(retirements, 1, "Revocation must precede asynchronous cleanup.")
        XCTAssertTrue(first.delegate === delegate)
        observer.detach()
        XCTAssertEqual(retirements, 1)
    }

    func testDismantleRetiresAnUnattachedSelectionAndIsIdempotent() {
        var retirements = 0
        let observer = NativeMemoryGalaxyWindowObserver.ObserverView { retirements += 1 }
        observer.detach()
        observer.detach()
        XCTAssertEqual(retirements, 1)
    }

    private final class WindowDelegate: NSObject, NSWindowDelegate {}
}
