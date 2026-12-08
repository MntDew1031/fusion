import AppKit
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class NativeEditorRulerContainmentTests: XCTestCase {
    func testLineRulerDoesNotDrawThroughTabOrPathRows() async throws {
        let captureRoot = ProcessInfo.processInfo.environment["FUSION_EDITOR_RULER_CAPTURES"]
            .map { URL(fileURLWithPath: $0).standardizedFileURL }
        if let captureRoot {
            guard DisposableTestRoot.isCapturePath(captureRoot.path, prefix: "fusion-editor-ruler-") else {
                return XCTFail("Capture destination must be a dedicated disposable editor fixture")
            }
            try FileManager.default.createDirectory(at: captureRoot, withIntermediateDirectories: true)
        }

        _ = NSApplication.shared
        for (name, width, height, scheme) in [
            ("narrow-dark", CGFloat(480), CGFloat(360), ColorScheme.dark),
            ("wide-dark", 900, 500, .dark),
            ("narrow-light", 480, 360, .light),
            ("wide-light", 900, 500, .light),
        ] {
            try await verify(name: name, width: width, height: height, scheme: scheme, captureRoot: captureRoot)
        }
    }

    private func verify(name: String, width: CGFloat, height: CGFloat, scheme: ColorScheme,
                        captureRoot: URL?) async throws {
        let yaml = "apiVersion: v1\nkind: Pod\nmetadata:\n  name: nginx\nspec:\n  containers:\n    - name: nginx\n      image: nginx:stable\n"
        let session = NativeEditorSession(document: EditorDocument(
            baseline: try EditorTextCodec.decode(Data(yaml.utf8))))
        defer { session.dispose() }
        let fixture = EditorChromeFixture(session: session)
            .frame(width: width, height: height)
            .environment(\.colorScheme, scheme)
        let host = NSHostingView(rootView: fixture)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()

        let mount = try XCTUnwrap(descendants(of: host).compactMap { $0 as? NativeEditorMountView }.first)
        let scroll = try XCTUnwrap(mount.subviews.compactMap { $0 as? NativeEditorScrollView }.first)
        let ruler = try XCTUnwrap(scroll.verticalRulerView)
        // Presentation widens the default 17-point NSRulerView after an 80 ms
        // main-queue refresh. Measure the final editor geometry, not its first frame.
        for _ in 0..<50 {
            host.layoutSubtreeIfNeeded()
            if ruler.ruleThickness == 39 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(ruler.ruleThickness, 39, "The fixture must capture the settled line ruler (\(name))")
        scroll.layoutSubtreeIfNeeded()
        let mountFrame = mount.convert(mount.bounds, to: host)
        let scrollFrame = scroll.convert(scroll.bounds, to: host)
        let rulerFrame = ruler.convert(ruler.bounds, to: host)
        let clipFrame = scroll.contentView.convert(scroll.contentView.bounds, to: host)
        let topOfMount = host.isFlipped ? mountFrame.minY : host.bounds.maxY - mountFrame.maxY
        let headerHeight = max(0, topOfMount - 2) // Ignore the editor's legitimate boundary pixel.
        let header = host.isFlipped
            ? NSRect(x: 0, y: 0, width: width, height: headerHeight)
            : NSRect(x: 0, y: mountFrame.maxY + 2, width: width, height: headerHeight)
        let withRuler = try capture(host, in: host.bounds)
        let tabContrast = try rulerEdgeContrast(withRuler, rulerRight: rulerFrame.maxX,
                                               headerWidth: header.width, sampleY: 8)
        let pathContrast = try rulerEdgeContrast(withRuler, rulerRight: rulerFrame.maxX,
                                                headerWidth: header.width, sampleY: topOfMount - 10)
        if let captureRoot {
            try writeCapture(host, to: captureRoot.appendingPathComponent("\(name)-ruler.png"))
        }
        let geometry = [
            "hostFlipped=\(host.isFlipped)", "scale=\(window.backingScaleFactor)",
            "mount=\(mountFrame)", "scroll=\(scrollFrame)", "clip=\(clipFrame)",
            "ruler=\(rulerFrame)", "ruleThickness=\(ruler.ruleThickness)",
            "mountMasks=\(String(describing: mount.layer?.masksToBounds))",
            "scrollMasks=\(String(describing: scroll.layer?.masksToBounds))", "header=\(header)",
            "tabEdgeContrast=\(tabContrast)", "pathEdgeContrast=\(pathContrast)",
        ].joined(separator: " ") + "\n"
        print("Editor ruler \(name): \(geometry)")
        if let captureRoot {
            scroll.rulersVisible = false
            host.layoutSubtreeIfNeeded()
            try writeCapture(host, to: captureRoot.appendingPathComponent("\(name)-no-ruler.png"))
            try geometry.write(to: captureRoot.appendingPathComponent("\(name)-geometry.txt"), atomically: true, encoding: .utf8)
        }
        XCTAssertGreaterThan(topOfMount, 60, "The editor body must start below the tab and path rows")
        XCTAssertGreaterThanOrEqual(scrollFrame.minX, mountFrame.minX - 1)
        XCTAssertLessThanOrEqual(scrollFrame.maxX, mountFrame.maxX + 1)
        XCTAssertGreaterThanOrEqual(rulerFrame.minY, mountFrame.minY - 1,
                                    "The line ruler must not extend into the tab or path rows")
        XCTAssertLessThanOrEqual(rulerFrame.maxY, mountFrame.maxY + 1)
        XCTAssertLessThan(tabContrast, 0.04, "The ruler edge draws through blank tab chrome (\(name))")
        XCTAssertLessThan(pathContrast, 0.04, "The ruler edge draws through blank path chrome (\(name))")
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    private func capture(_ view: NSView, in rect: NSRect) throws -> NSBitmapImageRep {
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: rect))
        view.cacheDisplay(in: rect, to: image)
        return image
    }

    private func writeCapture(_ view: NSView, to url: URL) throws {
        let image = try capture(view, in: view.bounds)
        try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: url)
    }

    private func rulerEdgeContrast(_ image: NSBitmapImageRep, rulerRight: CGFloat,
                                   headerWidth: CGFloat, sampleY: CGFloat) throws -> CGFloat {
        let pixelsPerPoint = CGFloat(image.pixelsWide) / headerWidth
        let edgeX = Int((rulerRight * pixelsPerPoint).rounded())
        let rowY = Int((sampleY * pixelsPerPoint).rounded())
        let baselineX = edgeX + Int((8 * pixelsPerPoint).rounded())
        XCTAssertGreaterThan(edgeX, 4)
        XCTAssertLessThan(baselineX, image.pixelsWide)
        XCTAssertGreaterThan(rowY, 1)
        XCTAssertLessThan(rowY, image.pixelsHigh - 1)
        let baseline = try XCTUnwrap(image.colorAt(x: baselineX, y: rowY)?.usingColorSpace(.deviceRGB))
        var peak: CGFloat = 0
        for x in (edgeX - 4)...edgeX {
            for y in (rowY - 1)...(rowY + 1) {
                let color = try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
                let difference = max(abs(color.redComponent - baseline.redComponent),
                                     max(abs(color.greenComponent - baseline.greenComponent),
                                         abs(color.blueComponent - baseline.blueComponent)))
                peak = max(peak, difference)
            }
        }
        return peak
    }
}

private struct EditorChromeFixture: View {
    let session: NativeEditorSession

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("nginx.yaml")
                Image(systemName: "xmark")
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.leading, 100) // Reserve a flat strip for the native-ruler pixel assertion.
            .frame(height: 34)
            .background(Spectrum.raised)
            Divider()
            HStack {
                Text("/synthetic-project/nginx.yaml").lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.leading, 100)
            .frame(height: 30)
            .background(Spectrum.field)
            NativeEditorHost(session: session, fileName: "nginx.yaml")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Spectrum.field)
    }
}
