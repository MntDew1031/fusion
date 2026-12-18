import AppKit
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor final class Native78XLabelsVisualTests: XCTestCase {
    func testMCPPreviewAndCloudOriginAtPointOneScale() async throws {
        guard let path = ProcessInfo.processInfo.environment["FUSION_78X_UI_CAPTURES"],
              DisposableTestRoot.isCapturePath(path, prefix: "fusion-78x-") else {
            throw XCTSkip("Set FUSION_78X_UI_CAPTURES to a private temporary fusion-78x-UUID folder.")
        }
        _ = NSApplication.shared
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let connection = NativeConnectionStore(metadata: NativeAccountMetadataStore(
            rootURL: root.appendingPathComponent("empty-fixture-account-metadata")))
        for scheme: ColorScheme in [.light, .dark] {
            let name = scheme == .light ? "light" : "dark"
            let editor = NativeMCPServerEditor(
                server: .init(name: NativeMCPValidation.editingServerName("Hindsight Server"),
                              url: "http://localhost/mcp"),
                onSave: { _, _ in }, onCancel: {})
            try await capture(editor, size: CGSize(width: 510, height: 420),
                              name: "mcp-save-\(name)-0.1.png", in: root, scheme: scheme)

            let origin = ProjectFileOriginLabel(.hosted, showsDetail: true)
                .frame(maxWidth: .infinity, alignment: .leading).padding()
            try await capture(origin, size: CGSize(width: 510, height: 120),
                              name: "cloud-origin-\(name)-0.1.png", in: root, scheme: scheme)

            let account = NativeAccountSettingsView().environment(connection)
            try await capture(account, size: CGSize(width: 760, height: 540),
                              name: "cloud-account-\(name)-0.1.png", in: root, scheme: scheme)
        }
    }

    private func capture<Content: View>(_ content: Content, size: CGSize, name: String, in root: URL,
                                        scheme: ColorScheme) async throws {
        let rect = CGRect(origin: .zero, size: size)
        let host = NSHostingView(rootView: content
            .frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, scheme))
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let source = try XCTUnwrap(bitmap.cgImage)
        let width = Int((Double(source.width) * 0.1).rounded())
        let height = Int((Double(source.height) * 0.1).rounded())
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        let scaled = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
        try XCTUnwrap(scaled.representation(using: .png, properties: [:]))
            .write(to: root.appendingPathComponent(name), options: .withoutOverwriting)
    }
}
