import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Reads files and pictures from a drag or the clipboard. Text is never taken from the message box.
enum NativeRavenFileReader {
    typealias Choice = NativeRavenAttachmentTray.Choice
    static let pictureTypes: [NSPasteboard.PasteboardType] =
        [.png, .init(UTType.jpeg.identifier), .init(UTType.heic.identifier), .tiff]
    static let dropTypes = [.fileURL] + pictureTypes +
        NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }

    static func files(_ urls: [URL]) -> [Choice] {
        urls.map { url in
            let isPicture = UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
            return .init(name: NativeRavenAttachmentPreparation.cleanName(url.lastPathComponent, ending: nil),
                         isPicture: isPicture) { .file(url) }
        }
    }

    private static func fileURLs(_ pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    private static func picture(_ pasteboard: NSPasteboard, name: String) -> [Choice] {
        guard let type = pasteboard.availableType(from: pictureTypes), let data = pasteboard.data(forType: type) else { return [] }
        return [.init(name: name, isPicture: true) { .picture(data, name: name) }]
    }

    static func dropped(_ pasteboard: NSPasteboard) -> [Choice] {
        let urls = fileURLs(pasteboard)
        if !urls.isEmpty { return files(urls) }
        // Photos and some browsers hand a file over only after the drop.
        let promises = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
        if !promises.isEmpty {
            return promises.map { receiver in
                let delivery = NativeRavenPromisedFile(receiver)
                return .init(name: "Dropped file", isPicture: false) { try await delivery.source() }
            }
        }
        return picture(pasteboard, name: "Dropped picture")
    }

    /// Copied files, or a copied picture that brought no words with it.
    static func pasted(_ pasteboard: NSPasteboard) -> [Choice] {
        let urls = fileURLs(pasteboard)
        if !urls.isEmpty { return files(urls) }
        if let text = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            // Browsers add the picture's own address. Anything else is text the person meant to paste.
            guard !text.contains(where: \.isWhitespace), let scheme = URL(string: text)?.scheme?.lowercased(),
                  ["http", "https", "data", "blob"].contains(scheme) else { return [] }
        }
        return picture(pasteboard, name: "Pasted picture")
    }

    static func hasPaste(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.availableType(from: [.fileURL] + pictureTypes) != nil && !pasted(pasteboard).isEmpty
    }
}

/// One file another app writes into Fusion's private folder. It gives up after a minute, so a stuck app
/// cannot hold up the files behind it.
private final class NativeRavenPromisedFile: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<NativeRavenAttachmentPreparation.Source, Error>?
    private var waiting: CheckedContinuation<NativeRavenAttachmentPreparation.Source, Error>?

    init(_ receiver: NSFilePromiseReceiver) {
        guard let folder = try? NativeRavenAttachmentFolder() else {
            finish(.failure(NativeRavenAttachmentProblem.unreadable))
            return
        }
        // Must be asked for during the drop itself.
        receiver.receivePromisedFiles(atDestination: folder.url, options: [:], operationQueue: OperationQueue()) { url, error in
            self.finish(error == nil ? .success(.file(url, folder: folder)) : .failure(NativeRavenAttachmentProblem.unreadable))
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { [weak self] in
            self?.finish(.failure(NativeRavenAttachmentProblem.unreadable))
        }
    }

    private func finish(_ value: Result<NativeRavenAttachmentPreparation.Source, Error>) {
        lock.lock()
        guard result == nil else { return lock.unlock() }
        let continuation = waiting
        waiting = nil
        result = continuation == nil ? value : .failure(CancellationError())
        lock.unlock()
        continuation?.resume(with: value)
    }

    func source() async throws -> NativeRavenAttachmentPreparation.Source {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let result {
                    self.result = .failure(CancellationError())
                    lock.unlock()
                    continuation.resume(with: result)
                } else {
                    waiting = continuation
                    lock.unlock()
                }
            }
        } onCancel: { finish(.failure(CancellationError())) }
    }
}

/// Takes files dropped anywhere on the message box. Clicks and dragged text pass through to the editor,
/// which would otherwise type a dropped file's path.
struct NativeRavenDropTarget: NSViewRepresentable {
    let isEnabled: Bool
    let accepts: Bool
    @Binding var isTargeted: Bool
    let drop: ([NativeRavenAttachmentTray.Choice]) -> Void

    func makeNSView(context: Context) -> TargetView {
        let view = TargetView()
        view.setAccessibilityElement(false)
        update(view)
        return view
    }

    func updateNSView(_ view: TargetView, context: Context) { update(view) }

    private func update(_ view: TargetView) {
        view.accepts = accepts
        view.drop = drop
        view.onTarget = { isTargeted = $0 }
        view.setEnabled(isEnabled)
    }

    final class TargetView: NSView {
        var accepts = false
        var drop: ([NativeRavenAttachmentTray.Choice]) -> Void = { _ in }
        var onTarget: (Bool) -> Void = { _ in }
        private var isEnabled = false

        func setEnabled(_ enabled: Bool) {
            guard enabled != isEnabled else { return }
            isEnabled = enabled
            if enabled { registerForDraggedTypes(NativeRavenFileReader.dropTypes) } else { unregisterDraggedTypes() }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            onTarget(true)
            return accepts ? .copy : []
        }

        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { accepts ? .copy : [] }
        override func draggingExited(_ sender: (any NSDraggingInfo)?) { onTarget(false) }
        override func draggingEnded(_ sender: any NSDraggingInfo) { onTarget(false) }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            onTarget(false)
            let choices = NativeRavenFileReader.dropped(sender.draggingPasteboard)
            guard accepts, !choices.isEmpty else { return false }
            drop(choices)
            return true
        }
    }
}

/// Lets Paste take a copied picture or file in this message box, from the keyboard, the Edit menu or the
/// right-click menu.
/// Copied text stays with the editor.
struct NativeRavenPasteMonitor: NSViewRepresentable {
    let isEnabled: Bool
    let paste: ([NativeRavenAttachmentTray.Choice]) -> Void

    func makeNSView(context: Context) -> MarkerView {
        let view = MarkerView()
        view.setAccessibilityElement(false)
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: MarkerView, context: Context) {
        view.isEnabled = isEnabled
        view.paste = paste
    }

    static func dismantleNSView(_ view: MarkerView, coordinator: ()) { view.detach() }

    final class MarkerView: NSView, NSMenuItemValidation {
        var isEnabled = false
        var paste: ([NativeRavenAttachmentTray.Choice]) -> Void = { _ in }
        /// Tests use their own pasteboard, never the person's clipboard.
        var pasteboard = NSPasteboard.general
        private var monitor: Any?
        private var menuObservers: [NSObjectProtocol] = []
        /// The Edit menu's own Paste item, while it points here.
        private weak var editMenuPaste: NSMenuItem?
        private var borrowsPaste = false
        private var isTakingPaste = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { detach() }
            else if monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .rightMouseDown]) { [weak self] event in
                    guard let self else { return event }
                    return self.handle(event)
                }
                let center = NotificationCenter.default
                let refilled: @Sendable (Notification) -> Void = { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.borrowsPaste, !self.isTakingPaste, let menu = NSApp.mainMenu else { return }
                        self.takeEditMenuPaste(in: menu)
                    }
                }
                menuObservers = [
                    center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { [weak self] note in
                        MainActor.assumeIsolated {
                            guard let menu = note.object as? NSMenu, menu === NSApp.mainMenu else { return }
                            guard let self, let window = self.window, self.isEnabled, window.isKeyWindow,
                                  self.takesPaste(in: window) else { return }
                            self.borrowsPaste = true
                            self.takeEditMenuPaste(in: menu)
                        }
                    },
                    // SwiftUI fills the Edit menu again as it opens, which gives the item back.
                    center.addObserver(forName: NSMenu.didChangeItemNotification, object: nil, queue: nil, using: refilled),
                    center.addObserver(forName: NSMenu.didAddItemNotification, object: nil, queue: nil, using: refilled),
                    center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: nil) { [weak self] note in
                        MainActor.assumeIsolated {
                            guard let menu = note.object as? NSMenu, menu === NSApp.mainMenu else { return }
                            self?.borrowsPaste = false
                            // The chosen item acts after the menu closes.
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.returnEditMenuPaste() }
                        }
                    },
                ]
            }
        }

        /// The editor switches Paste off for a picture, so for this one menu opening the item points here.
        private func takeEditMenuPaste(in menu: NSMenu) {
            isTakingPaste = true
            defer { isTakingPaste = false }
            if let item = editMenuPaste, item.menu != nil, item.target === self { return }
            guard let item = Self.pasteItem(in: menu) else { return }
            item.target = self
            item.action = #selector(pasteFiles(_:))
            editMenuPaste = item
        }

        private func returnEditMenuPaste() {
            guard let item = editMenuPaste else { return }
            editMenuPaste = nil
            guard item.target === self else { return }
            item.target = nil
            item.action = #selector(NSText.paste(_:))
        }

        private static func pasteItem(in menu: NSMenu) -> NSMenuItem? {
            for item in menu.items {
                if item.action == #selector(NSText.paste(_:)), item.target == nil { return item }
                if let found = item.submenu.flatMap(pasteItem) { return found }
            }
            return nil
        }

        private func takesPaste(in window: NSWindow) -> Bool {
            guard !isHiddenOrHasHiddenAncestor, let editor = window.firstResponder as? NSTextView else { return false }
            return owns(editor) && !editor.hasMarkedText() && NativeRavenFileReader.hasPaste(pasteboard)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func detach() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            menuObservers.forEach(NotificationCenter.default.removeObserver)
            menuObservers = []
            returnEditMenuPaste()
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
            menuObservers.forEach(NotificationCenter.default.removeObserver)
        }

        /// Internal for AppKit event tests.
        func handle(_ event: NSEvent) -> NSEvent? {
            guard isEnabled, let window, event.window === window, !isHiddenOrHasHiddenAncestor else { return event }
            switch event.type {
            case .keyDown:
                guard event.modifierFlags.intersection([.shift, .control, .option, .command]) == .command,
                      event.charactersIgnoringModifiers?.lowercased() == "v",
                      takesPaste(in: window) else { return event }
                if !event.isARepeat { pasteFiles(nil) }
                return nil
            case .rightMouseDown:
                guard let editor = editor(at: event.locationInWindow), NativeRavenFileReader.hasPaste(pasteboard),
                      let menu = menu(for: editor, event: event) else { return event }
                NSMenu.popUpContextMenu(menu, with: event, for: editor)
                return nil
            default: return event
            }
        }

        /// The editor's own menu, with Paste pointed here. The editor would leave it off for a picture.
        func menu(for editor: NSTextView, event: NSEvent) -> NSMenu? {
            guard let menu = editor.menu(for: event)?.copy() as? NSMenu else { return nil }
            if let item = menu.items.first(where: { $0.action == #selector(NSText.paste(_:)) }) {
                item.target = self
                item.action = #selector(pasteFiles(_:))
            } else {
                let item = NSMenuItem(title: "Paste", action: #selector(pasteFiles(_:)), keyEquivalent: "")
                item.target = self
                menu.insertItem(item, at: 0)
            }
            return menu
        }

        func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { isEnabled }

        @objc func pasteFiles(_ sender: Any?) {
            // The key for Paste, pressed in another text box just after the menu closed.
            if let item = editMenuPaste, sender as? NSMenuItem === item,
               window.map({ $0.isKeyWindow && takesPaste(in: $0) }) != true {
                returnEditMenuPaste()
                NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: sender)
                return
            }
            let choices = NativeRavenFileReader.pasted(pasteboard)
            if !choices.isEmpty { paste(choices) }
        }

        private func owns(_ editor: NSTextView) -> Bool {
            guard editor.isEditable, let scroll = editor.enclosingScrollView, scroll.window === window,
                  !scroll.isHiddenOrHasHiddenAncestor else { return false }
            let frame = scroll.convert(scroll.bounds, to: nil)
            return convert(bounds, to: nil).contains(NSPoint(x: frame.midX, y: frame.midY))
        }

        private func editor(at point: NSPoint) -> NSTextView? {
            guard convert(bounds, to: nil).contains(point), let content = window?.contentView,
                  let hit = content.hitTest(content.superview?.convert(point, from: nil) ?? point) else { return nil }
            var view: NSView? = hit
            while let current = view {
                if let editor = (current as? NSTextView) ?? (current as? NSScrollView)?.documentView as? NSTextView {
                    return owns(editor) ? editor : nil
                }
                view = current.superview
            }
            return nil
        }
    }
}
