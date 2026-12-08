import AppKit

@MainActor
enum BrowserDecisionAlert {
    static func configure(_ alert: NSAlert, allow: String, deny: String) {
        alert.addButton(withTitle: allow).keyEquivalent = ""
        let denied = alert.addButton(withTitle: deny)
        denied.keyEquivalent = "\r"
        alert.window.defaultButtonCell = denied.cell as? NSButtonCell
    }

    static func beginSheet(_ alert: NSAlert, for parent: NSWindow,
                           completion: @escaping (NSApplication.ModalResponse) -> Void) {
        let sheet = alert.window
        let escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard shouldDenyEscape(keyCode: event.keyCode, eventWindow: event.window, sheet: sheet) else {
                return event
            }
            parent.endSheet(sheet, returnCode: .alertSecondButtonReturn)
            return nil
        }
        alert.beginSheetModal(for: parent) { response in
            if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
            completion(response)
        }
    }

    static func shouldDenyEscape(keyCode: UInt16, eventWindow: NSWindow?, sheet: NSWindow) -> Bool {
        keyCode == 53 && eventWindow === sheet
    }
}
