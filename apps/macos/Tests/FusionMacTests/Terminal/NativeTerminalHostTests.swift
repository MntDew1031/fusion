import AppKit
import FusionCore
import SwiftTerm
import XCTest
@testable import FusionMac

@MainActor
final class NativeTerminalHostTests: XCTestCase {
    func testFindTargetsOnlyTheVisibleOwnedHostAndWorksAfterExit() async throws {
        try await fixture { binding, _, window, container in
            let host = self.mount(in: container)
            XCTAssertFalse(binding.canShowFind)
            XCTAssertTrue(host.bind(binding, visible: true, admitsInput: { true }))
            XCTAssertTrue(binding.showFind())
            @MainActor func hasSearchField(_ view: NSView) -> Bool {
                (view is NSSearchField && !view.isHiddenOrHasHiddenAncestor) || view.subviews.contains(where: hasSearchField)
            }
            XCTAssertTrue(hasSearchField(binding.hostView), "Use the actual native find interface")
            host.isHidden = true
            XCTAssertFalse(binding.canShowFind)
            XCTAssertFalse(binding.showFind())
            host.isHidden = false
            binding.hostView.removeFromSuperview()
            XCTAssertFalse(binding.showFind(), "A retained claim does not authorize a detached renderer")
            let foreign = NSView(frame: container.bounds)
            container.addSubview(foreign)
            foreign.addSubview(binding.hostView)
            XCTAssertFalse(binding.showFind(), "A renderer in another parent is not this mount's responder")
            XCTAssertTrue(host.bind(binding, visible: true, admitsInput: { true }))
            XCTAssertTrue(binding.showFind())
            foreign.removeFromSuperview()
            let composing = NSTextView(frame: container.bounds)
            container.addSubview(composing)
            XCTAssertTrue(window.makeFirstResponder(composing))
            composing.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: self.replacement)
            XCTAssertFalse(binding.showFind(), "Find must not interrupt another native field's composition")
            composing.unmarkText()
            composing.removeFromSuperview()
            XCTAssertTrue(binding.showFind())
            try await binding.session.stop(identity: binding.identity)
            try await self.until { binding.state == .exited }
            XCTAssertTrue(binding.showFind(), "Stopped scrollback remains searchable")
            host.unbind()
            XCTAssertFalse(binding.showFind())
        }
    }

    private enum Failure: Error { case missingHelper, timeout }
    private let replacement = NSRange(location: NSNotFound, length: 0)

    private func until(_ condition: () async -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        while ProcessInfo.processInfo.systemUptime < deadline {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        throw Failure.timeout
    }
    private func type(_ text: String, into binding: NativeTerminalRendererBinding) {
        (binding.hostView as! TerminalView).insertText(text, replacementRange: replacement)
    }
    private func fixture(_ body: (NativeTerminalRendererBinding, URL, NSWindow, NSView) async throws -> Void) async throws {
        _ = NSApplication.shared
        let helper = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/debug/FusionTerminalBootstrap")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw Failure.missingHelper }
        let root = URL(fileURLWithPath: "/private/tmp/FusionTerminalHost-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let session = try await NativeTerminalSession.launch(helper: helper, directory: root, identity: .init())
        let binding = NativeTerminalRendererBinding(session: session)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        window.contentView = container // Headless: never order the test window on screen.
        do {
            try await until { binding.state == .running }
            try await body(binding, root, window, container)
        } catch {
            (binding.hostView as! TerminalView).unmarkText()
            try? await session.stop(identity: session.identity)
            try? await until { await session.snapshot().state == .exited }
            _ = await binding.disposeIfExited()
            window.close()
            throw error
        }
        (binding.hostView as! TerminalView).unmarkText()
        try await session.stop(identity: session.identity)
        try await until { await session.snapshot().state == .exited }
        let disposed = await binding.disposeIfExited()
        XCTAssertTrue(disposed)
        window.close()
    }
    private func mount(in container: NSView) -> NativeTerminalMountView {
        let host = NativeTerminalMountView(frame: container.bounds)
        container.addSubview(host)
        return host
    }

    func testRetainedViewSurvivesRemountAndStaleHostCannotReclaimOrDetachIt() async throws {
        try await fixture { binding, _, _, container in
            let originalView = binding.hostView, pid = binding.session.originalPID
            let first = self.mount(in: container), second = self.mount(in: container)
            XCTAssertTrue(first.bind(binding, visible: true, admitsInput: { true }))
            XCTAssertTrue(second.bind(binding, visible: true, admitsInput: { true }))
            XCTAssertFalse(first.bind(binding, visible: false, admitsInput: { false }))
            first.unbind()
            XCTAssertTrue(binding.hostView === originalView)
            XCTAssertTrue(binding.hostView.superview === second)
            XCTAssertTrue(binding.ownsHost(attachmentID: second.attachmentID))
            XCTAssertTrue(binding.renderer.isVisible)
            XCTAssertEqual(binding.session.originalPID, pid)
            second.unbind()
            XCTAssertFalse(binding.isDisposed)
            let status = await binding.session.snapshot()
            XCTAssertEqual(status.state, .running)
        }
    }

    func testLiveAdmissionRejectsInputBeforeViewUpdateAndHiddenShellStillAnswersQuery() async throws {
        try await fixture { binding, root, _, container in
            let host = self.mount(in: container)
            var visible = true
            XCTAssertTrue(host.bind(binding, visible: true, admitsInput: { visible }))
            self.type("printf 'café 🌱' > accepted\n", into: binding)
            try await self.until { (try? Data(contentsOf: root.appendingPathComponent("accepted"))) == Data("café 🌱".utf8) }
            visible = false // No representable update yet: predicate must be live.
            self.type("printf bad > rejected\n", into: binding)
            XCTAssertEqual(binding.pendingInputBytes, 0)
            XCTAssertTrue(host.bind(binding, visible: false, admitsInput: { visible }))
            let command = "stty -icanon min 1 time 20 -echo; printf '\\033[6n'; answer=''; for n in {1..32}; do read -r -k 1 ch || break; answer+=\"$ch\"; [[ $ch == R ]] && break; done; printf '%s' \"$answer\" > query-reply; stty icanon\n"
            try await binding.session.write(Data(command.utf8), identity: binding.identity)
            try await self.until { FileManager.default.fileExists(atPath: root.appendingPathComponent("query-reply").path) }
            let reply = try Data(contentsOf: root.appendingPathComponent("query-reply"))
            XCTAssertTrue(reply.starts(with: [0x1b, 0x5b])); XCTAssertEqual(reply.last, 0x52)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("rejected").path))
            visible = true
            XCTAssertTrue(host.bind(binding, visible: true, admitsInput: { visible }))
            self.type("printf resumed > resumed\n", into: binding)
            try await self.until { (try? String(contentsOf: root.appendingPathComponent("resumed"), encoding: .utf8)) == "resumed" }
        }
    }

    func testFocusRequestChecksCurrentUUIDAndVisibilityAtDeliveryThenReportsActualFocus() async throws {
        try await fixture { binding, _, window, container in
            let host = self.mount(in: container), other = NSTextView(frame: .zero)
            container.addSubview(other); XCTAssertTrue(window.makeFirstResponder(other))
            var current = UUID(), visible = true, focused = 0
            let stale = current
            XCTAssertTrue(host.bind(binding, visible: true, focusRequestID: stale, admitsInput: { visible },
                isFocusRequestCurrent: { $0 == current }, onFocus: { focused += 1 }))
            current = UUID(); visible = false // Revoke both before queued focus executes.
            await Task.yield()
            XCTAssertTrue(window.firstResponder === other); XCTAssertEqual(focused, 0)
            XCTAssertFalse(binding.hostView.becomeFirstResponder())
            visible = true
            XCTAssertTrue(host.bind(binding, visible: true, focusRequestID: current, admitsInput: { visible },
                isFocusRequestCurrent: { $0 == current }, onFocus: { focused += 1 }))
            try await self.until { window.firstResponder === binding.hostView }
            XCTAssertEqual(focused, 1)
            host.resumePendingFocusAfterReveal()
            await Task.yield()
            XCTAssertEqual(focused, 1, "Same request must not be applied twice")
        }
    }

    func testMarkedTextRefusesHideAndHostTransferWithoutStoppingSession() async throws {
        try await fixture { binding, _, _, container in
            let first = self.mount(in: container), second = self.mount(in: container)
            XCTAssertTrue(first.bind(binding, visible: true, admitsInput: { true }))
            let view = binding.hostView as! TerminalView
            view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0), replacementRange: self.replacement)
            XCTAssertTrue(binding.hasMarkedText)
            XCTAssertFalse(first.bind(binding, visible: false, admitsInput: { true }))
            XCTAssertFalse(second.bind(binding, visible: true, admitsInput: { true }))
            first.unbind()
            XCTAssertTrue(binding.ownsHost(attachmentID: first.attachmentID))
            XCTAssertTrue(binding.hostView.superview === first)
            XCTAssertTrue(binding.renderer.isVisible)
            let snapshot = await binding.session.snapshot()
            XCTAssertEqual(snapshot.state, .running); XCTAssertFalse(snapshot.inputFrozen)
            view.unmarkText()
            XCTAssertTrue(second.bind(binding, visible: true, admitsInput: { true }))
        }
    }

    func testStoppedOutputCanReceiveFocusButCannotSendNewInput() async throws {
        try await fixture { binding, _, window, container in
            let host = self.mount(in: container)
            XCTAssertTrue(host.bind(binding, visible: true, admitsInput: { true }))
            try await binding.session.stop(identity: binding.identity)
            try await self.until { binding.state == .exited }
            XCTAssertTrue(window.makeFirstResponder(binding.hostView))
            self.type("should never run\n", into: binding)
            XCTAssertEqual(binding.pendingInputBytes, 0)
            XCTAssertFalse(binding.isDisposed)
        }
    }

    func testAccessibilityFollowsCurrentMountAndClosesWithoutStaleExposure() async throws {
        try await fixture { binding, _, _, container in
            let first = self.mount(in: container), second = self.mount(in: container)
            XCTAssertTrue(first.bind(binding, visible: true, admitsInput: { true }))
            self.type("printf 'ACCESSIBLE_CURRENT_SESSION\\n'\n", into: binding)
            try await self.until {
                (binding.hostView.accessibilityValue() as? String)?.contains("ACCESSIBLE_CURRENT_SESSION") == true
            }
            XCTAssertTrue(binding.hostView.isAccessibilityElement())
            XCTAssertEqual(binding.hostView.accessibilityRole(), .textArea)
            XCTAssertEqual(binding.hostView.accessibilityLabel(), "Terminal")

            XCTAssertTrue(second.bind(binding, visible: true, admitsInput: { true }))
            first.unbind()
            XCTAssertTrue(binding.hostView.isAccessibilityElement(),
                          "A stale dismantle must not revoke the replacement mount")
            XCTAssertTrue((binding.hostView.accessibilityValue() as? String)?.contains("ACCESSIBLE_CURRENT_SESSION") == true)

            second.unbind()
            XCTAssertFalse(binding.hostView.isAccessibilityElement())
            XCTAssertNil(binding.hostView.accessibilityValue())
        }
    }
}
