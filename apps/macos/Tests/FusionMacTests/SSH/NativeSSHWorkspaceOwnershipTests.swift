import FusionCore
import XCTest
@testable import FusionMac

@MainActor
final class NativeSSHWorkspaceOwnershipTests: XCTestCase {
    func testNativeWindowCloseRetainsPendingSSHCheckUntilSettlement() async throws {
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        workspace.add(.terminal)
        let pane = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .terminal }?.id)
        var settle: CheckedContinuation<Void, Never>?
        var cancelled = false
        let task = try XCTUnwrap(workspace.beginSSHCheck(paneID: pane) {
            await withCheckedContinuation { settle = $0 }
            cancelled = Task.isCancelled
        })
        for _ in 0..<100 where settle == nil { await Task.yield() }
        let finish = try XCTUnwrap(settle)
        defer { if settle != nil { finish.resume() } }

        _ = workspace.finishNativeClose()
        let settledBeforeChild = await workspace.finishClosedWindowCleanup()
        XCTAssertFalse(settledBeforeChild)
        XCTAssertNil(workspace.beginSSHCheck(paneID: pane) { XCTFail("A closed window cannot start SSH") })

        settle = nil
        finish.resume()
        await task.value
        XCTAssertTrue(cancelled)
        let settledAfterChild = await workspace.finishClosedWindowCleanup()
        XCTAssertTrue(settledAfterChild)
    }

    func testPendingSSHCheckBlocksPaneCloseAndQuitUntilSettlement() async throws {
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        workspace.add(.terminal)
        let pane = try XCTUnwrap(workspace.layout.panes.first { $0.kind == .terminal }?.id)
        var settle: CheckedContinuation<Void, Never>?
        var cancelled = false
        let task = try XCTUnwrap(workspace.beginSSHCheck(paneID: pane) {
            await withCheckedContinuation { settle = $0 }
            cancelled = Task.isCancelled
        })
        for _ in 0..<100 where settle == nil { await Task.yield() }
        let finish = try XCTUnwrap(settle)
        defer { if settle != nil { finish.resume() } }

        workspace.requestClose(pane)
        XCTAssertTrue(workspace.layout.panes.contains { $0.id == pane })
        XCTAssertNil(workspace.prepareForNativeQuit())
        XCTAssertTrue(workspace.nativeQuitRefusalReason?.contains("SSH connection check") == true)
        XCTAssertNil(workspace.beginSSHCheck(paneID: pane) { XCTFail("A second check must wait") })

        settle = nil
        finish.resume()
        await task.value
        XCTAssertTrue(cancelled)
        workspace.requestClose(pane)
        XCTAssertFalse(workspace.layout.panes.contains { $0.id == pane })
    }
}
