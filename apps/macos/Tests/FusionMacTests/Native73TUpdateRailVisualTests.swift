import AppKit
import ApplicationServices
import CoreGraphics
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

/// The production SidebarView rail, hosted with an entirely synthetic ready update.
@MainActor final class Native73TUpdateRailVisualTests: XCTestCase {
    func testReadyUpdateIsInActualRailForLightAndDark() async throws {
        let captureRoot = try ProcessInfo.processInfo.environment["FUSION_73T_CAPTURES"].map { path in
            try XCTUnwrap(DisposableTestRoot.isCapturePath(path, prefix: "fusion-73t-")
                ? URL(fileURLWithPath: path, isDirectory: true) : nil,
                "Use a fresh physical fusion-73t-UUID directory for 0.1 captures")
        }
        if try await runHostedAppKitEvidenceChildIfNeeded(self, method: #function) { return }
        XCTAssertTrue(sidebarCleanupActivateHostedApp())

        let scratch = try disposablePath("update-rail")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        let manifest = try NativeUpdateFeed.parse(JSONSerialization.data(withJSONObject: [
            "version": "73.1", "build": 999999, "dmg_url": "https://example.invalid/synthetic.dmg",
            "dmg_sha256": String(repeating: "a", count: 64), "dmg_size": 1,
            "minimum_macos": "14.0", "release_notes": "Synthetic update ready for rail QA"
        ]))

        for appearance: NSAppearance.Name in [.aqua, .darkAqua] {
            let scheme = appearance == .darkAqua ? "dark" : "light"
            let suiteName = "Fusion73TRail-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let updates = NativeUpdateController(feed: NativeUpdateFeed(), feedURL: nil,
                installedAppURL: scratch, stagingParent: scratch, updaterScript: nil,
                defaults: defaults, terminate: { XCTFail("Rail QA must not terminate the app") })
            updates.stageForTesting(manifest, in: scratch)
            let readyFrames = try await inspectRail(updates: updates, appearance: appearance,
                capture: captureRoot?.appendingPathComponent("rail-ready-\(scheme)-0.1.png"))

            let empty = NativeUpdateController(feed: NativeUpdateFeed(), feedURL: nil,
                installedAppURL: scratch, stagingParent: scratch, updaterScript: nil,
                defaults: defaults, terminate: { XCTFail("Rail QA must not terminate the app") })
            let emptyFrames = try await inspectRail(updates: empty, appearance: appearance, capture: nil)
            for key in ["railFirst", "railSettings", "footer"] {
                XCTAssertEqual(readyFrames[key], emptyFrames[key], "\(key) must retain its rail position")
            }
        }
    }

    private func inspectRail(updates: NativeUpdateController, appearance: NSAppearance.Name,
                             capture: URL?) async throws -> [String: CGRect] {
        let owner = LocalProfileID()
        let library = NativeChatLibraryService(ownerID: owner,
            profile: Rail73TProfile(owner), storage: NativeChatThreadMemoryStorage())
        await library.load()
        let workspace = WorkspaceStore()
        workspace.nativeCloseIsProtected = { true }
        workspace.bindChatLibrary(library)
        let frames = Rail73TFrames()
        let size = CGSize(width: Spectrum.Metric.sidebarWidth + Spectrum.Metric.iconRailWidth, height: 700)
        let view = SidebarView(workspace: workspace)
            .environment(library)
            .environment(NativeCodexSubscriptionStore(factory: {
                XCTFail("Rail QA must not connect an account")
                throw NativeModelConnectionError.notConfigured
            }, openBrowser: { _ in XCTFail("Rail QA must not open a browser"); return false }))
            .environment(NativeClaudeSubscriptionStore(factory: {
                XCTFail("Rail QA must not connect an account")
                throw NativeModelConnectionError.notConfigured
            }, openBrowser: { _ in XCTFail("Rail QA must not open a browser"); return false }))
            .environment(NativeConnectionStore())
            .environment(updates)
            .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light)
            .overlayPreferenceValue(SidebarLayoutBounds.self) { anchors in
                GeometryReader { proxy in
                    let measured = anchors.mapValues { proxy[$0] }
                    Color.clear.onAppear { frames.values = measured }
                        .onChange(of: measured) { _, value in frames.values = value }
                }.allowsHitTesting(false)
            }
            .frame(width: size.width, height: size.height)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(origin: .init(x: 100, y: 100), size: size),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Fusion synthetic 73T rail \(UUID().uuidString)"
        window.appearance = NSAppearance(named: appearance)
        WorkspaceRootView.configureWindowChrome(window)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        let application = AXUIElementCreateApplication(getpid())
        _ = AXUIElementSetAttributeValue(application, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        defer { window.orderOut(nil); window.close() }
        addTeardownBlock { @MainActor in
            if let drain = workspace.finishNativeClose() { _ = await drain.value }
        }
        host.layoutSubtreeIfNeeded()
        _ = window.accessibilityChildren()
        try await Task.sleep(for: .milliseconds(120))
        host.layoutSubtreeIfNeeded()

        _ = try await railElement("Settings", role: kAXButtonRole, in: window)
        let settings = try XCTUnwrap(frames.values["railSettings"], "Missing production Settings rail bounds")
        XCTAssertEqual(settings.size, CGSize(width: 36, height: 36))

        if updates.readyPresentation == nil {
            XCTAssertNil(try sidebarCleanupFindAX(windowTitle: window.title,
                label: "fusion.update.ready", role: kAXButtonRole), "Unstaged update must not appear in the rail")
            XCTAssertNil(frames.values["railUpdateReady"])
            return frames.values
        }
        let button = try await railElement("Update ready: Fusion 73.1", role: kAXButtonRole, in: window)
        var identifier: CFTypeRef?
        XCTAssertEqual(AXUIElementCopyAttributeValue(button, kAXIdentifierAttribute as CFString,
            &identifier), .success)
        XCTAssertEqual(identifier as? String, "fusion.update.ready")
        let readyFrame = try XCTUnwrap(frames.values["railUpdateReady"],
            "Missing production update rail bounds")
        XCTAssertEqual(readyFrame.size, CGSize(width: 36, height: 36))
        XCTAssertEqual(readyFrame.midX, settings.midX, accuracy: 0.5)
        XCTAssertLessThan(readyFrame.maxY, settings.minY,
            "Ready update must sit immediately above Settings")
        XCTAssertEqual(settings.minY - readyFrame.maxY, Spectrum.Space.sm, accuracy: 1)
        let footer = try XCTUnwrap(frames.values["footer"])
        XCTAssertLessThan(settings.maxY, footer.minY)

        if let capture {
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let source = try XCTUnwrap(bitmap.cgImage)
            let width = max(1, Int((CGFloat(source.width) * 0.1).rounded()))
            let height = max(1, Int((CGFloat(source.height) * 0.1).rounded()))
            let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.interpolationQuality = .high
            context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
            let scaled = try XCTUnwrap(context.makeImage())
            let output = NSBitmapImageRep(cgImage: scaled)
            try XCTUnwrap(output.representation(using: .png, properties: [:]))
                .write(to: capture, options: .withoutOverwriting)

            let buttonOrigin = try sidebarCleanupAXPosition(button)
            XCTAssertEqual(AXUIElementPerformAction(button, kAXPressAction as CFString), .success)
            let heading = try await railElement("Fusion 73.1 is ready", in: window)
            XCTAssertGreaterThan(try sidebarCleanupAXPosition(heading).x, buttonOrigin.x + readyFrame.width)
            _ = try await railElement("fusion.update.notes", in: window)
            _ = try await railElement("Restart to update", role: kAXButtonRole, in: window)
        }
        return frames.values
    }

    private func railElement(_ label: String, role: String? = nil, in window: NSWindow) async throws -> AXUIElement {
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            if let element = try sidebarCleanupFindAX(windowTitle: window.title, label: label, role: role) {
                return element
            }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        return try XCTUnwrap(nil, "The hosted rail never exposed \(label)")
    }
}

private actor Rail73TProfile: NativeDeviceProfileProviding {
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

@MainActor private final class Rail73TFrames {
    var values: [String: CGRect] = [:]
}
