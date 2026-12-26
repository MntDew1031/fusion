import AppKit
import ApplicationServices
import Darwin
import SwiftUI
import XCTest
@testable import FusionMac

/// Native hosted controls with synthetic data only; installed vault acceptance is separate.
@MainActor final class NativeMemoryGalaxyControlsLayoutTests: XCTestCase {
    private static var didFinishLaunching = false
    private let fixtureWindowTitle = "Galaxy 264 controls — synthetic fixture"
    private var previousActivationPolicy: NSApplication.ActivationPolicy?

    override func setUp() {
        super.setUp()
        guard isHostedAppKitEvidenceChild(self) else { return }
        _ = NSApplication.shared
        previousActivationPolicy = NSApp.activationPolicy()
        let regular = previousActivationPolicy == .regular || NSApp.setActivationPolicy(.regular)
        XCTAssertTrue(regular, "Hosted Galaxy controls require a regular test application policy")
        if regular && !Self.didFinishLaunching {
            NSApp.finishLaunching()
            Self.didFinishLaunching = true
        }
        if regular { NSApp.activate(ignoringOtherApps: true) }
        print("GALAXY264-ACTIVATION original=\(previousActivationPolicy?.rawValue ?? -1) effective=\(NSApp.activationPolicy().rawValue) active=\(NSApp.isActive)")
    }

    override func tearDown() {
        if let previousActivationPolicy, previousActivationPolicy != NSApp.activationPolicy() {
            XCTAssertTrue(NSApp.setActivationPolicy(previousActivationPolicy))
        }
        previousActivationPolicy = nil
        super.tearDown()
    }

    func testChildReceiptRequiresOneExactCompletedPassingCase() {
        let selector = "Example.Controls/testVisibleSheet"
        XCTAssertTrue(hostedAppKitChildSelectorMatches(selector, testClass: "Example.Controls",
            testName: "-[Controls testVisibleSheet]"))
        XCTAssertFalse(hostedAppKitChildSelectorMatches(selector, testClass: "Other.Controls",
            testName: "-[Controls testVisibleSheet]"))
        XCTAssertFalse(hostedAppKitChildSelectorMatches(selector, testClass: "Example.Controls",
            testName: "-[Controls testForeign]"))
        XCTAssertFalse(hostedAppKitChildSelectorMatches(selector + "/extra", testClass: "Example.Controls",
            testName: "-[Controls testVisibleSheet]"))
        let valid = Data("passed\tExample.Controls\t-[Controls testVisibleSheet]\n".utf8)
        XCTAssertTrue(hostedAppKitChildPassed(status: 0, receipt: valid, selector: selector))
        XCTAssertFalse(hostedAppKitChildPassed(status: 1, receipt: valid, selector: selector))
        XCTAssertFalse(hostedAppKitChildPassed(status: 0, receipt: nil, selector: selector))
        for receipt in ["", "passed", "passed\tExample.Controls\t-[Controls testVisibleSheet]",
                        "passed\tExample.Controls\t-[Controls testForeign]\n",
                        "passed\tOther.Controls\t-[Controls testVisibleSheet]\n",
                        "failed\tExample.Controls\t-[Controls testVisibleSheet]\n",
                        "skipped\tExample.Controls\t-[Controls testVisibleSheet]\n",
                        "passed\tExample.Controls\t-[Controls testVisibleSheet]\n" +
                            "passed\tExample.Controls\t-[Controls testVisibleSheet]\n"] {
            XCTAssertFalse(hostedAppKitChildPassed(status: 0, receipt: Data(receipt.utf8), selector: selector), receipt)
        }
    }

    func testChildReceiptIsIndependentOfNoisyDiagnosticOutput() {
        let selector = "Example.Controls/testVisibleSheet"
        print("GALAXY322-SCALE diagnostic output can share a line with XCTest output")
        let receipt = Data("passed\tExample.Controls\t-[Controls testVisibleSheet]\n".utf8)
        XCTAssertTrue(hostedAppKitChildPassed(status: 0, receipt: receipt, selector: selector))
    }

    func testEnvironmentSkipRequiresDisabledAXAndIndependentTrustFailure() {
        XCTAssertTrue(hostedAppKitAXEnvironmentIsUnavailable(status: .apiDisabled, trusted: false))
        XCTAssertFalse(hostedAppKitAXEnvironmentIsUnavailable(status: .apiDisabled, trusted: true))
        for status: AXError in [.success, .cannotComplete, .invalidUIElement, .attributeUnsupported,
                               .noValue, .failure, .notImplemented] {
            XCTAssertFalse(hostedAppKitAXEnvironmentIsUnavailable(status: status, trusted: false))
            XCTAssertFalse(hostedAppKitAXEnvironmentIsUnavailable(status: status, trusted: true))
        }
    }

    func testEnvironmentSkipReceiptRequiresOneExactConfirmedSkippedCaseAndCleanExit() {
        let selector = "Example.Controls/testVisibleSheet"
        let valid = Data("skipped-ax-api-disabled-untrusted\tExample.Controls\t-[Controls testVisibleSheet]\n".utf8)
        XCTAssertNotNil(hostedAppKitChildEnvironmentSkipReason(status: 0, receipt: valid, selector: selector))
        XCTAssertFalse(hostedAppKitChildPassed(status: 0, receipt: valid, selector: selector),
                       "An unavailable environment is never passing UI evidence")
        for status: Int32 in [1, 256, 9] {
            XCTAssertNil(hostedAppKitChildEnvironmentSkipReason(status: status, receipt: valid, selector: selector))
        }
        XCTAssertNil(hostedAppKitChildEnvironmentSkipReason(status: 0, receipt: nil, selector: selector))
        for receipt in ["", "skipped", "skipped\tExample.Controls\t-[Controls testVisibleSheet]\n",
                        "skipped-ax-api-disabled-untrusted\tExample.Controls\t-[Controls testForeign]\n",
                        "skipped-ax-api-disabled-untrusted\tOther.Controls\t-[Controls testVisibleSheet]\n",
                        "failed\tExample.Controls\t-[Controls testVisibleSheet]\n",
                        "passed\tExample.Controls\t-[Controls testVisibleSheet]\n",
                        String(decoding: valid.dropLast(), as: UTF8.self),
                        String(decoding: valid + valid, as: UTF8.self)] {
            XCTAssertNil(hostedAppKitChildEnvironmentSkipReason(status: 0, receipt: Data(receipt.utf8),
                                                                selector: selector), receipt)
        }
        for invalidSelector in ["", "Example.Controls", selector + "/extra", "/testVisibleSheet"] {
            XCTAssertNil(hostedAppKitChildEnvironmentSkipReason(status: 0, receipt: valid, selector: invalidSelector))
        }
    }

    func testEnvironmentSkipNeverMasksAnAlreadyFailedCaseOrAnUnconfirmedSkip() {
        for skipped in [false, true] {
            for confirmed in [false, true] {
                XCTAssertEqual(hostedAppKitChildReceiptOutcome(succeeded: false, skipped: skipped,
                    confirmedAXUnavailable: confirmed), "failed")
            }
        }
        XCTAssertEqual(hostedAppKitChildReceiptOutcome(succeeded: true, skipped: true,
            confirmedAXUnavailable: false), "failed")
        XCTAssertEqual(hostedAppKitChildReceiptOutcome(succeeded: true, skipped: false,
            confirmedAXUnavailable: true), "passed")
    }

    func testConfirmedAXUnavailableChildSkipPropagatesInsteadOfPassing() async throws {
        if isHostedAppKitEvidenceChild(self) {
            _ = try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function)
            // Synthetic status/trust injection exercises the receipt transport;
            // this is not a live AX availability or UI acceptance check.
            try hostedAppKitSkipIfAXUnavailable(.apiDisabled, test: self,
                operation: "synthetic skip transport regression", isTrusted: { false })
            XCTFail("Confirmed unavailable AX must throw a skip")
            return
        }
        do {
            _ = try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function)
            XCTFail("A skipped child must not become a passing child result")
        } catch is XCTSkip {
            // The parent test passes only after observing the distinct skip.
        }
    }

    func testFullLegendPreservesCappedDefaultColorsAndByteDistinctFolderKeys() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let (store, result) = try await fixture()
        let layout = try XCTUnwrap(store.layout3DCache?.layout)
        let capped = NativeMemoryGalaxy3DGeometry.legend(layout: layout, nodes: result.nodes, mode: .cluster, depth: 1)
        let all = NativeMemoryGalaxy3DGeometry.legend(layout: layout, nodes: result.nodes, mode: .cluster, depth: 1, all: true)
        XCTAssertEqual(capped.count, 12)
        XCTAssertEqual(all.count, 40)
        XCTAssertEqual(capped.map(\.id), Array(all.prefix(12).map(\.id)))
        for (rank, group) in layout.communities.groups.enumerated() {
            XCTAssertEqual(all[rank].id, group.id)
            let node = try XCTUnwrap(result.nodes.first { layout.communities.membership[$0.byteID] == group.id })
            XCTAssertEqual(all[rank].color, NativeMemoryGalaxy3DGeometry.color(for: node, layout: layout,
                mode: .cluster, depth: 1))
        }
        let folders = NativeMemoryGalaxy3DGeometry.legend(layout: layout, nodes: result.nodes, mode: .folder, depth: 1, all: true)
        XCTAssertEqual(folders.count, 40)
        let composed = try XCTUnwrap(folders.first { $0.id == Data("Café".utf8) })
        let decomposed = try XCTUnwrap(folders.first { $0.id == Data("Cafe\u{301}".utf8) })
        XCTAssertNotEqual(composed.id, decomposed.id)
        XCTAssertEqual(composed.id, Data("Café".utf8))
        XCTAssertEqual(decomposed.id, Data("Cafe\u{301}".utf8))
        XCTAssertEqual(NativeMemoryGalaxy3DGeometry.legend(layout: layout, nodes: result.nodes,
            mode: .folder, depth: 2, all: true).count, 40)
    }

    func testLegendFitsAllocatedPaneAndAllGroupsAreReachableWithoutHorizontalScrolling() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let (store, result) = try await fixture()
        let layout = try XCTUnwrap(store.layout3DCache?.layout)
        let host = NSHostingView(rootView: NativeMemoryGalaxy3DView(store: store))
        let window = makeWindow(host, width: 800, height: 540)
        defer { window.orderOut(nil); window.close() }
        try await activate(window)
        try await settle(host)

        for width in [800, 519, 301, 220, 600] {
            window.setContentSize(.init(width: width, height: 540))
            try await settle(host)
            let scroll = try XCTUnwrap(descendants(host).compactMap { $0 as? NSScrollView }.first)
            let document = try XCTUnwrap(scroll.documentView)
            XCTAssertLessThanOrEqual(document.frame.width, scroll.contentView.bounds.width + 1,
                                     "Legend content must fit its allocated pane, not hide overflow")
            XCTAssertFalse(scroll.hasHorizontalScroller)
            let foundExpansion = try named("Show all 40 groups")
            let expansion = try XCTUnwrap(foundExpansion)
            let frame = try accessibilityFrame(expansion)
            let viewport = window.convertToScreen(host.convert(host.bounds, to: nil))
            XCTAssertGreaterThanOrEqual(frame.minX, viewport.minX - 1)
            XCTAssertLessThanOrEqual(frame.maxX, viewport.maxX + 1)
        }
        let foundExpand = try named("Show all 40 groups")
        let expand = try XCTUnwrap(foundExpand)
        XCTAssertEqual(expand.role, "AXButton")
        XCTAssertTrue(expand.enabled)
        let expandedByAX = try press("Show all 40 groups")
        XCTAssertTrue(expandedByAX)
        try await settle(host)
        let scroll = try XCTUnwrap(descendants(host).compactMap { $0 as? NSScrollView }.first)
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertLessThanOrEqual(document.frame.width, scroll.contentView.bounds.width + 1)
        XCTAssertGreaterThan(document.bounds.height, scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: .init(x: 0, y: document.isFlipped ? max(0, document.bounds.height - scroll.contentView.bounds.height) : 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle(host)
        let last = try XCTUnwrap(layout.communities.groups.last)
        let foundLast = try named("\(last.name) (\(last.count))")
        let lastItem = try XCTUnwrap(foundLast)
        let clip = window.convertToScreen(scroll.contentView.convert(scroll.contentView.bounds, to: nil))
        let lastFrame = try accessibilityFrame(lastItem)
        XCTAssertTrue(clip.intersects(lastFrame), "The final group must be reachable by vertical scrolling")
        let collapse = try named("Show fewer groups")
        XCTAssertNotNil(collapse)
        XCTAssertNil(store.selectedID)
        XCTAssertEqual(store.layout3DCache?.snapshotID, result.snapshotId)
        XCTAssertEqual(store.layout3DCache?.layout.positions, layout.positions)

        window.setContentSize(.init(width: 300, height: 180))
        try await settle(host)
        XCTAssertLessThanOrEqual(scroll.frame.height, host.bounds.height * 0.5)
        let scene = try XCTUnwrap(descendants(host).compactMap { $0 as? NativeMemoryGalaxy3DSceneKitView }.first)
        XCTAssertGreaterThan(scene.frame.height, 30)
        store.colorMode = .none
        try await settle(host)
        XCTAssertTrue(descendants(host).compactMap { $0 as? NSScrollView }.isEmpty,
                      "Color None must not retain empty legend chrome")
    }

    func testInspectorCloseControlExistsOnlyWithSelectionAndActuallyDismisses() async throws {
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        let (store, result) = try await fixture()
        store.displayMode = .list
        let noteID = try XCTUnwrap(result.nodes.first { $0.kind == .note }?.id)
        let host = NSHostingView(rootView: NativeMemoryGalaxyView(store: store, chooseVault: {}, refresh: {}, clear: {}))
        let window = makeWindow(host, width: 1000, height: 620)
        defer { window.orderOut(nil); window.close() }
        try await activate(window)
        for width in [1000, 851, 849, 521, 519] {
            window.setContentSize(.init(width: width, height: 620))
            try await settle(host)
            let next = try named("Next node")
            _ = try XCTUnwrap(next, "The navigation controls must be exposed before testing absence")
            let absentClose = try named("Close inspector")
            XCTAssertNil(absentClose)
            store.select(noteID)
            try await settle(host)
            let foundClose = try named("Close inspector")
            let close = try XCTUnwrap(foundClose)
            XCTAssertEqual(close.role, "AXButton")
            XCTAssertTrue(close.enabled)
            let dismissedByAX = try press("Close inspector")
            XCTAssertTrue(dismissedByAX)
            try await settle(host)
            XCTAssertNil(store.selectedNode)
            let removedClose = try named("Close inspector")
            XCTAssertNil(removedClose)
        }
        store.select(noteID)
        try await settle(host)
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        window.sendEvent(escape)
        try await settle(host)
        XCTAssertNil(store.selectedNode, "The visible inspector must retain its Escape shortcut")
        let foundNext = try named("Next node")
        let next = try XCTUnwrap(foundNext)
        XCTAssertEqual(next.role, "AXButton")
        let navigatedByAX = try press("Next node")
        XCTAssertTrue(navigatedByAX)
        try await settle(host)
        XCTAssertNotNil(store.selectedNode)
    }

    private func makeWindow<V: View>(_ host: NSHostingView<V>, width: CGFloat, height: CGFloat) -> NSWindow {
        let window = NSWindow(contentRect: .init(x: 40, y: 40, width: width, height: height),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.title = fixtureWindowTitle
        window.makeKeyAndOrderFront(nil)
        print("GALAXY264-STAGE hosted-window-created visible=\(window.isVisible)")
        return window
    }

    private func settle(_ host: NSView) async throws {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()
    }

    private func activate(_ window: NSWindow) async throws {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (!NSApp.isActive || !window.isKeyWindow), ContinuousClock.now < deadline {
            for _ in 0..<64 {
                guard let event = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default,
                    dequeue: true) else { break }
                NSApp.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        print("GALAXY264-WINDOW active=\(NSApp.isActive) key=\(window.isKeyWindow) visible=\(window.isVisible)")
        guard NSApp.isActive, window.isKeyWindow else {
            throw Galaxy264ControlsFixtureError.windowNotKey
        }
        // A key native window can precede registration in the AX application.
        // Wait for that exact window; its absence remains a fixture failure.
        let axDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        let application = AXUIElementCreateApplication(getpid())
        _ = AXUIElementSetMessagingTimeout(application, 0.25)
        var count = 0
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            _ = window.accessibilityChildren()
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &value)
            try hostedAppKitSkipIfAXUnavailable(status, test: self, operation: "initial own AXWindows")
            guard status == .success, let windows = value as? [AXUIElement] else {
                throw Galaxy264ControlsFixtureError.ax("Initial own AXWindows status \(status.rawValue)")
            }
            count = windows.count
            for candidate in windows {
                var title: CFTypeRef?
                let titleStatus = AXUIElementCopyAttributeValue(candidate, kAXTitleAttribute as CFString, &title)
                try hostedAppKitSkipIfAXUnavailable(titleStatus, test: self, operation: "initial own AXTitle")
                guard titleStatus == .success else {
                    throw Galaxy264ControlsFixtureError.ax("Initial own AXTitle status \(titleStatus.rawValue)")
                }
                if title as? String == fixtureWindowTitle { return }
            }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < axDeadline
        let diagnostic = "Synthetic window absent from own PID AXWindows after readiness deadline (count \(count)); visible=\(window.isVisible) key=\(window.isKeyWindow) active=\(NSApp.isActive) trusted=\(AXIsProcessTrusted())"
        print("GALAXY264-AX \(diagnostic)")
        throw Galaxy264ControlsFixtureError.ax(diagnostic)
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    private func named(_ name: String) throws -> Galaxy264AXNode? {
        let result = try queryAX(name, press: false)
        guard result.complete else { throw Galaxy264ControlsFixtureError.ax(result.diagnostic) }
        return result.node
    }

    private func press(_ name: String) throws -> Bool {
        let result = try queryAX(name, press: true)
        guard result.complete else { throw Galaxy264ControlsFixtureError.ax(result.diagnostic) }
        return result.pressed
    }

    private func queryAX(_ name: String, press: Bool) throws -> Galaxy264AXResult {
        let result = galaxy264QueryOwnAX(pid: getpid(), windowTitle: fixtureWindowTitle, name: name, press: press)
        print("GALAXY264-AX \(press ? "press" : "query") \(name): \(result.diagnostic)")
        if let status = result.unavailableStatus {
            try hostedAppKitSkipIfAXUnavailable(status, test: self, operation: result.diagnostic)
        }
        return result
    }

    private func accessibilityFrame(_ item: Galaxy264AXNode) throws -> NSRect {
        let frame = try XCTUnwrap(item.frame, "AX position and size must be available for \(item.name)")
        let primary = try XCTUnwrap(NSScreen.screens.first)
        return NSRect(x: CGFloat(frame.x), y: primary.frame.maxY - CGFloat(frame.y) - CGFloat(frame.height),
            width: CGFloat(frame.width), height: CGFloat(frame.height))
    }

    private func fixture() async throws -> (NativeMemoryGalaxyStore, MemoryGalaxyResultV2) {
        let folders: [MemoryGalaxyResultV2.Node] = (0..<40).map { group in
            let folder = group == 0 ? "Café" : group == 1 ? "Cafe\u{301}" : "Folder\(group)"
            return .init(id: "folder:\(folder)", kind: .folder, scope: .vault, label: folder, path: folder,
                parentId: nil, workspaceKey: nil, size: nil, updatedAt: nil, referenceCount: 0, parseState: nil)
        }
        let nodes = (0..<40).flatMap { group in
            (0..<3).map { index in
                let folder = folders[group]
                let label = "Group \(group) " + String(repeating: "LongName", count: 12) + " \(index)"
                let path = "\(folder.path)/\(label).md"
                return MemoryGalaxyResultV2.Node(id: "note:\(path)", kind: .note, scope: .vault,
                    label: label, path: path, parentId: folder.id, workspaceKey: nil, size: 1, updatedAt: 0,
                    referenceCount: 2, parseState: .parsed)
            }
        }
        let edges = (0..<40).flatMap { group in
            (0..<3).map { index in
                let source = nodes[group * 3 + index], target = nodes[group * 3 + (index + 1) % 3]
                return MemoryGalaxyResultV2.Edge(id: "reference:\(source.id):\(target.id)", source: source.id, target: target.id, kind: .reference)
            }
        }
        let hierarchy: [MemoryGalaxyResultV2.Edge] = nodes.map { node in
            .init(id: "hierarchy:\(node.parentId!):\(node.id)", source: node.parentId!, target: node.id, kind: .hierarchy)
        }
        let result = MemoryGalaxyResultV2(version: 2, snapshotId: UUID().uuidString.lowercased(), generatedAt: 0,
            status: .complete, parse: .init(eligibleDocuments: nodes.count, parsedDocuments: nodes.count,
                parsedUTF8Bytes: nodes.count, readUTF8Bytes: nodes.count,
                omitted: .init(documentLimit: 0, byteLimit: 0, fileTooLarge: 0, invalidUTF8: 0)),
            inventoryComplete: true, noteCount: nodes.count, folderCount: folders.count,
            nodes: folders + nodes, edges: hierarchy + edges, layout: .markdown)
        try result.validate()
        let store = NativeMemoryGalaxyStore(loader: Galaxy264ControlsLoader(result))
        store.beginSelection()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while store.phase == .loading && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard store.phase == .ready else {
            XCTFail("Synthetic Galaxy fixture did not become ready within five seconds")
            throw Galaxy264ControlsFixtureError.notReady
        }
        store.layout3DCache = (result.snapshotId, try NativeMemoryGalaxy3DLayout.compute(nodes: result.nodes, edges: result.edges))
        XCTAssertEqual(store.layout3DCache?.layout.communities.groups.count, 40)
        print("GALAXY264-STAGE synthetic-fixture-ready")
        return (store, result)
    }
}

private struct Galaxy264AXFrame: Sendable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

private struct Galaxy264AXNode: Sendable {
    let name: String
    let role: String
    let enabled: Bool
    let frame: Galaxy264AXFrame?
}

private struct Galaxy264AXResult: Sendable {
    let complete: Bool
    let node: Galaxy264AXNode?
    let pressed: Bool
    let diagnostic: String
    var unavailableStatus: AXError? = nil
}

// Query only this XCTest process on the main actor; AppKit may lay out views while answering AX.
@MainActor private func galaxy264QueryOwnAX(pid: pid_t, windowTitle: String, name: String, press: Bool) -> Galaxy264AXResult {
    let deadline = ProcessInfo.processInfo.systemUptime + 10
    let application = AXUIElementCreateApplication(pid)
    let timeout = AXUIElementSetMessagingTimeout(application, 0.25)
    guard timeout == .success else {
        return .init(complete: false, node: nil, pressed: false, diagnostic: "AX timeout setup \(timeout.rawValue)",
                     unavailableStatus: timeout)
    }

    func read(_ element: AXUIElement, _ attribute: CFString) -> (AXError, CFTypeRef?) {
        guard ProcessInfo.processInfo.systemUptime < deadline else { return (.cannotComplete, nil) }
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute, &value)
        return (status, value)
    }

    func failure(_ status: AXError) -> Bool { status == .apiDisabled || status == .cannotComplete }

    let (windowsStatus, windowsValue) = read(application, kAXWindowsAttribute as CFString)
    guard windowsStatus == .success, let windows = windowsValue as? [AXUIElement] else {
        return .init(complete: false, node: nil, pressed: false, diagnostic: "Own PID AXWindows \(windowsStatus.rawValue)",
                     unavailableStatus: windowsStatus)
    }
    var targetWindow: AXUIElement?
    for window in windows {
        let (status, value) = read(window, kAXTitleAttribute as CFString)
        if failure(status) {
            return .init(complete: false, node: nil, pressed: false, diagnostic: "Own window AXTitle \(status.rawValue)",
                         unavailableStatus: status)
        }
        if value as? String == windowTitle { targetWindow = window; break }
    }
    guard let targetWindow else {
        return .init(complete: false, node: nil, pressed: false,
            diagnostic: "Synthetic window absent from own PID AXWindows (count \(windows.count))")
    }

    var queue: [(AXUIElement, Int)] = [(targetWindow, 0)]
    var cursor = 0
    var truncated = false
    while cursor < queue.count && cursor < 1024 && ProcessInfo.processInfo.systemUptime < deadline {
        let (element, depth) = queue[cursor]
        cursor += 1
        guard depth <= 20 else { truncated = true; continue }
        _ = AXUIElementSetMessagingTimeout(element, 0.25)
        var fields: [String] = []
        for attribute in [kAXDescriptionAttribute, kAXTitleAttribute, kAXIdentifierAttribute, kAXValueAttribute] {
            let (status, value) = read(element, attribute as CFString)
            if failure(status) {
                return .init(complete: false, node: nil, pressed: false,
                    diagnostic: "AX \(attribute) \(status.rawValue) after \(cursor) nodes", unavailableStatus: status)
            }
            if let value = value as? String { fields.append(value) }
        }
        if fields.contains(name) {
            let (roleStatus, roleValue) = read(element, kAXRoleAttribute as CFString)
            let (enabledStatus, enabledValue) = read(element, kAXEnabledAttribute as CFString)
            let (positionStatus, positionValue) = read(element, kAXPositionAttribute as CFString)
            let (sizeStatus, sizeValue) = read(element, kAXSizeAttribute as CFString)
            if let status = [roleStatus, enabledStatus, positionStatus, sizeStatus].first(where: failure) {
                return .init(complete: false, node: nil, pressed: false,
                    diagnostic: "Named AX attributes unavailable for \(name), status \(status.rawValue)",
                    unavailableStatus: status)
            }
            var frame: Galaxy264AXFrame?
            if let positionValue, let sizeValue,
               CFGetTypeID(positionValue) == AXValueGetTypeID(), CFGetTypeID(sizeValue) == AXValueGetTypeID() {
                var position = CGPoint.zero
                var size = CGSize.zero
                if AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
                   AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) {
                    frame = .init(x: Double(position.x), y: Double(position.y),
                        width: Double(size.width), height: Double(size.height))
                }
            }
            let node = Galaxy264AXNode(name: name, role: roleValue as? String ?? "",
                enabled: (enabledValue as? NSNumber)?.boolValue ?? false, frame: frame)
            let action: AXError = press ? AXUIElementPerformAction(element, kAXPressAction as CFString) : .success
            return .init(complete: true, node: node, pressed: action == .success,
                diagnostic: "Named \(name) role \(node.role) AXPress \(action.rawValue)",
                unavailableStatus: action == .success ? nil : action)
        }
        // The green button holds a macOS menu that needs the Accessibility permission. Skip only its inside.
        if read(element, kAXSubroleAttribute as CFString).1 as? String == kAXFullScreenButtonSubrole { continue }
        let (childrenStatus, childrenValue) = read(element, kAXChildrenAttribute as CFString)
        if failure(childrenStatus) {
            return .init(complete: false, node: nil, pressed: false,
                diagnostic: "AXChildren \(childrenStatus.rawValue) after \(cursor) nodes", unavailableStatus: childrenStatus)
        }
        if childrenStatus == .success, let children = childrenValue as? [AXUIElement] {
            if children.count > max(0, 1024 - queue.count) { truncated = true }
            queue.append(contentsOf: children.prefix(max(0, 1024 - queue.count)).map { ($0, depth + 1) })
        }
    }
    let complete = cursor == queue.count && !truncated && ProcessInfo.processInfo.systemUptime < deadline
    return .init(complete: complete, node: nil, pressed: false,
        diagnostic: "Named \(name) absent; inspected \(cursor) nodes, queued \(queue.count), truncated \(truncated), deadline \(ProcessInfo.processInfo.systemUptime >= deadline)")
}

private enum Galaxy264ControlsFixtureError: Error { case notReady, windowNotKey, ax(String) }

@MainActor private final class Galaxy264ControlsLoader: NativeMemoryGalaxyLoading {
    let result: MemoryGalaxyResultV2
    init(_ result: MemoryGalaxyResultV2) { self.result = result }
    func load(selectionGeneration: UInt64) async throws -> MemoryGalaxyResultV2 { result }
    func cancel() async {}
}
