import AppKit
import SwiftUI

/// The words that tell a person what linked devices can see.
enum NativeLinkedLibraryText {
    static let note = "Your linked devices can now show chats from your shared projects and chats that are not in a project, including older ones. Right-click a project to change whether it is shared."

    /// - Parameter projects: Names of the shared projects, or nil while they are not known yet.
    static func pairing(projects: [String]?) -> String {
        guard let projects else {
            return "This device will see chats that are not in a project, and your shared projects. You can change shared projects later by right-clicking them."
        }
        let names: String
        switch projects.count {
        case 0: return "This device will see chats that are not in a project. No projects are shared."
        case 1: return "This device will see chats that are not in a project, and this shared project: \(projects[0]). You can change shared projects later by right-clicking them."
        case 2: names = "\(projects[0]) and \(projects[1])"
        case 3: names = "\(projects[0]), \(projects[1]), and \(projects[2])"
        default: names = "\(projects[0]), \(projects[1]), and \((projects.count - 2).formatted()) more"
        }
        return "This device will see chats that are not in a project, and these shared projects: \(names). You can change shared projects later by right-clicking them."
    }
}

/// Appears once after an update, when a device is already linked.
struct NativeLinkedLibraryNote: View {
    let host: NativeDeviceLinkHost

    var body: some View {
        FusionMotionPresence(isPresented: host.showsLibraryNote, style: .toast) {
            if host.showsLibraryNote {
                NativeDismissibleNoticeStrip(identity: "linkedLibraryNote", onDismiss: { host.dismissLibraryNote() }) {
                    NativeLinkedLibraryNoteLabel()
                        .onSeen { host.libraryNoteWasSeen() }
                }
            }
        }
    }
}

struct NativeLinkedLibraryNoteLabel: View {
    var body: some View {
        Label(NativeLinkedLibraryText.note, systemImage: "laptopcomputer.and.iphone")
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .padding(10)
            .accessibilityIdentifier("linkedLibrary.note")
    }
}

/// Stays on the pairing sheet from the scan code to the word check. Scanning the code is already a confirmation.
struct NativeLinkedLibraryPairingText: View {
    let host: NativeDeviceLinkHost
    let offerID: String

    var body: some View {
        Text(NativeLinkedLibraryText.pairing(projects: host.sharedProjectNames))
            .foregroundStyle(Spectrum.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("settings.linkedPhones.pairing.library")
            .onSeen { host.pairingTextWasSeen(offerID: offerID) }
            .id(offerID)
    }
}

extension View {
    /// Calls the action once, after the whole view was in front of the person for a second.
    func onSeen(_ action: @escaping @MainActor () -> Void) -> some View {
        background(NativeSeenReporter(action: action).accessibilityHidden(true))
    }
}

private struct NativeSeenReporter: NSViewRepresentable {
    let action: @MainActor () -> Void

    func makeNSView(context: Context) -> NativeSeenView { NativeSeenView(action: action) }
    func updateNSView(_ view: NativeSeenView, context: Context) { view.action = action }
}

/// Being laid out is not enough: the window can be covered, minimized, behind another app or on a locked screen.
@MainActor
final class NativeSeenView: NSView {
    var action: @MainActor () -> Void
    private let isInFront: @MainActor (NSView) -> Bool
    private let wait: @MainActor () async throws -> Void
    private var watching: Task<Void, Never>?
    private var reported = false

    /// - Parameter wait: A quarter of the time that the view must stay in front.
    init(isInFront: @escaping @MainActor (NSView) -> Bool = NativeSeenView.isInFront,
         wait: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .milliseconds(250)) },
         action: @escaping @MainActor () -> Void) {
        self.action = action
        self.isInFront = isInFront
        self.wait = wait
        super.init(frame: .zero)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self)
        watching?.cancel()
        watching = nil
        guard let window else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didChangeOcclusionStateNotification] {
            center.addObserver(self, selector: #selector(windowChanged), name: name, object: window)
        }
        center.addObserver(self, selector: #selector(windowChanged), name: NSApplication.didBecomeActiveNotification, object: nil)
        watch()
    }

    override func layout() {
        super.layout()
        watch()
    }

    @objc private func windowChanged() { watch() }

    /// Runs only while the view is in front. The window's next change starts it again.
    func watch() {
        guard !reported, watching == nil, isInFront(self) else { return }
        watching = Task { [weak self] in
            for _ in 0..<4 {
                guard let wait = self?.wait else { return }
                do { try await wait() } catch { return }
                guard !Task.isCancelled, let self else { return }
                guard self.isInFront(self) else { self.watching = nil; return }
            }
            guard let self, !self.reported else { return }
            self.reported = true
            self.watching = nil
            self.action()
        }
    }

    static func isInFront(_ view: NSView) -> Bool {
        guard NSApp.isActive, let window = view.window, window.isKeyWindow, window.occlusionState.contains(.visible),
              !view.isHiddenOrHasHiddenAncestor, !view.bounds.isEmpty else { return false }
        return view.visibleRect.contains(view.bounds.insetBy(dx: 0.5, dy: 0.5))
    }
}
