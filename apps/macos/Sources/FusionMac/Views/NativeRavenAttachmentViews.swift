import PDFKit
import SwiftUI

/// The plus button at the start of the message box.
struct NativeRavenAttachButton: View {
    let obstacle: String?
    let add: ([NativeRavenAttachmentTray.Choice]) -> Void
    let fail: (String) -> Void
    @State private var showsPicker = false
    @State private var isHovered = false
    @FocusState private var isFocused: Bool
    @Environment(\.fusionReduceMotion) private var reduceMotion

    var body: some View {
        Button { showsPicker = true } label: {
            Image(systemName: "plus")
                .foregroundStyle(Spectrum.secondary)
                .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control)
                .background(isHovered && obstacle == nil ? Spectrum.composerControlHover : .clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .opacity(obstacle == nil ? 1 : 0.42)
        .disabled(obstacle != nil)
        .onHover { isHovered = $0 }
        .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: isHovered)
        .focusable()
        .focused($isFocused)
        .focusEffectDisabled()
        .fusionKeyboardFocusRing(isFocused: isFocused, isCircular: true)
        .help(obstacle ?? "Attach files")
        .accessibilityLabel("Attach files")
        .accessibilityHint(obstacle ?? "Pictures, PDFs, and plain text or code files")
        .accessibilityIdentifier("raven.chat.attach")
        // Folders and apps are not files, so the picker leaves them out.
        .fileImporter(isPresented: $showsPicker, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): add(NativeRavenFileReader.files(urls))
            case .failure: fail("The file selection could not be opened.")
            }
        }
    }
}

/// Files beside the draft, one row each.
struct NativeRavenAttachmentTrayView: View {
    let tray: NativeRavenAttachmentTray
    let notice: String?
    @Environment(\.fusionReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.xs) {
            ForEach(tray.items) { item in
                NativeRavenAttachmentRow(item: item, retry: { tray.retry(item.id) }, remove: { tray.remove(item.id) })
                    .transition(FusionMotion.rowCollapse(reduceMotion: reduceMotion))
            }
            if let notice = tray.notice ?? notice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(Spectrum.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .transition(.opacity)
                    .accessibilityIdentifier("raven.chat.attachmentNotice")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: tray.items.map(\.id))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Attached files")
    }
}

private struct NativeRavenAttachmentRow: View {
    let item: NativeRavenAttachmentTray.Item
    let retry: () -> Void
    let remove: () -> Void

    private var status: String {
        switch item.state {
        case .preparing: "Preparing…"
        case .waiting: "Waiting…"
        case .uploading(let fraction): "Uploading \(Int(fraction * 100))%"
        case .checking: "Checking…"
        case .ready(let attachment):
            attachment.truncated == true ? "\(attachment.sizeLabel) · Part of this file was omitted" : attachment.sizeLabel
        case .failed(let problem): problem.message
        }
    }

    var body: some View {
        HStack(spacing: Spectrum.Space.sm) {
            thumbnail
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).font(.callout).foregroundStyle(Spectrum.text).lineLimit(1).truncationMode(.middle)
                Text(status)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(item.problem == nil ? Spectrum.secondary : Spectrum.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .help(item.name)
            Spacer(minLength: Spectrum.Space.sm)
            if case .uploading(let fraction) = item.state {
                ProgressView(value: fraction).controlSize(.small).frame(width: 64).accessibilityHidden(true)
            }
            if item.problem?.canRetry == true {
                Button("Retry", action: retry).buttonStyle(.link).font(.caption)
                    .accessibilityLabel("Retry \(item.name)")
            }
            Button("Remove \(item.name)", systemImage: "xmark.circle", action: remove)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Remove")
        }
        .frame(minHeight: Spectrum.Metric.control)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("raven.chat.attachment")
    }

    private var thumbnail: some View {
        ZStack {
            RoundedRectangle(cornerRadius: Spectrum.Radius.sm).fill(Spectrum.interactive)
            if let image = item.thumbnail {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            } else {
                Image(systemName: item.isPicture ? "photo" : "doc").font(.caption).foregroundStyle(Spectrum.secondary)
            }
        }
        .frame(width: Spectrum.Metric.control, height: Spectrum.Metric.control)
        .clipShape(RoundedRectangle(cornerRadius: Spectrum.Radius.sm))
        .accessibilityHidden(true)
    }
}

/// Files saved with one of the person's messages. Every size is fixed, so a loading picture moves nothing.
struct NativeRavenSavedFilesView: View {
    let files: [NativeAccountRavenAttachment]
    let controller: NativeAccountRavenController
    let open: (NativeAccountRavenAttachment) -> Void

    var body: some View {
        let pictures = files.filter { $0.isPicture && !$0.isUnavailable }
        let others = files.filter { !$0.isPicture || $0.isUnavailable }
        VStack(alignment: .trailing, spacing: Spectrum.Space.sm) {
            if !pictures.isEmpty {
                LazyVGrid(columns: Array(repeating: .init(.fixed(160), spacing: Spectrum.Space.sm), count: min(2, pictures.count)),
                          alignment: .trailing, spacing: Spectrum.Space.sm) {
                    ForEach(pictures) { file in
                        SavedFileButton(file: file, preview: controller.previews[file.id],
                                        isOpening: controller.openingFileID == file.id) { open(file) }
                            .onAppear { controller.loadPreview(file) }
                    }
                }
                .fixedSize()
            }
            ForEach(others) { file in
                SavedFileButton(file: file, preview: nil, isOpening: controller.openingFileID == file.id) { open(file) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Files in this message")
    }
}

private struct SavedFileButton: View {
    let file: NativeAccountRavenAttachment
    let preview: CGImage?
    let isOpening: Bool
    let open: () -> Void
    @FocusState private var isFocused: Bool
    @Environment(\.fusionReduceMotion) private var reduceMotion

    private var detail: String {
        if file.isUnavailable { return "No longer available" }
        return file.truncated == true ? "\(file.sizeLabel) · Part of this file was omitted" : file.sizeLabel
    }

    var body: some View {
        Button(action: open) {
            if file.isPicture && !file.isUnavailable { tile } else { chip }
        }
        .buttonStyle(SavedFileButtonStyle())
        .disabled(file.isUnavailable || isOpening)
        .focusable()
        .focused($isFocused)
        .focusEffectDisabled()
        .fusionKeyboardFocusRing(isFocused: isFocused, cornerRadius: Spectrum.Radius.lg)
        .help(file.isUnavailable ? "\(file.name) is no longer available" : "Open \(file.name)")
        .accessibilityLabel("\(file.name), \(detail)")
        .accessibilityIdentifier("raven.message.file")
    }

    private var tile: some View {
        ZStack {
            Spectrum.raised
            if let preview {
                Image(decorative: preview, scale: 1).resizable().scaledToFill()
                    .frame(width: 160, height: 120)
                    .transition(.opacity)
            } else {
                VStack(spacing: Spectrum.Space.xs) {
                    Image(systemName: "photo")
                    Text(file.name).font(.caption).lineLimit(1).truncationMode(.middle)
                }
                .foregroundStyle(Spectrum.secondary)
                .padding(Spectrum.Space.sm)
            }
            if isOpening { ProgressView().controlSize(.small).padding(Spectrum.Space.sm).background(.regularMaterial, in: Circle()) }
        }
        .frame(width: 160, height: 120)
        .clipShape(RoundedRectangle(cornerRadius: Spectrum.Radius.lg))
        .overlay { RoundedRectangle(cornerRadius: Spectrum.Radius.lg).strokeBorder(Spectrum.subtleSeparator) }
        .contentShape(RoundedRectangle(cornerRadius: Spectrum.Radius.lg))
        .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: preview != nil)
    }

    private var chip: some View {
        HStack(spacing: Spectrum.Space.sm) {
            Image(systemName: file.isPicture ? "photo" : file.type == "application/pdf" ? "doc.richtext" : "doc.text")
                .foregroundStyle(Spectrum.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name).font(.callout).foregroundStyle(Spectrum.text).lineLimit(1).truncationMode(.middle)
                Text(isOpening ? "Opening…" : detail).font(.caption).foregroundStyle(Spectrum.secondary)
            }
        }
        .padding(.horizontal, Spectrum.Space.md)
        .padding(.vertical, Spectrum.Space.sm)
        .frame(maxWidth: 328, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(Spectrum.raised, in: RoundedRectangle(cornerRadius: Spectrum.Radius.lg))
        .contentShape(RoundedRectangle(cornerRadius: Spectrum.Radius.lg))
    }
}

private struct SavedFileButtonStyle: ButtonStyle {
    @Environment(\.fusionReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.88 : 1)
            .animation(FusionMotion.feedbackAnimation(reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}

/// Shows a checked file inside Fusion. No other app takes part, and links inside a PDF do nothing.
struct NativeRavenFileViewer: View {
    let file: NativeAccountRavenOpenedFile
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spectrum.Space.md) {
            HStack(alignment: .firstTextBaseline, spacing: Spectrum.Space.sm) {
                Text(file.attachment.name).font(.headline).lineLimit(1).truncationMode(.middle)
                Text(file.attachment.sizeLabel).font(.caption).foregroundStyle(Spectrum.secondary)
                Spacer(minLength: Spectrum.Space.lg)
                Button("Done", action: close).keyboardShortcut(.cancelAction)
            }
            Group {
                switch file.content {
                case .picture(let image):
                    Image(image, scale: 1, label: Text(file.attachment.name))
                        .resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity)
                case .pdf(let data): NativeRavenPDFView(data: data)
                case .text(let text): NativeRavenPlainTextView(text: text)
                }
            }
            .background(Spectrum.raised)
            .clipShape(RoundedRectangle(cornerRadius: Spectrum.Radius.lg))
        }
        .foregroundStyle(Spectrum.text)
        .padding(Spectrum.Space.xl)
        .frame(width: 760, height: 600)
        .background(Spectrum.canvas)
        .accessibilityIdentifier("raven.file.viewer")
    }
}

private struct NativeRavenPDFView: NSViewRepresentable {
    let data: Data

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.delegate = context.coordinator
        view.document = PDFDocument(data: data)
        return view
    }
    func updateNSView(_ view: PDFView, context: Context) {}

    /// Without these, PDFKit opens links and other files itself.
    final class Coordinator: NSObject, PDFViewDelegate {
        func pdfViewWillClick(onLink sender: PDFView, with url: URL) {}
        func pdfViewOpenPDF(_ sender: PDFView, forRemoteGoToAction action: PDFActionRemoteGoTo) {}
    }
}

private struct NativeRavenPlainTextView: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isRichText = false
            view.drawsBackground = false
            view.isAutomaticLinkDetectionEnabled = false
            view.isAutomaticDataDetectionEnabled = false
            view.font = .monospacedSystemFont(ofSize: Spectrum.TypeSize.small, weight: .regular)
            view.textColor = .labelColor
            view.textContainerInset = NSSize(width: Spectrum.Space.md, height: Spectrum.Space.md)
            view.string = text
        }
        return scroll
    }
    func updateNSView(_ view: NSScrollView, context: Context) {}
}
