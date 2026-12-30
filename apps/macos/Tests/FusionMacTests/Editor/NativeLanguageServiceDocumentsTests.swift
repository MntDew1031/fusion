import AppKit
import Foundation
import FusionCore
import FusionLanguageServiceProtocol
import XCTest
@testable import FusionMac

/// Controller tests use native supplied editor text and decoded protocol JSON,
/// but no project filesystem, helper process, or UI event injection.
@MainActor
final class NativeLanguageServiceDocumentsTests: XCTestCase {
    func testDiagnosticNavigationUsesCurrentReportWithoutEditingTextOrUndo() async throws {
        let editor = try editor("😀 bad")
        defer { editor.dispose() }
        let session = try DocumentSessionFake()
        session.enqueue(.diagnostics([.init(message: "Problem", severity: .error, offset: 5, length: 3)]), for: .diagnostics)
        let subject = NativeLanguageServiceDocuments(session: session, isCurrent: { true })
        let id = try subject.attach(editor, relativePath: try path("Problems.swift"))
        await wait { subject.diagnostics(id) != nil }
        let report = try XCTUnwrap(subject.diagnostics(id))
        let revision = editor.document.revision, text = editor.document.text
        XCTAssertTrue(subject.selectDiagnostic(id, reportID: report.id, itemIndex: 0))
        XCTAssertEqual(editor.selectedRange, NSRange(location: 3, length: 3))
        XCTAssertEqual(editor.document.revision, revision)
        XCTAssertEqual(editor.document.text, text)
        XCTAssertFalse(editor.undo())
        XCTAssertFalse(subject.selectDiagnostic(id, reportID: UUID(), itemIndex: 0))
        XCTAssertFalse(subject.selectDiagnostic(id, reportID: report.id, itemIndex: -1))
        XCTAssertFalse(subject.selectDiagnostic(id, reportID: report.id, itemIndex: 1))
        subject.close(); await wait { subject.isSettled }
    }

    func testDiagnosticNavigationRejectsStaleRevisionSuspensionAndDetachedDocument() async throws {
        let editor = try editor("bad")
        defer { editor.dispose() }
        let session = try DocumentSessionFake()
        session.enqueue(.diagnostics([.init(message: "Problem", severity: .warning, offset: 0, length: 3)]), for: .diagnostics)
        let subject = NativeLanguageServiceDocuments(session: session, isCurrent: { true })
        let id = try subject.attach(editor, relativePath: try path("Problems.swift"))
        await wait { subject.diagnostics(id) != nil }
        let report = try XCTUnwrap(subject.diagnostics(id))
        editor.suspendEditing(true)
        XCTAssertFalse(subject.selectDiagnostic(id, reportID: report.id, itemIndex: 0))
        editor.suspendEditing(false)
        try editor.replaceText("fixed")
        let selection = editor.selectedRange
        XCTAssertFalse(subject.selectDiagnostic(id, reportID: report.id, itemIndex: 0))
        XCTAssertEqual(editor.selectedRange, selection)
        XCTAssertTrue(editor.undo())
        XCTAssertEqual(editor.document.text, "bad")
        XCTAssertFalse(subject.selectDiagnostic(id, reportID: report.id, itemIndex: 0), "Undo cannot revive the old report revision")
        subject.detach(id)
        XCTAssertFalse(subject.selectDiagnostic(id, reportID: report.id, itemIndex: 0))
        subject.close(); await wait { subject.isSettled }
    }

    func testSuppliedUnsavedTextDrivesOpenAndLatestChange() async throws {
        let editor = try editor("let draft = 1")
        let session = try DocumentSessionFake()
        let subject = NativeLanguageServiceDocuments(session: session, isCurrent: { true })
        let id = try subject.attach(editor, relativePath: try path("Draft.swift"))
        defer { editor.dispose() }

        await wait { session.submissions().contains(where: { $0.command.method == .open }) }
        let open = try XCTUnwrap(session.submissions().first(where: { $0.command.method == .open }))
        XCTAssertEqual(open.command.relativePath, "Draft.swift")
        XCTAssertEqual(open.command.text, "let draft = 1")

        try editor.replaceText("let draft = 2")
        await wait { session.submissions().contains(where: { $0.command.method == .change }) }
        let change = try XCTUnwrap(session.submissions().first(where: { $0.command.method == .change }))
        XCTAssertEqual(change.command.text, "let draft = 2")
        XCTAssertEqual(change.command.relativePath, nil)

        subject.close()
        await wait { subject.isSettled }
        XCTAssertEqual(session.maximumPending, 1)
        XCTAssertEqual(subject.state(id), .unavailable(.unavailable))
    }

    func testRapidEditsDuringHeldOpenCoalesceToLatestTextWithOneInflightRequest() async throws {
        let editor = try editor("let value = 0")
        let session = try DocumentSessionFake()
        session.holdNext(.open)
        let subject = NativeLanguageServiceDocuments(session: session, isCurrent: { true })
        _ = try subject.attach(editor, relativePath: try path("Rapid.swift"))
        defer { editor.dispose() }

        await wait { session.submissions().contains(where: { $0.command.method == .open }) }
        let open = try XCTUnwrap(session.submissions().first(where: { $0.command.method == .open }))
        try editor.replaceText("let value = 1")
        try editor.replaceText("let value = 2")
        try session.release(open.id)

        await wait { session.submissions().contains(where: { $0.command.method == .change }) }
        let changes = session.submissions().filter { $0.command.method == .change }
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes[0].command.text, "let value = 2")
        XCTAssertEqual(session.maximumPending, 1)

        subject.close()
        await wait { subject.isSettled }
    }

    func testLatestCompletionIntentWinsAcrossSelectionABA() async throws {
        let editor = try editor("value")
        let session = try DocumentSessionFake()
        session.enqueue(.completion(label: "stale"), for: .completion)
        session.holdNext(.completion)
        let subject = NativeLanguageServiceDocuments(session: session, isCurrent: { true })
        let id = try subject.attach(editor, relativePath: try path("Completion.swift"))
        defer { editor.dispose() }

        await wait { subject.diagnostics(id) != nil }
        try editor.select(range: NSRange(location: 5, length: 0))
        XCTAssertTrue(subject.requestCompletion(id))
        await wait { session.submissions().filter({ $0.command.method == .completion }).count == 1 }
        let stale = try XCTUnwrap(session.submissions().first(where: { $0.command.method == .completion }))

        try editor.select(range: NSRange(location: 0, length: 0))
        try editor.select(range: NSRange(location: 5, length: 0))
        XCTAssertTrue(subject.requestCompletion(id))
        try session.release(stale.id)

        await wait { session.submissions().filter({ $0.command.method == .completion }).count == 2 }
        await wait { subject.completions(id)?.items.first?.label == "value" }
        XCTAssertEqual(subject.completions(id)?.items.map(\.label), ["value"])
        XCTAssertEqual(session.maximumPending, 1)

        subject.close()
        await wait { subject.isSettled }
    }

    func testEmptyDiagnosticsClearsButErrorAndInvalidRangeNeverPublishCleanReport() async throws {
        let editor = try self.editor("let value = 1")
        let session = try DocumentSessionFake()
        session.enqueue(.diagnostics([.init(message: "first", severity: .warning, offset: 0, length: 3)]), for: .diagnostics)
        session.enqueue(.diagnostics([]), for: .diagnostics)
        let subject = NativeLanguageServiceDocuments(session: session, isCurrent: { true })
        let id = try subject.attach(editor, relativePath: try path("Diagnostics.swift"))
        defer { editor.dispose() }

        await wait { subject.diagnostics(id)?.items.map(\.message) == ["first"] }
        try editor.replaceText("let value = 2")
        await wait { subject.diagnostics(id)?.items.isEmpty == true }
        XCTAssertEqual(subject.state(id), .ready)
        subject.close()
        await wait { subject.isSettled }

        for plan in [
            DocumentSessionFake.Plan.error,
            .diagnostics([.init(message: "inside scalar", severity: .error, offset: 1, length: 1)]),
        ] {
            let invalidEditor = try self.editor("😀")
            let invalidSession = try DocumentSessionFake()
            invalidSession.enqueue(plan, for: .diagnostics)
            let invalidSubject = NativeLanguageServiceDocuments(session: invalidSession, isCurrent: { true })
            let invalidID = try invalidSubject.attach(invalidEditor, relativePath: try path("Invalid.swift"))
            await wait { invalidSession.cancelCount > 0 }
            XCTAssertNil(invalidSubject.diagnostics(invalidID))
            XCTAssertNotEqual(invalidSubject.state(invalidID), .ready)
            invalidSubject.close()
            await wait { invalidSubject.isSettled }
            invalidEditor.dispose()
        }
    }

    func testFairRoutingAndDocumentPathLimits() async throws {
        let session = try DocumentSessionFake()
        let subject = NativeLanguageServiceDocuments(session: session, isCurrent: { true })
        var editors: [NativeEditorSession] = []
        defer { editors.forEach { $0.dispose() } }

        let first = try editor("first"), second = try editor("second")
        editors += [first, second]
        _ = try subject.attach(first, relativePath: try path("First.swift"))
        _ = try subject.attach(second, relativePath: try path("Second.swift"))
        let duplicate = try editor("duplicate")
        defer { duplicate.dispose() }
        XCTAssertThrowsError(try subject.attach(duplicate, relativePath: try path("First.swift"))) {
            XCTAssertEqual($0 as? NativeLanguageServiceDocuments.Failure, .duplicatePath)
        }

        for index in 3...8 {
            let editor = try self.editor("file \(index)")
            editors.append(editor)
            _ = try subject.attach(editor, relativePath: try path("File\(index).swift"))
        }
        let ninth = try editor("ninth")
        defer { ninth.dispose() }
        XCTAssertThrowsError(try subject.attach(ninth, relativePath: try path("Ninth.swift"))) {
            XCTAssertEqual($0 as? NativeLanguageServiceDocuments.Failure, .documentLimit)
        }

        await wait { session.submissions().filter({ $0.command.method == .open }).count >= 2 }
        let opens = session.submissions().filter { $0.command.method == .open }
        XCTAssertEqual(opens.prefix(2).map { $0.command.relativePath }, ["First.swift", "Second.swift"])

        subject.close()
        await wait { subject.isSettled }
    }

    func testSourceBackedEditorOutsideSessionSelectionIsRejectedBeforeOpen() async throws {
        let session = try DocumentSessionFake()
        let mismatchedSource = try source(
            profileID: session.selection.profileID,
            windowID: UUID(),
            grantID: session.selection.grantID,
            grantRevision: session.selection.grantRevision,
            rootIdentity: session.selection.rootIdentity,
            path: "Outside.swift",
            fileIdentity: try ProjectFileIdentity(bytes: Data([2]))
        )
        let editor = NativeEditorSession(document: EditorDocument(
            source: mismatchedSource,
            baseline: try EditorTextCodec.decode(Data("let outside = true".utf8))
        ))
        defer { editor.dispose() }
        let subject = NativeLanguageServiceDocuments(session: session, isCurrent: { true })

        XCTAssertThrowsError(try subject.attach(editor, relativePath: try path("Outside.swift"))) {
            XCTAssertEqual($0 as? NativeLanguageServiceDocuments.Failure, .wrongProject)
        }
        XCTAssertFalse(session.submissions().contains(where: { $0.command.method == .open }))
        subject.close()
        await wait { subject.isSettled }
    }

    func testAdoptingMatchingCreatedSourceRebindsWireWithoutChangingRevisionOrPublishingOldCompletion() async throws {
        let editor = try self.editor("let saved = 1")
        let session = try DocumentSessionFake()
        session.holdNext(.completion)
        let subject = NativeLanguageServiceDocuments(session: session, isCurrent: { true })
        let id = try subject.attach(editor, relativePath: try path("Draft.swift"))
        defer { editor.dispose() }

        await wait { subject.diagnostics(id) != nil }
        let oldOpen = try XCTUnwrap(session.submissions().first(where: { $0.command.method == .open }))
        let oldWireID = try XCTUnwrap(oldOpen.command.documentID)
        let revision = editor.document.revision
        try editor.select(range: NSRange(location: (editor.document.text as NSString).length, length: 0))
        XCTAssertTrue(subject.requestCompletion(id))
        await wait { session.submissions().contains(where: { $0.command.method == .completion }) }
        let heldCompletion = try XCTUnwrap(session.submissions().first(where: { $0.command.method == .completion }))

        let savedSource = try source(
            profileID: session.selection.profileID,
            windowID: session.selection.windowID,
            grantID: session.selection.grantID,
            grantRevision: session.selection.grantRevision,
            rootIdentity: session.selection.rootIdentity,
            path: "Saved.swift",
            fileIdentity: try ProjectFileIdentity(bytes: Data([3]))
        )
        XCTAssertTrue(editor.adoptCreatedSource(
            documentID: editor.document.id,
            submitted: try EditorTextCodec.decode(Data(editor.document.text.utf8)),
            source: savedSource
        ))
        XCTAssertEqual(editor.document.revision, revision)
        try session.release(heldCompletion.id)

        await wait { session.submissions().contains(where: { $0.command.method == .close }) }
        let close = try XCTUnwrap(session.submissions().first(where: { $0.command.method == .close }))
        XCTAssertEqual(close.command.documentID, oldWireID)
        await wait { session.submissions().filter({ $0.command.method == .open }).count == 2 }
        let savedOpen = try XCTUnwrap(session.submissions().filter({ $0.command.method == .open }).last)
        XCTAssertEqual(savedOpen.command.relativePath, "Saved.swift")
        XCTAssertNotEqual(savedOpen.command.documentID, oldWireID)
        XCTAssertNil(subject.completions(id))
        await wait { subject.diagnostics(id) != nil }
        XCTAssertEqual(subject.state(id), .ready)

        subject.close()
        await wait { subject.isSettled }
    }

    func testDetachDuringHeldOpenDefersCloseUntilOpenAcknowledges() async throws {
        let editor = try self.editor("let value = 1")
        let session = try DocumentSessionFake()
        session.holdNext(.open)
        let subject = NativeLanguageServiceDocuments(session: session, isCurrent: { true })
        let id = try subject.attach(editor, relativePath: try path("Detach.swift"))
        defer { editor.dispose() }

        await wait { session.submissions().contains(where: { $0.command.method == .open }) }
        let open = try XCTUnwrap(session.submissions().first(where: { $0.command.method == .open }))
        subject.detach(id)
        XCTAssertFalse(session.submissions().contains(where: { $0.command.method == .close }))
        try session.release(open.id)

        await wait { session.submissions().contains(where: { $0.command.method == .close }) }
        let methods = session.submissions().map(\.command.method)
        XCTAssertLessThan(try XCTUnwrap(methods.firstIndex(of: .open)), try XCTUnwrap(methods.firstIndex(of: .close)))
        subject.close()
        await wait { subject.isSettled }
    }

    func testCurrentSessionLossHidesReportsAndCompositionOrSuspensionSuppressesRequests() async throws {
        let editor = try self.editor("value")
        let session = try DocumentSessionFake()
        let current = CurrentFlag()
        let subject = NativeLanguageServiceDocuments(session: session, isCurrent: { current.value })
        let id = try subject.attach(editor, relativePath: try path("State.swift"))
        let host = NativeEditorMountView()
        host.bind(editor)
        defer { host.unbind(); editor.dispose() }

        await wait { subject.diagnostics(id) != nil }
        current.value = false
        XCTAssertNil(subject.diagnostics(id))
        XCTAssertNil(subject.completions(id))
        XCTAssertEqual(subject.state(id), .unavailable(.unavailable))
        subject.close()
        await wait { subject.isSettled }

        let compositionEditor = try self.editor("value")
        let compositionSession = try DocumentSessionFake()
        let compositionSubject = NativeLanguageServiceDocuments(session: compositionSession, isCurrent: { true })
        let compositionID = try compositionSubject.attach(compositionEditor, relativePath: try path("Composition.swift"))
        let compositionHost = NativeEditorMountView()
        compositionHost.bind(compositionEditor)
        defer { compositionHost.unbind(); compositionEditor.dispose() }
        await wait { compositionSubject.diagnostics(compositionID) != nil }
        let text = try nativeText(in: compositionHost)
        let count = compositionSession.submissions().count
        text.setMarkedText("仮", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 5))
        XCTAssertTrue(compositionEditor.isComposing)
        XCTAssertFalse(compositionSubject.requestCompletion(compositionID))
        compositionEditor.suspendEditing(true)
        XCTAssertFalse(compositionEditor.permitsLanguageServiceRequests)
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(compositionSession.submissions().count, count)
        compositionSubject.close()
        await wait { compositionSubject.isSettled }
    }

    func testNativeCompleteCommandShowsPopupAndClickAppliesWithUndo() async throws {
        _ = NSApplication.shared
        let previousPolicy = NSApp.activationPolicy()
        XCTAssertTrue(NSApp.setActivationPolicy(.regular))
        NSApp.activate(ignoringOtherApps: true)
        defer { _ = NSApp.setActivationPolicy(previousPolicy) }
        let editor = try self.editor("😀abcd")
        let other = try self.editor("other")
        let session = try DocumentSessionFake()
        session.enqueue(.completionPayload(label: "replace", insertText: "W", replaceOffset: 4, replaceLength: 4,
                                           placeholders: []), for: .completion)
        let current = CurrentFlag()
        let subject = NativeLanguageServiceDocuments(session: session, isCurrent: { current.value })
        let id = try subject.attach(editor, relativePath: try path("Popup.swift"))
        let otherID = try subject.attach(other, relativePath: try path("Other.swift"))
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let host = NativeEditorMountView(frame: root.bounds)
        root.addSubview(host); host.bind(editor)
        let window = NSWindow(contentRect: root.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = root
        window.makeKeyAndOrderFront(nil)
        let text = try XCTUnwrap((host.subviews.first as? NSScrollView)?.documentView as? NSTextView)
        XCTAssertTrue(window.makeFirstResponder(text))
        await activate(window)
        defer {
            _ = editor.bindLanguageService(nil, documentID: nil)
            host.unbind(); editor.dispose(); other.dispose(); window.close(); subject.close()
        }
        await wait { subject.diagnostics(id) != nil }
        XCTAssertFalse(editor.bindLanguageService(subject, documentID: otherID), "A different editor's report cannot be bound")
        XCTAssertTrue(editor.bindLanguageService(subject, documentID: id))
        try editor.select(range: NSRange(location: 6, length: 0))
        text.complete(nil)
        func panel() -> NSView? { root.subviews.first { $0.identifier?.rawValue == "FusionCompletionPopup" } }
        await wait { panel() != nil }
        let popup = try XCTUnwrap(panel())
        let table = try XCTUnwrap(popup.subviews.compactMap { $0 as? NSScrollView }.first?.documentView as? NSTableView)
        XCTAssertTrue(window.firstResponder === text)
        let point = table.convert(NSPoint(x: 10, y: table.rect(ofRow: 0).midY), to: nil)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1))
        table.mouseDown(with: click)
        XCTAssertEqual(editor.document.text, "😀W")
        XCTAssertNil(panel())
        XCTAssertTrue(editor.undo()); XCTAssertEqual(editor.document.text, "😀abcd")

        try editor.select(range: NSRange(location: 6, length: 0))
        text.complete(nil); await wait { panel() != nil }
        try editor.select(range: NSRange(location: 0, length: 0))
        XCTAssertNil(panel(), "Native selection changes dismiss synchronously")
        text.complete(nil); await wait { panel() != nil }
        current.value = false
        await wait { panel() == nil }
        XCTAssertEqual(editor.document.text, "😀abcd")
        subject.close(); await wait { subject.isSettled }
    }

    func testPendingNativeCompletionCannotReturnAfterWindowFocusLossAndRestoration() async throws {
        _ = NSApplication.shared
        let previousPolicy = NSApp.activationPolicy()
        XCTAssertTrue(NSApp.setActivationPolicy(.regular))
        NSApp.activate(ignoringOtherApps: true)
        defer { _ = NSApp.setActivationPolicy(previousPolicy) }
        let editor = try self.editor("value")
        let session = try DocumentSessionFake()
        let subject = NativeLanguageServiceDocuments(session: session, isCurrent: { true })
        let id = try subject.attach(editor, relativePath: try path("Focus.swift"))
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        let host = NativeEditorMountView(frame: root.bounds)
        root.addSubview(host); host.bind(editor)
        let window = NSWindow(contentRect: root.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        let other = NSWindow(contentRect: root.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; other.isReleasedWhenClosed = false
        window.contentView = root; window.makeKeyAndOrderFront(nil)
        let text = try XCTUnwrap((host.subviews.first as? NSScrollView)?.documentView as? NSTextView)
        XCTAssertTrue(window.makeFirstResponder(text))
        await activate(window)
        XCTAssertTrue(window.isKeyWindow)
        defer {
            _ = editor.bindLanguageService(nil, documentID: nil)
            host.unbind(); editor.dispose(); window.close(); other.close(); subject.close()
        }
        await wait { subject.diagnostics(id) != nil }
        XCTAssertTrue(editor.bindLanguageService(subject, documentID: id))
        try editor.select(range: NSRange(location: 5, length: 0))
        session.holdNext(.completion)
        text.complete(nil)
        await wait { session.submissions().contains { $0.command.method == .completion } }
        let held = try XCTUnwrap(session.submissions().last { $0.command.method == .completion })
        let generation = editor.languageServiceGeneration
        other.makeKeyAndOrderFront(nil)
        await activate(other)
        XCTAssertTrue(other.isKeyWindow)
        XCTAssertFalse(window.isKeyWindow)
        XCTAssertTrue(window.firstResponder === text, "Inactive windows can retain their editor responder")
        XCTAssertGreaterThan(editor.languageServiceGeneration, generation, "Key loss invalidates the pending invocation synchronously")
        window.makeKeyAndOrderFront(nil)
        await activate(window)
        XCTAssertTrue(window.isKeyWindow); XCTAssertTrue(window.firstResponder === text)
        try session.release(held.id)
        await wait { session.pendingCount == 0 }
        try await Task.sleep(for: .milliseconds(100))
        func panel() -> NSView? { root.subviews.first { $0.identifier?.rawValue == "FusionCompletionPopup" } }
        XCTAssertNil(panel(), "Returning to the same editor must not revive its pre-focus-loss request")
        XCTAssertNil(subject.completions(id))
        XCTAssertEqual(editor.document.text, "value")

        text.complete(nil)
        await wait { panel() != nil }
        XCTAssertNotNil(panel(), "A fresh invocation after restoring focus remains usable")
        _ = editor.bindLanguageService(nil, documentID: nil)
        subject.close(); await wait { subject.isSettled }
    }

    func testApplyCompletionRequiresCurrentReportIdentityIndexAndSingleUse() async throws {
        let editor = try self.editor("😀abcd")
        let session = try DocumentSessionFake()
        session.enqueue(.completionPayload(label: "replace", insertText: "W", replaceOffset: 4, replaceLength: 4,
                                           placeholders: []), for: .completion)
        let subject = NativeLanguageServiceDocuments(session: session, isCurrent: { true })
        let id = try subject.attach(editor, relativePath: try path("Apply.swift"))
        defer { editor.dispose() }

        await wait { subject.diagnostics(id) != nil }
        try editor.select(range: NSRange(location: 6, length: 0))
        XCTAssertTrue(subject.requestCompletion(id))
        await wait { subject.completions(id)?.items.first?.label == "replace" }
        let report = try XCTUnwrap(subject.completions(id))
        let revision = editor.document.revision
        XCTAssertFalse(subject.applyCompletion(id, reportID: UUID(), itemIndex: 0))
        XCTAssertFalse(subject.applyCompletion(id, reportID: report.id, itemIndex: 1))
        XCTAssertEqual(editor.document.text, "😀abcd")

        XCTAssertTrue(subject.applyCompletion(id, reportID: report.id, itemIndex: 0))
        XCTAssertEqual(editor.document.text, "😀W")
        XCTAssertEqual(editor.document.revision, revision + 1)
        XCTAssertFalse(subject.applyCompletion(id, reportID: report.id, itemIndex: 0))
        XCTAssertEqual(editor.document.text, "😀W")
        XCTAssertTrue(editor.undo())
        XCTAssertEqual(editor.document.text, "😀abcd")

        subject.close(); await wait { subject.isSettled }
    }

    func testApplyCompletionRejectsStaleSelectionTextAndDetachedDocument() async throws {
        let editor = try self.editor("😀abcd")
        let session = try DocumentSessionFake()
        session.enqueue(.completionPayload(label: "replace", insertText: "W", replaceOffset: 4, replaceLength: 4,
                                           placeholders: []), for: .completion)
        let subject = NativeLanguageServiceDocuments(session: session, isCurrent: { true })
        let id = try subject.attach(editor, relativePath: try path("Stale.swift"))
        defer { editor.dispose() }

        await wait { subject.diagnostics(id) != nil }
        try editor.select(range: NSRange(location: 6, length: 0))
        XCTAssertTrue(subject.requestCompletion(id))
        await wait { subject.completions(id) != nil }
        let report = try XCTUnwrap(subject.completions(id))
        try editor.select(range: NSRange(location: 0, length: 0))
        XCTAssertFalse(subject.applyCompletion(id, reportID: report.id, itemIndex: 0))
        XCTAssertEqual(editor.document.text, "😀abcd")

        try editor.select(range: NSRange(location: 6, length: 0))
        XCTAssertFalse(subject.applyCompletion(id, reportID: report.id, itemIndex: 0),
                       "Restoring the cursor must not revive the old generation")
        XCTAssertTrue(subject.requestCompletion(id))
        await wait { subject.completions(id) != nil }
        let changed = try XCTUnwrap(subject.completions(id))
        try editor.replaceText("😀changed")
        XCTAssertFalse(subject.applyCompletion(id, reportID: changed.id, itemIndex: 0))
        XCTAssertEqual(editor.document.text, "😀changed")

        subject.detach(id)
        XCTAssertFalse(subject.applyCompletion(id, reportID: changed.id, itemIndex: 0))
        subject.close(); await wait { subject.isSettled }
    }

    func testApplyCompletionRejectsFreshReportAfterCurrentSessionLoss() async throws {
        let editor = try self.editor("😀abcd")
        let session = try DocumentSessionFake()
        session.enqueue(.completionPayload(label: "replace", insertText: "W", replaceOffset: 4, replaceLength: 4,
                                           placeholders: []), for: .completion)
        let current = CurrentFlag()
        let subject = NativeLanguageServiceDocuments(session: session, isCurrent: { current.value })
        let id = try subject.attach(editor, relativePath: try path("Current.swift"))
        defer { editor.dispose() }

        await wait { subject.diagnostics(id) != nil }
        try editor.select(range: NSRange(location: 6, length: 0))
        XCTAssertTrue(subject.requestCompletion(id))
        await wait { subject.completions(id) != nil }
        let report = try XCTUnwrap(subject.completions(id))
        current.value = false
        XCTAssertFalse(subject.applyCompletion(id, reportID: report.id, itemIndex: 0))
        XCTAssertEqual(editor.document.text, "😀abcd")
        subject.close(); await wait { subject.isSettled }
    }

    func testOversizedReportIsUnavailableAndNewRevisionCanRecover() async throws {
        let editor = try self.editor("value")
        defer { editor.dispose() }
        let session = try DocumentSessionFake()
        session.enqueue(.diagnostics((0..<40).map { _ in
            .init(message: String(repeating: "x", count: 8192), severity: .warning, offset: 0, length: 0)
        }), for: .diagnostics)
        let subject = NativeLanguageServiceDocuments(session: session, isCurrent: { true })
        let id = try subject.attach(editor, relativePath: try path("Budget.swift"))
        await wait { subject.state(id) == .unavailable(.resultLimit) }
        XCTAssertNil(subject.diagnostics(id), "A rejected report must not become a clean file")
        XCTAssertEqual(session.cancelCount, 0, "A bounded valid result need not destroy the helper")
        try editor.replaceText("new value")
        await wait { subject.diagnostics(id)?.items.isEmpty == true }
        XCTAssertEqual(subject.state(id), .ready)
        subject.close(); await wait { subject.isSettled }
    }

    private func activate(_ window: NSWindow) async {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !window.isKeyWindow, ContinuousClock.now < deadline {
            for _ in 0..<64 {
                guard let event = NSApp.nextEvent(matching: [.appKitDefined, .applicationDefined, .systemDefined], until: Date(), inMode: .default, dequeue: true) else { break }
                NSApp.sendEvent(event)
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(window.isKeyWindow, "Native activation active=\(NSApp.isActive) policy=\(NSApp.activationPolicy().rawValue) canKey=\(window.canBecomeKey) visible=\(window.isVisible)")
    }

    private func editor(_ text: String) throws -> NativeEditorSession {
        NativeEditorSession(document: EditorDocument(baseline: try EditorTextCodec.decode(Data(text.utf8))))
    }

    private func path(_ name: String) throws -> ProjectRelativePath {
        try ProjectRelativePath(components: [ProjectRawName(bytes: Data(name.utf8))])
    }

    private func source(
        profileID: LocalProfileID,
        windowID: UUID,
        grantID: ProjectGrantID,
        grantRevision: UInt64,
        rootIdentity: ProjectFileIdentity,
        path: String,
        fileIdentity: ProjectFileIdentity
    ) throws -> EditorSourceBinding {
        try EditorSourceBinding(
            profileID: profileID,
            windowID: windowID,
            paneID: UUID(),
            grantID: grantID,
            grantRevision: grantRevision,
            authorityEpoch: UUID(),
            rootIdentity: rootIdentity,
            relativePath: try self.path(path),
            fileIdentity: fileIdentity
        )
    }

    private func nativeText(in host: NativeEditorMountView) throws -> NSTextView {
        let scroll = try XCTUnwrap(host.subviews.first as? NSScrollView)
        return try XCTUnwrap(scroll.documentView as? NSTextView)
    }

    private func wait(
        timeout: Duration = .seconds(2),
        until condition: @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for language-service document controller", file: file, line: line)
    }
}

@MainActor
private final class CurrentFlag {
    var value = true
}

private final class DocumentSessionFake: NativeLanguageServiceSession, @unchecked Sendable {
    struct Diagnostic: Sendable {
        let message: String
        let severity: FusionLanguageServiceResponse.Severity
        let offset: Int
        let length: Int
    }

    struct Placeholder: Sendable {
        let offset: Int
        let length: Int
    }

    enum Plan: Sendable {
        case automatic
        case error
        case completion(label: String)
        case completionPayload(label: String, insertText: String, replaceOffset: Int, replaceLength: Int,
                               placeholders: [Placeholder])
        case diagnostics([Diagnostic])
    }

    struct Submission: Sendable {
        let id: UInt64
        let command: NativeLanguageServiceConnection.Command
    }

    private struct Pending {
        let request: FusionLanguageServiceRequest
        let plan: Plan
    }

    let selection: ProjectSelectionContext
    private let lock = NSLock()
    private var value: NativeLanguageServiceSessionState = .ready
    private var nextID: UInt64 = 1
    private var queuedPlans: [FusionLanguageServiceRequest.Method: [Plan]] = [:]
    private var holdCounts: [FusionLanguageServiceRequest.Method: Int] = [:]
    private var pending: [UInt64: Pending] = [:]
    private var results: [UInt64: NativeLanguageServiceConnection.Outcome] = [:]
    private var recorded: [Submission] = []
    private var highestPending = 0
    private var cancellationCount = 0

    init() throws {
        selection = ProjectSelectionContext(
            requestID: UUID(), windowID: UUID(), profileID: LocalProfileID(), grantID: ProjectGrantID(),
            grantRevision: 1, rootIdentity: try ProjectFileIdentity(bytes: Data([1])),
            displayName: "fixture", persistence: .sessionOnly
        )
    }

    var state: NativeLanguageServiceSessionState { lock.withLock { value } }
    var maximumPending: Int { lock.withLock { highestPending } }
    var pendingCount: Int { lock.withLock { pending.count } }
    var cancelCount: Int { lock.withLock { cancellationCount } }

    func start() {}
    func cancel() {
        lock.withLock {
            cancellationCount += 1
            if value != .settled { value = .stopping }
        }
    }
    func retire(_ requestID: UInt64) -> Bool { _ = requestID; return false }

    func enqueue(_ plan: Plan, for method: FusionLanguageServiceRequest.Method) {
        lock.withLock { queuedPlans[method, default: []].append(plan) }
    }

    func holdNext(_ method: FusionLanguageServiceRequest.Method) {
        lock.withLock { holdCounts[method, default: 0] += 1 }
    }

    func submissions() -> [Submission] { lock.withLock { recorded } }

    func release(_ id: UInt64) throws {
        try lock.withLock {
            guard let item = pending[id] else { throw DocumentFakeError.unknownRequest }
            results[id] = .reply(try response(for: item.request, plan: item.plan))
        }
    }

    func submit(_ command: NativeLanguageServiceConnection.Command) async throws -> UInt64 {
        try lock.withLock {
            guard value == .ready else { throw DocumentFakeError.unavailable }
            let id = nextID; nextID += 1
            let request = try request(for: command, id: id)
            var values = queuedPlans[command.method, default: []]
            let plan = values.isEmpty ? .automatic : values.removeFirst()
            queuedPlans[command.method] = values
            pending[id] = Pending(request: request, plan: plan)
            recorded.append(.init(id: id, command: command))
            highestPending = max(highestPending, pending.count)
            let held = holdCounts[command.method, default: 0] > 0
            if held { holdCounts[command.method, default: 0] -= 1 }
            if !held { results[id] = .reply(try response(for: request, plan: plan)) }
            return id
        }
    }

    func takeResult(_ requestID: UInt64) async throws -> NativeLanguageServiceConnection.Outcome? {
        lock.withLock {
            guard let outcome = results.removeValue(forKey: requestID) else { return nil }
            pending.removeValue(forKey: requestID)
            return outcome
        }
    }

    private func request(for command: NativeLanguageServiceConnection.Command, id: UInt64) throws -> FusionLanguageServiceRequest {
        var object: [String: Any] = [
            "version": 1,
            "generation": "01234567-89AB-CDEF-0123-456789ABCDEF",
            "id": Int(id),
            "method": command.method.rawValue,
        ]
        if let value = command.documentID { object["documentID"] = value.uuidString }
        if let value = command.revision { object["revision"] = value }
        if let value = command.relativePath { object["relativePath"] = value }
        if let value = command.text { object["text"] = value }
        if let value = command.offset { object["offset"] = value }
        return try FusionLanguageServiceRequest.decode(JSONSerialization.data(withJSONObject: object))
    }

    private func response(for request: FusionLanguageServiceRequest, plan: Plan) throws -> FusionLanguageServiceResponse {
        let effective: Plan
        switch plan {
        case .automatic:
            effective = request.method == .completion ? .completion(label: "value") :
                request.method == .diagnostics ? .diagnostics([]) : .automatic
        default:
            effective = plan
        }
        var object: [String: Any] = [
            "version": 1,
            "generation": request.generation.uuidString,
            "id": Int(request.id),
            "status": "ok",
        ]
        if let documentID = request.documentID, let revision = request.revision {
            object["documentID"] = documentID.uuidString
            object["revision"] = revision
        }
        switch effective {
        case .automatic:
            break
        case .error:
            object["status"] = "error"
            object["error"] = "sourcekitFailed"
        case .completion(let label):
            object["completions"] = [[
                "label": label,
                "insertText": label,
                "replaceOffset": request.offset ?? 0,
                "replaceLength": 0,
                "placeholders": [],
            ]]
            object["truncated"] = false
        case .completionPayload(let label, let insertText, let replaceOffset, let replaceLength, let placeholders):
            object["completions"] = [[
                "label": label,
                "insertText": insertText,
                "replaceOffset": replaceOffset,
                "replaceLength": replaceLength,
                "placeholders": placeholders.map { ["offset": $0.offset, "length": $0.length] },
            ]]
            object["truncated"] = false
        case .diagnostics(let diagnostics):
            object["diagnostics"] = diagnostics.map {
                ["message": $0.message, "severity": $0.severity.rawValue, "offset": $0.offset, "length": $0.length]
            }
            object["truncated"] = false
        }
        return try FusionLanguageServiceResponse.decode(JSONSerialization.data(withJSONObject: object), for: request)
    }
}

private enum DocumentFakeError: Error { case unavailable, unknownRequest }
