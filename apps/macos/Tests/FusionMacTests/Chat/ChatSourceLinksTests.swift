import AppKit
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class ChatSourceLinksTests: XCTestCase {
    private func renderBitmap<V: View>(_ view: V, size: CGSize, dark: Bool) throws -> NSBitmapImageRep {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: view
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(dark ? Color(nsColor: NSColor(red: 0.12, green: 0.12, blue: 0.12, alpha: 1))
                             : Color.white)
            .environment(\.colorScheme, dark ? .dark : .light))
        host.appearance = appearance
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw NSError(domain: "ChatSourceLinksTests", code: 1)
        }
        appearance?.performAsCurrentDrawingAppearance {
            host.cacheDisplay(in: host.bounds, to: rep)
        }
        return rep
    }

    /// Count pixels in a vertical band that have noticeable blue accent chroma (B - R >= 35).
    private func blueAccentPixelCount(in rep: NSBitmapImageRep, yRange: Range<Int>) -> Int {
        let width = rep.pixelsWide
        let height = rep.pixelsHigh
        var count = 0
        let lo = max(0, min(yRange.lowerBound, height))
        let hi = max(lo, min(yRange.upperBound, height))
        for y in lo..<hi {
            for x in 0..<width {
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let r = Int((color.redComponent * 255).rounded())
                let b = Int((color.blueComponent * 255).rounded())
                if b - r >= 35 {
                    count += 1
                }
            }
        }
        return count
    }

    private func makeSampleView(enabled: Bool = true, isStreaming: Bool = false) -> some View {
        let reply = "See [Kubernetes releases](https://kubernetes.io/releases/) for the current schedule."
        let sources = [
            ChatMarkdownDocument.Source(
                title: "Releases | Kubernetes",
                destination: URL(string: "https://kubernetes.io/releases/")!
            ),
            ChatMarkdownDocument.Source(
                title: "Release Notes",
                destination: URL(string: "https://docs.example.org/notes")!
            ),
        ]
        return ChatMessageContentView(
            source: reply,
            isStreaming: isStreaming,
            showMemoryCitations: false,
            isRavenReply: false,
            browserSources: sources,
            onOpenWebLink: enabled ? { _ in } : nil
        )
        .font(.system(size: 14))
        .padding(16)
        // Match WorkspaceRootView.swift:282 & RetainedWorkspacePaneRoot.swift:37
        .foregroundStyle(Spectrum.text)
        .tint(Spectrum.accent)
    }

    func testSourceLinksRenderInAccentLinkColorAndIncludeSiteName() throws {
        NativeAccentStore.shared.choose(.standard)

        let light = try renderBitmap(makeSampleView(enabled: true), size: CGSize(width: 440, height: 150), dark: false)
        let dark = try renderBitmap(makeSampleView(enabled: true), size: CGSize(width: 440, height: 150), dark: true)

        if let outDir = ProcessInfo.processInfo.environment["FUSION_SOURCE_LINKS_SNAPSHOT_DIR"], !outDir.isEmpty {
            let prefix = ProcessInfo.processInfo.environment["FUSION_SOURCE_LINKS_SNAPSHOT_PREFIX"] ?? "snapshot"
            let lightURL = URL(fileURLWithPath: outDir).appendingPathComponent("\(prefix)-light.png")
            let darkURL = URL(fileURLWithPath: outDir).appendingPathComponent("\(prefix)-dark.png")
            if let data = light.representation(using: .png, properties: [:]) { try data.write(to: lightURL) }
            if let data = dark.representation(using: .png, properties: [:]) { try data.write(to: darkURL) }
        }

        // Top half (y 0..60) has the inline reply link; bottom half (y 65..145) has the Sources list.
        let lightInlineBlue = blueAccentPixelCount(in: light, yRange: 0..<(light.pixelsHigh / 3))
        let lightSourceBlue = blueAccentPixelCount(in: light, yRange: (light.pixelsHigh / 2)..<light.pixelsHigh)
        let darkInlineBlue = blueAccentPixelCount(in: dark, yRange: 0..<(dark.pixelsHigh / 3))
        let darkSourceBlue = blueAccentPixelCount(in: dark, yRange: (dark.pixelsHigh / 2)..<dark.pixelsHigh)
        print("SOURCE_LINKS_PIXELS light(inline=\(lightInlineBlue),sources=\(lightSourceBlue)) dark(inline=\(darkInlineBlue),sources=\(darkSourceBlue))")

        XCTAssertGreaterThan(lightInlineBlue, 20, "Inline link in reply should render in accent blue (light)")
        XCTAssertGreaterThan(lightSourceBlue, 40, "Source links must render in accent blue under outer foregroundStyle(Spectrum.text) (light)")
        XCTAssertGreaterThan(darkInlineBlue, 20, "Inline link in reply should render in accent blue (dark)")
        XCTAssertGreaterThan(darkSourceBlue, 40, "Source links must render in accent blue under outer foregroundStyle(Spectrum.text) (dark)")

        // Disabled source links (onOpenWebLink == nil) must NOT render in active accent blue.
        let disabledLight = try renderBitmap(makeSampleView(enabled: false), size: CGSize(width: 440, height: 150), dark: false)
        let disabledSourceBlue = blueAccentPixelCount(in: disabledLight, yRange: (disabledLight.pixelsHigh / 2)..<disabledLight.pixelsHigh)
        XCTAssertEqual(disabledSourceBlue, 0, "Disabled source links must look disabled, not active link blue")
    }

    func testSourceLabelIncludesHostForNonRavenReplies() {
        let item = ChatMarkdownDocument.Source(
            title: "Releases | Kubernetes",
            destination: URL(string: "https://kubernetes.io/releases/")!
        )
        XCTAssertEqual(
            ChatMessageContentView.sourceLabel(item, number: 1),
            "[1] Releases | Kubernetes (kubernetes.io)"
        )
    }

    func testStreamingWebSourceLinksRemainEnabledAndColored() throws {
        NativeAccentStore.shared.choose(.standard)
        let streaming = try renderBitmap(makeSampleView(enabled: true, isStreaming: true), size: CGSize(width: 260, height: 180), dark: false)
        let sourceBlue = blueAccentPixelCount(in: streaming, yRange: (streaming.pixelsHigh / 2)..<streaming.pixelsHigh)
        XCTAssertGreaterThan(sourceBlue, 40, "Streaming web source links with onOpenWebLink must render in active accent blue")
    }
}
