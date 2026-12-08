import AppKit
import Foundation

@MainActor
protocol ProjectSourceSaveFolderPicking: AnyObject {
    var isAvailable: Bool { get }
    func chooseFolder(sourceName: String, projectName: String) async -> URL?
    func cancel()
    func attach(window: NSWindow)
}

extension ProjectSourceSaveFolderPicking { func attach(window: NSWindow) {} }

/// One retained, directory-only sheet bound to the exact workspace window.
/// A panel URL is passed verbatim to the sealed write-selection request.
@MainActor
final class ProjectSourceSaveFolderPicker: ProjectSourceSaveFolderPicking {
    private weak var window: NSWindow?
    private var panel: NSOpenPanel?
    var isAvailable: Bool { window != nil && panel == nil }
    func attach(window: NSWindow) { self.window = window }

    func chooseFolder(sourceName: String, projectName: String) async -> URL? {
        guard let window, panel == nil else { return nil }
        let panel = NSOpenPanel()
        self.panel = panel
        panel.title = "Save \(sourceName)"
        panel.message = "Choose the exact project folder \(projectName) to save \(sourceName)."
        panel.prompt = "Save File"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        panel.treatsFilePackagesAsDirectories = false
        return await withCheckedContinuation { continuation in
            panel.beginSheetModal(for: window) { [weak self, weak panel] response in
                MainActor.assumeIsolated {
                    guard let self, let panel, self.panel === panel else {
                        continuation.resume(returning: nil); return
                    }
                    self.panel = nil
                    continuation.resume(returning: response == .OK && panel.urls.count == 1 ? panel.urls.first : nil)
                }
            }
        }
    }
    func cancel() { panel?.cancel(nil) }
}
