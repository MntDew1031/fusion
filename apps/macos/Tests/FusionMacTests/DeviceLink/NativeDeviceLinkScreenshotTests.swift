import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import XCTest
@testable import FusionMac

@MainActor
final class NativeDeviceLinkScreenshotTests: XCTestCase {
    func testCaptureLinkedPhoneViewsInBothAppearances() async throws {
        let output = try captureDirectory()
        _ = NSApplication.shared

        let storage = ScreenshotMemoryStorage()
        let host = NativeDeviceLinkHost(storage: storage)
        XCTAssertFalse(host.isEnabled)
        XCTAssertTrue(host.availableProjects.isEmpty)
        let qr = try previewQR()
        let expiresAt = Date().addingTimeInterval(105)

        for (scheme, appearance, suffix) in [(ColorScheme.light, NSAppearance.Name.aqua, "light"),
                                              (.dark, .darkAqua, "dark")] {
            try await capture(Form { NativeLinkedPhonesSettingsView(host: host, canOpenFolder: true, onOpenFolder: {}) }.formStyle(.grouped),
                size: .init(width: 640, height: 680), name: "linked-phones-settings-\(suffix)",
                scheme: scheme, appearance: appearance, output: output)

            try await capture(pairingPreview {
                NativeLinkedPhonePairingOfferView(qrImage: qr, code: "QAPERF", offerSuffix: "QA0000", expiresAt: expiresAt)
            }, size: .init(width: 440, height: 478), name: "linked-phones-qr-\(suffix)",
                scheme: scheme, appearance: appearance, output: output)

            try await capture(pairingPreview {
                NativeLinkedPhoneCheckWordsView(words: ["copper", "meadow", "river", "lantern"],
                    isConfirmed: false, onMatch: {}, onMismatch: {}, expiresAt: expiresAt)
            }, size: .init(width: 440, height: 392), name: "linked-phones-words-\(suffix)",
                scheme: scheme, appearance: appearance, output: output)

            try await capture(pairingPreview {
                NativeLinkedLibraryPairingText(host: host, offerID: "preview")
                NativeLinkedPhonePairingOfferView(qrImage: qr, code: "QAPERF", offerSuffix: "QA0000", expiresAt: expiresAt)
            }, size: .init(width: 440, height: 560), name: "linked-library-pairing-\(suffix)",
                scheme: scheme, appearance: appearance, output: output)

            for width in [420, 900] {
                try await capture(NativeDismissibleNoticeStrip(identity: "preview") { NativeLinkedLibraryNoteLabel() },
                    size: .init(width: width, height: 90), name: "linked-library-note-\(width)-\(suffix)",
                    scheme: scheme, appearance: appearance, output: output)
            }

            try await capture(PhoneRunWithMacDraftPreview(),
                size: .init(width: 760, height: 260), name: "linked-phones-running-\(suffix)",
                scheme: scheme, appearance: appearance, output: output)
        }
        XCTAssertNil(try storage.load())
    }

    private func captureDirectory() throws -> URL {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["FUSION_DEVICE_LINK_CAPTURES_DIR"] else {
            throw XCTSkip("Opt-in isolated device-link screenshots")
        }
        let shared = try XCTUnwrap(environment["FUSION_BUILD_SHARED"], "Source the SSD build environment")
        let sharedFolder = URL(fileURLWithPath: shared, isDirectory: true).standardizedFileURL
        let folder = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let isUnderCaptureRoot = ["78j", "78j2", "78j3", "78n"].contains { gate in
            folder.path.hasPrefix(sharedFolder.appendingPathComponent(gate, isDirectory: true).path + "/")
        }
        guard isUnderCaptureRoot, folder.resolvingSymlinksInPath().path == folder.path else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func previewQR() throws -> Image {
        // This QR has no link identifier, origin, public key or backup code.
        let generator = CIFilter.qrCodeGenerator()
        generator.message = Data("synthetic-preview-no-device-link".utf8)
        generator.correctionLevel = "M"
        let output = try XCTUnwrap(generator.outputImage)
        let raster = try XCTUnwrap(CIContext().createCGImage(output, from: output.extent.integral))
        return Image(raster, scale: 1, label: Text("Synthetic QR artwork"))
    }

    private func pairingPreview<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.lg) {
            Text("Link a phone").font(.title2.bold())
            content()
            HStack {
                Spacer()
                Button("Close") {}
            }
        }
        .padding(Spectrum.Space.xl)
    }

    private func capture<Content: View>(_ content: Content, size: CGSize, name: String, scheme: ColorScheme,
                                        appearance: NSAppearance.Name, output: URL) async throws {
        let view = NSHostingView(rootView: content
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .foregroundStyle(Spectrum.text)
            .background(Spectrum.surface)
            .tint(Spectrum.accent)
            .environment(\.colorScheme, scheme)
            .environment(\.appearsActive, true))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = try XCTUnwrap(NSAppearance(named: appearance))
        window.title = "Fusion Device Link QA"
        window.contentView = view
        window.orderFront(nil)
        defer { window.orderOut(nil); window.close() }

        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        XCTAssertGreaterThanOrEqual(bitmap.pixelsWide, Int(size.width))
        XCTAssertGreaterThanOrEqual(bitmap.pixelsHigh, Int(size.height))
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 1024)
        try png.write(to: output.appendingPathComponent(name).appendingPathExtension("png"), options: .withoutOverwriting)
    }
}

private struct PhoneRunWithMacDraftPreview: View {
    @State private var draft = "Add an example for the documentation."

    var body: some View {
        HStack(alignment: .top, spacing: Spectrum.Space.md) {
            VStack(alignment: .leading, spacing: Spectrum.Space.md) {
                Text("Phone chat").font(.headline)
                NativeLinkedPhoneRunBar(phoneName: "QA Phone", onStop: {})
                Text("Summarize the changes in the sample project.")
                    .font(.body)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            VStack(alignment: .leading, spacing: Spectrum.Space.md) {
                Text("Mac chat").font(.headline)
                ChatComposerEditor(text: $draft, font: .body, placeholder: "Message Fusion",
                                   placeholderFont: .body) { $0 }
                    .accessibilityLabel("Mac draft")
                    .chatComposerSurface()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(Spectrum.Space.xl)
    }
}

private final class ScreenshotMemoryStorage: NativeDeviceLinkSecretStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?

    func load() throws -> Data? { lock.withLock { data } }
    func save(_ data: Data) throws { lock.withLock { self.data = data } }
    func delete() throws { lock.withLock { data = nil } }
}
