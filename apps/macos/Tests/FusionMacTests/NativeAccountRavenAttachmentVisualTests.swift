import AppKit
import FusionCore
import SwiftUI
import XCTest
@testable import FusionMac

/// Draws the Raven chat with synthetic data, off screen, into a private folder. No account or server.
@MainActor final class NativeAccountRavenAttachmentVisualTests: XCTestCase {
    private func root() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["FUSION_RAVEN_FILES_CAPTURES"],
              path.hasPrefix("/"), path != "/" else {
            throw XCTSkip("Set FUSION_RAVEN_FILES_CAPTURES to a private folder.")
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    func testConversationTrayAndViewer() async throws {
        let root = try root()
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("raven-visual-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let local = try await ready(VisualRaven())
        defer { local.bind(scope: nil, grantID: nil, client: nil) }
        for id in local.messages.map(\.id) { local.attachments(for: id).forEach(local.loadPreview) }
        try await wait { local.previews.count == 2 }
        try await both("conversation", root) { NativeAccountRavenChatPane(controller: local) }

        try VisualRaven.lake.write(to: folder.appendingPathComponent("Lake at dawn, north shore.png"))
        for name in ["Packing list.txt", "Trail notes.md"] { try Data("Synthetic".utf8).write(to: folder.appendingPathComponent(name)) }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Route Planner.app"), withIntermediateDirectories: true)
        local.addFiles(NativeRavenFileReader.files(["Lake at dawn, north shore.png", "Packing list.txt", "Trail notes.md", "Route Planner.app"]
            .map { folder.appendingPathComponent($0) }))
        // One ready, one uploading, one waiting its turn, one refused.
        try await wait { local.tray.items.first?.attachment != nil && local.tray.items.last?.problem != nil && local.tray.items[1].state == .uploading(0.42) }
        try await both("tray", root) { NativeAccountRavenChatPane(controller: local) }

        let remote = try await ready(VisualRaven(remote: true, stallsUploads: false))
        defer { remote.bind(scope: nil, grantID: nil, client: nil) }
        remote.selectModel("local")
        try await wait { remote.canSend && !remote.earlierFiles.isEmpty }
        remote.choosePrivacy(\.priorLocal, include: true)
        remote.chooseEarlierFile(remote.earlierFiles[2], include: true)
        try await both("third-party", root, height: 900) { NativeAccountRavenChatPane(controller: remote, showsSharingChoices: true) }

        let files = local.attachments(for: local.messages[0].id)
        let picture = try XCTUnwrap(NativeAccountRavenOpenedFile.read(files[0], data: VisualRaven.lake))
        try await both("viewer", root) { NativeRavenFileViewer(file: picture) {} }
    }

    private func ready(_ raven: VisualRaven) async throws -> NativeAccountRavenController {
        let controller = NativeAccountRavenController()
        controller.bind(scope: .init(account: .init(issuer: try NativeIssuer("https://cloud.example.test"), ownerId: "fixture"),
                                     sessionId: UUID()), grantID: UUID(), client: raven)
        try await wait { controller.isPeerOnline && !controller.messages.isEmpty && controller.offersAttachments }
        return controller
    }

    private func wait(line: UInt = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<800 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), line: line)
    }

    private func both<Content: View>(_ name: String, _ root: URL, height: CGFloat = 760, @ViewBuilder _ content: () -> Content) async throws {
        for scheme: ColorScheme in [.light, .dark] {
            try await capture(content(), size: .init(width: 760, height: height), name: name, scheme: scheme, root: root)
        }
    }

    private func capture<Content: View>(_ content: Content, size: CGSize, name: String,
                                        scheme: ColorScheme, root: URL) async throws {
        let host = NSHostingView(rootView: content.frame(width: size.width, height: size.height)
            .background(Spectrum.canvas).environment(\.colorScheme, scheme))
        let window = NSWindow(contentRect: .init(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        defer { window.close() }
        for _ in 0..<6 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
        }
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        window.effectiveAppearance.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: bitmap) }
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: root.appendingPathComponent("\(name)-\(scheme == .dark ? "dark" : "light").png"))
    }
}

private actor VisualRaven: NativeAccountRavenServing {
    nonisolated let supportsPrivacy = true
    private let chat = UUID(), run = UUID(), remote: Bool, stallsUploads: Bool
    private var uploads = 0
    init(remote: Bool = false, stallsUploads: Bool = true) { self.remote = remote; self.stallsUploads = stallsUploads }

    static let lake: Data = {
        let context = CGContext(data: nil, width: 1_200, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let colors = [CGColor(red: 0.16, green: 0.33, blue: 0.42, alpha: 1), CGColor(red: 0.95, green: 0.78, blue: 0.58, alpha: 1)]
        context.drawLinearGradient(CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: nil)!,
                                   start: .init(x: 0, y: 200), end: .init(x: 0, y: 800), options: [.drawsBeforeStartLocation])
        context.setFillColor(CGColor(red: 0.13, green: 0.22, blue: 0.24, alpha: 1))
        context.move(to: .init(x: 0, y: 330)); context.addLine(to: .init(x: 420, y: 610)); context.addLine(to: .init(x: 760, y: 380))
        context.addLine(to: .init(x: 960, y: 520)); context.addLine(to: .init(x: 1_200, y: 330)); context.fillPath()
        return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
    }()

    func agents() async throws -> [NativeAccountRavenAgent] { [] }
    func privacy() async throws -> NativeAccountRavenPrivacyReview {
        .init(sessionScope: "scope", thread: .init(chatId: chat, generation: "g", headSequence: 2),
              context: .init(enabled: true, revision: 1),
              agents: [.init(id: "node", name: "Raven", status: .online, models: [
                .init(agentID: "node", id: "local", label: remote ? "Large model" : "Studio model", provider: "Example Inference",
                      locality: remote ? .remote : .local, destinationId: "d1", routeRevision: "r1", readsPictures: true)],
                             defaultModelId: "local", acceptsAttachments: true)])
    }
    func thread(generation: String?, after: Int?, before: Int?) async throws -> NativeAccountRavenThread {
        let rows: [NativeAccountRavenThread.Message] = [
            .init(sequence: 1, runId: run, createdAt: 1, role: .user, text: "Plan a *short* walk from these.", model: nil, attachments: [
                .init(id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", name: "Lake.webp", type: "image/webp", size: 412_000),
                .init(id: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", name: "Ridge.webp", type: "image/webp", size: 380_000),
                .init(id: "cccccccc-cccc-4ccc-8ccc-cccccccccccc", name: "Permit and parking.pdf", type: "application/pdf", size: 1_240_000, truncated: true),
            ], attachmentRoute: .init(locality: "local", destinationId: "home")),
            .init(sequence: 2, runId: run, createdAt: 2, role: .assistant,
                  text: "Start at [the trail page](https://trails.example.test/lake) or [write to them](mailto:hello@trails.example.test).\n\n1. Pack water\n2. Leave by nine\n\n![A map of the lake](https://img.example.test/map.png) and [x](mailto:%FF@b.test)",
                  model: .init(id: "local", label: "Studio model", provider: "fixture", locality: "local", nodeName: "Raven")),
        ]
        return .init(chatId: chat, generation: "g", messages: rows.filter { $0.sequence > (after ?? 0) }, headSequence: 2, hasOlder: false,
                     hasMore: false, reset: false, activeRunId: nil)
    }
    func download(_ attachment: NativeAccountRavenAttachment) async throws -> Data { Self.lake }
    func upload(_ description: NativeAccountRavenUpload, data: Data,
                progress: @escaping @Sendable (Double) -> Void) async throws -> NativeAccountRavenAttachment {
        uploads += 1
        if stallsUploads && uploads == 2 { progress(0.42); try await Task.sleep(for: .seconds(600)) }
        return .init(id: UUID().uuidString.lowercased(), name: description.name, type: "text/plain", size: data.count)
    }
    func start(_ request: NativeAccountRavenStart) async throws -> AsyncThrowingStream<NativeAccountRavenEvent, Error> { .init { _ in } }
    func resume(runID: UUID, after: Int, wireID: String?) async throws -> AsyncThrowingStream<NativeAccountRavenEvent, Error> { .init { _ in } }
    func decide(runID: UUID, approvalID: String, allow: Bool, wireID: String?) async throws -> Bool { allow }
    func stop(runID: UUID, wireID: String?) async throws {}
}
