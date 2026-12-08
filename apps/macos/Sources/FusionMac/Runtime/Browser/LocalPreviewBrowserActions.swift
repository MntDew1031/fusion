import CryptoKit
import Foundation

extension LocalPreviewSession {
    func browserGovernedTool(_ call: NativeBrowserToolCall, documentID: UUID,
                             for run: NativeBrowserAuthority.Run) async throws -> NativeBrowserToolResult {
        try Task.checkCancellation()
        let arguments = call.arguments
        if call.toolName == "browser_handle_dialog" {
            guard let identifier = arguments.dialogId.flatMap(UUID.init(uuidString:)), let accept = arguments.accept else {
                throw NativeRuntimeError.malformedResponse
            }
            // A native dialog may be blocking the exact operation whose renderer
            // callback still owns authority.pending. Do not start or finish a new
            // DOM ticket merely to deliver this one-shot native decision.
            try await handleBrowserAgentDialog(dialogID: identifier, accept: accept, text: arguments.text,
                documentID: documentID, run: run)
            let permit = try browserAuthority.runPublicationPermit(for: run)
            return NativeBrowserToolResult(success: true,
                output: String(decoding: try actionReceipt(documentID), as: UTF8.self), permit: permit)
        }
        if hasPendingBrowserDialog { throw NativeBrowserDOMEngineError.dialogPending }
        try requireBrowserSnapshot(documentID: documentID, for: run)
        let isRead = call.toolName == "browser_take_screenshot" || call.toolName == "browser_find" ||
            call.toolName == "browser_tabs" && arguments.action == "list"
        let ticket = try browserAuthority.begin(isRead ? .snapshot : .click, for: run, document: documentID,
            actualURL: webView.url, isLoading: webView.isLoading)
        let authority = browserAuthority
        defer { browserDOM.finishAfterActionDrains { authority.finish(ticket) } }
        let data: Data
        var afterDelivery: (@MainActor @Sendable () async -> Void)?
        switch call.toolName {
        case "browser_take_screenshot":
            let image = try await browserDOM.screenshot(expectedURL: ticket.url)
            let capturedAt = Int64(Date().timeIntervalSince1970 * 1_000)
            guard let jpeg = Data(base64Encoded: image.base64) else { throw NativeRuntimeError.malformedResponse }
            let sha256 = SHA256.hash(data: jpeg).map { String(format: "%02x", $0) }.joined()
            let receipt = NativeBrowserScreenshotReceipt(mimeType: image.mimeType, documentId: documentID.uuidString.lowercased(),
                width: image.width, height: image.height, sha256: sha256, capturedAtMilliseconds: capturedAt)
            data = try JSONEncoder().encode(receipt)
        case "browser_resize":
            try await browserDOM.validateRevision(expectedURL: ticket.url)
            try verifyBrowserTicket(ticket)
            guard let width = arguments.width, let height = arguments.height, let resize = performBrowserResize else {
                throw NativeBrowserDOMEngineError.unsupportedControl
            }
            try resize(width, height)
            data = try actionReceipt(documentID)
        case "browser_tabs":
            try await browserDOM.validateRevision(expectedURL: ticket.url)
            try verifyBrowserTicket(ticket)
            guard let action = arguments.action, let tabs = performBrowserTabAction else {
                throw NativeBrowserDOMEngineError.unsupportedControl
            }
            let url = arguments.url.flatMap(URL.init(string:))
            if let url, NativeBrowserAuthority.origin(of: url) != run.grant.origin {
                throw NativeBrowserAuthority.Failure.accessRequired
            }
            let prepared = try tabs(action, arguments.tabId.flatMap(UUID.init(uuidString:)), url)
            let output = prepared.output
            if action == "list" {
                guard output.utf8.count <= 32_768,
                      var value = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any],
                      Set(value.keys) == ["tabs"], let entries = value["tabs"] as? [[String: Any]], entries.count <= 32,
                      entries.filter({ $0["current"] as? Bool == true }).count == 1 else {
                    throw NativeRuntimeError.malformedResponse
                }
                value["status"] = "listed"; value["documentId"] = documentID.uuidString.lowercased()
                data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            } else {
                guard let scheduled = prepared.afterDelivery else { throw NativeRuntimeError.unsafeCapabilities }
                afterDelivery = { [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    do {
                        try self.requireBrowserSnapshot(documentID: documentID, for: run)
                        try await self.browserDOM.validateRevision(expectedURL: ticket.url)
                        let currentPermit = try self.browserAuthority.runPublicationPermit(for: run)
                        guard currentPermit.authorize(), self.isBrowserAgentVisible(),
                              self.browserAuthority.documentID == documentID,
                              self.browserAuthority.documentURL == ticket.url,
                              self.webView.url == ticket.url, !self.webView.isLoading else { return }
                        self.consumeBrowserSnapshot(documentID: documentID, for: run)
                        await scheduled()
                    } catch { return }
                }
                data = try JSONSerialization.data(withJSONObject: ["status": "scheduled",
                    "documentId": documentID.uuidString.lowercased(), "inspectAgain": true,
                    "message": "Tab change queued after this result; new tab needs user access"], options: [.sortedKeys])
            }
        default:
            let action: String
            switch call.toolName {
            case "browser_drag": action = "drag"
            case "browser_fill_form": action = "fillForm"
            case "browser_find": action = "find"
            case "browser_hover": action = "hover"
            case "browser_press_key": action = "pressKey"
            case "browser_type": action = "type"
            case "browser_mouse_wheel": action = "wheel"
            default: throw NativeRuntimeError.unsafeCapabilities
            }
            if !isRead {
                try await browserDOM.validateRevision(expectedURL: ticket.url)
                try verifyBrowserTicket(ticket)
                try beginBrowserAgentTransferSource(for: ticket)
            }
            let result = try await browserDOM.governedAction(action, ref: arguments.ref,
                targetRef: arguments.targetRef, text: arguments.text, fields: arguments.fields,
                key: arguments.key, submit: arguments.submit ?? false, mode: arguments.mode ?? "replace", deltaX: arguments.deltaX ?? 0, deltaY: arguments.deltaY ?? 0, expectedURL: ticket.url)
            if action == "type", let length = result.finalValueLength, let mode = result.mode {
                data = try JSONSerialization.data(withJSONObject: ["status": "submitted",
                    "documentId": documentID.uuidString.lowercased(), "inspectAgain": true,
                    "finalValueLength": length, "mode": mode], options: [.sortedKeys])
            } else {
                data = try actionReceipt(documentID, status: action == "find" ? (result.matched ? "matched" : "notFound") : "submitted")
            }
        }
        try Task.checkCancellation()
        guard browserAuthority.mayPublish(ticket, actualURL: webView.url, isLoading: webView.isLoading) else {
            throw NativeBrowserAuthority.Failure.staleDocument
        }
        let permit = try browserAuthority.publicationPermit(for: ticket)
        if !isRead && afterDelivery == nil { consumeBrowserSnapshot(documentID: documentID, for: run) }
        return NativeBrowserToolResult(success: true, output: String(decoding: data, as: UTF8.self), permit: permit, afterDelivery: afterDelivery)
    }

    private func verifyBrowserTicket(_ ticket: NativeBrowserAuthority.Operation) throws {
        try Task.checkCancellation()
        guard browserAuthority.pending == ticket, browserAuthority.documentID == ticket.documentID,
              browserAuthority.documentURL == ticket.url, webView.url == ticket.url, !webView.isLoading,
              browserAuthority.mayPublish(ticket, actualURL: webView.url, isLoading: webView.isLoading) else {
            throw NativeBrowserAuthority.Failure.staleDocument
        }
    }

    private func actionReceipt(_ documentID: UUID, status: String = "submitted") throws -> Data {
        try JSONSerialization.data(withJSONObject: ["status": status,
            "documentId": documentID.uuidString.lowercased(), "inspectAgain": true], options: [.sortedKeys])
    }
}
