import AppKit
import WebKit
import XCTest
@testable import FusionMac

@MainActor
final class NativeBrowserRunBindingTests: XCTestCase {
    private let page = URL(string: "https://example.com/binding-fixture")!

    func testFileControlRequiresGovernedUploadBeforeDispatch() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load("""
            <html><body><input type="file" aria-label="Fixture file"
            onclick="document.body.dataset.dispatched = 'yes'"></body></html>
            """, in: session)
        try session.allowBrowserAgentOnCurrentSite()
        let binding = try NativeBrowserRunBinding(session: session)
        defer { binding.cancel() }
        let snapshot = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
        let control = try XCTUnwrap(snapshot.controls.first { $0.name == "Fixture file" })

        XCTAssertTrue(binding.configuration.tools.contains("browser_upload"))
        XCTAssertEqual(control.actions, ["upload"])
        let clicked = try await binding.execute(clickCall(
            for: binding, documentID: snapshot.documentID, ref: control.ref))
        XCTAssertFalse(clicked.success)
        XCTAssertTrue(clicked.output.contains("browser_upload"))
        let dispatched = try await session.webView.evaluateJavaScript("document.body.dataset.dispatched ?? 'no'")
        XCTAssertEqual(dispatched as? String, "no")
    }

    func testGovernedUploadDeliversOnlyApprovedFixtureBytes() async throws {
        try await exerciseUpload(approve: true)
    }

    func testGovernedUploadDenialLeavesInputEmpty() async throws {
        try await exerciseUpload(approve: false)
    }

    func testTabScopedUploadUsesTheExactPickerChoiceWithoutASecondReview() async throws {
        try await exerciseUpload(approve: true, tabScoped: true)
    }

    private func exerciseUpload(approve: Bool, tabScoped: Bool = false) async throws {
        let session = LocalPreviewSession(paneID: UUID())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = session.webView
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { session.tearDown(); try? FileManager.default.removeItem(at: folder) }
        let fixture = folder.appendingPathComponent("upload-fixture.txt")
        let payload = "Fusion fixture 308\n"
        try Data(payload.utf8).write(to: fixture)
        try await load("""
            <html><body><form id="fixture"><input name="file" type="file" aria-label="Fixture file"></form></body></html>
            """, in: session)

        session.presentUploadPicker = { panel, owner, complete in
            XCTAssertTrue(owner === window)
            XCTAssertFalse(panel.canChooseDirectories)
            XCTAssertFalse(panel.allowsMultipleSelection)
            if tabScoped { XCTAssertEqual(panel.prompt, "Choose for Upload") }
            complete(.OK)
        }
        session.chosenUploadURLs = { _ in [fixture] }
        var reviews: [BrowserTransferRequest] = []
        session.onTransferReview = { request in
            XCTAssertEqual(request.kind, .upload)
            XCTAssertEqual(request.sourceURL, self.page)
            XCTAssertEqual(request.suggestedFilename, fixture.lastPathComponent)
            let pending = try? await session.webView.evaluateJavaScript("document.querySelector('input').files.length")
            XCTAssertEqual((pending as? NSNumber)?.intValue, 0)
            reviews.append(request)
            return approve
        }
        try session.allowBrowserAgentOnCurrentSite(tabScoped: tabScoped)
        let binding = try NativeBrowserRunBinding(session: session)
        defer { binding.cancel() }
        let snapshot = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
        let control = try XCTUnwrap(snapshot.controls.first { $0.actions.contains("upload") })
        let result = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "browser_upload",
            arguments: .init(documentId: snapshot.documentID, ref: control.ref)))

        XCTAssertEqual(reviews.count, tabScoped ? 0 : 1)
        XCTAssertEqual(result.success, approve, result.output)
        let content = try await session.webView.callAsyncJavaScript("""
            const input = document.querySelector('input');
            if (input.files.length !== 1) return null;
            const file = new FormData(document.querySelector('form')).get('file');
            return [file.name, await file.text()];
            """, arguments: [:], in: nil, contentWorld: .page)
        if approve {
            XCTAssertEqual(content as? [String], [fixture.lastPathComponent, payload])
            XCTAssertTrue(result.output.contains("fileSelected"))
        } else {
            XCTAssertNil(content as? [String])
            XCTAssertTrue(result.output.contains("not approved"))
        }
    }

    func testWireSnapshotDocumentIDFeedsClickAndFreshSnapshot() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load(
            """
            <!doctype html><html><head><title>Binding fixture</title></head><body>
            <main>Counter <output id="count">0</output></main>
            <button aria-label="Increment" onclick="count.textContent = String(Number(count.textContent) + 1)">Increment</button>
            <a aria-label="Email support" href="mailto:support@example.com">Email</a>
            <a aria-label="Call support" href="tel:+15555550100">Call</a>
            </body></html>
            """,
            in: session
        )
        try session.allowBrowserAgentOnCurrentSite()
        let binding = try NativeBrowserRunBinding(session: session)

        let firstResult = try await binding.execute(snapshotCall(for: binding))
        XCTAssertTrue(firstResult.success)
        XCTAssertTrue(firstResult.permit.authorize())
        let first = try decodeSnapshot(firstResult)
        let increment = try XCTUnwrap(first.controls.first { $0.name == "Increment" })
        XCTAssertNil(try XCTUnwrap(first.controls.first { $0.name == "Email support" }).href)
        XCTAssertNil(try XCTUnwrap(first.controls.first { $0.name == "Call support" }).href)

        let clickResult = try await binding.execute(clickCall(
            for: binding,
            documentID: first.documentID,
            ref: increment.ref
        ))
        XCTAssertTrue(clickResult.success)
        let receipt = try JSONDecoder().decode(ClickReceipt.self, from: Data(clickResult.output.utf8))
        XCTAssertEqual(receipt.status, "submitted")
        XCTAssertEqual(receipt.documentID, first.documentID)
        XCTAssertEqual(receipt.ref, increment.ref)
        XCTAssertTrue(receipt.navigationMayFollow)

        let fresh = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
        XCTAssertNotEqual(fresh.documentID, first.documentID)
        XCTAssertTrue(fresh.text.contains("Counter 1"))
    }

    func testWaitReceiptBindsInspectionAndChangedPageRequiresFreshReferences() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load(
            """
            <!doctype html><html><head><title>Wait binding</title></head><body>
            <main id="status">Building</main>
            <button aria-label="Retained action" onclick="document.getElementById('status').textContent='clicked'">Action</button>
            </body></html>
            """,
            in: session
        )
        try session.allowBrowserAgentOnCurrentSite()
        let binding = try NativeBrowserRunBinding(session: session)
        defer { binding.cancel() }
        let snapshot = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
        let retained = try XCTUnwrap(snapshot.controls.first { $0.name == "Retained action" })
        let pending = Task { @MainActor in
            try await binding.execute(self.waitCall(
                for: binding, documentID: snapshot.documentID,
                text: "Build complete", timeoutMs: 2_000
            ))
        }
        try await Task.sleep(for: .milliseconds(50))
        _ = try await session.webView.evaluateJavaScript(
            "document.getElementById('status').textContent = 'Build complete'"
        )

        let matched = try await pending.value
        XCTAssertTrue(matched.success)
        XCTAssertTrue(matched.permit.authorize())
        let receipt = try JSONSerialization.jsonObject(with: Data(matched.output.utf8)) as? [String: Any]
        XCTAssertEqual(Set(try XCTUnwrap(receipt).keys), ["status", "documentId", "inspectAgain"])
        XCTAssertEqual(receipt?["status"] as? String, "matched")
        XCTAssertEqual(receipt?["documentId"] as? String, snapshot.documentID)
        XCTAssertEqual(receipt?["inspectAgain"] as? Bool, true)

        let stale = try await binding.execute(clickCall(
            for: binding, documentID: snapshot.documentID, ref: retained.ref
        ))
        XCTAssertFalse(stale.success)
        XCTAssertTrue(stale.output.contains("Stale page"))
        let current = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
        XCTAssertNotEqual(current.documentID, snapshot.documentID)
        let timedOut = try await binding.execute(waitCall(
            for: binding, documentID: current.documentID, text: "Never appears", timeoutMs: 250
        ))
        let timeoutReceipt = try JSONSerialization.jsonObject(with: Data(timedOut.output.utf8)) as? [String: Any]
        XCTAssertEqual(timeoutReceipt?["status"] as? String, "timedOut")
        XCTAssertEqual(timeoutReceipt?["documentId"] as? String, current.documentID)
        let currentControl = try XCTUnwrap(current.controls.first { $0.name == "Retained action" })
        let click = try await binding.execute(clickCall(
            for: binding, documentID: current.documentID, ref: currentControl.ref
        ))
        XCTAssertTrue(click.success)
        let fresh = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
        XCTAssertNotEqual(fresh.documentID, current.documentID)
        XCTAssertTrue(fresh.text.contains("clicked"))
    }

    func testBrowser287QueuedTabActionRechecksDOMAfterDeliveryWait() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load("<html><body><p id='status'>Stable</p></body></html>", in: session)
        try session.allowBrowserAgentOnCurrentSite()
        let binding = try NativeBrowserRunBinding(session: session)
        defer { binding.cancel() }
        session.performBrowserTabAction = { _, _, _ in
            NativeBrowserTabAction(output: "", afterDelivery: { session.navigationIssue = "TAB_CHANGED" })
        }
        let first = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
        let queued = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "browser_tabs",
            arguments: .init(documentId: first.documentID, url: "https://example.com/next", action: "new")))
        XCTAssertTrue(queued.success)
        XCTAssertTrue(queued.output.contains("scheduled"))
        _ = try await session.webView.evaluateJavaScript("document.getElementById('status').textContent='Changed'; true")
        await queued.afterDelivery?()
        XCTAssertNil(session.navigationIssue)

        let fresh = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
        let current = try await binding.execute(.init(callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId, toolName: "browser_tabs",
            arguments: .init(documentId: fresh.documentID, url: "https://example.com/next", action: "new")))
        await current.afterDelivery?()
        XCTAssertEqual(session.navigationIssue, "TAB_CHANGED")
    }

    func testBindingCancellationRejectsBeforeClickDispatch() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load(
            """
            <!doctype html><html><head><title>Cancel fixture</title></head><body>
            <output id="state">unchanged</output>
            <button aria-label="Mutate" onclick="state.textContent='clicked'">Mutate</button>
            </body></html>
            """,
            in: session
        )
        try session.allowBrowserAgentOnCurrentSite()
        let binding = try NativeBrowserRunBinding(session: session)
        let snapshotResult = try await binding.execute(snapshotCall(for: binding))
        let snapshot = try decodeSnapshot(snapshotResult)
        let control = try XCTUnwrap(snapshot.controls.first { $0.name == "Mutate" })

        binding.cancel()

        await assertCancelled {
            _ = try await binding.execute(self.clickCall(
                for: binding,
                documentID: snapshot.documentID,
                ref: control.ref
            ))
        }
        XCTAssertFalse(snapshotResult.permit.authorize())
        let state = try await session.webView.evaluateJavaScript(
            "document.getElementById('state').textContent"
        ) as? String
        XCTAssertEqual(state, "unchanged")
    }

    func testSnapshotReferenceCannotCrossModelRunsOnUnchangedDocument() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load(
            """
            <!doctype html><html><head><title>Run-bound reference</title></head><body>
            <output id="count">0</output>
            <button aria-label="Increment"
              onclick="count.textContent = String(Number(count.textContent) + 1)">Increment</button>
            </body></html>
            """,
            in: session
        )
        try session.allowBrowserAgentOnCurrentSite()
        let firstRun = try NativeBrowserRunBinding(session: session)
        let firstSnapshot = try decodeSnapshot(try await firstRun.execute(snapshotCall(for: firstRun)))
        let firstRef = try XCTUnwrap(firstSnapshot.controls.first { $0.name == "Increment" }?.ref)

        firstRun.cancel()
        let secondRun = try NativeBrowserRunBinding(session: session)
        defer { secondRun.cancel() }

        let rejected = try await secondRun.execute(clickCall(
            for: secondRun, documentID: firstSnapshot.documentID, ref: firstRef
        ))
        guard !rejected.success else {
            let count = try await clickCount(in: session)
            XCTFail("A ref from the cancelled model run was accepted by the next run; click count: \(count)")
            return
        }
        XCTAssertEqual(
            rejected.output,
            "Stale page: the page or control changed. Inspect the current page again before another action."
        )
        let countAfterRejectedOldRef = try await clickCount(in: session)
        XCTAssertEqual(countAfterRejectedOldRef, 0)

        let secondSnapshot = try decodeSnapshot(try await secondRun.execute(snapshotCall(for: secondRun)))
        let secondRef = try XCTUnwrap(secondSnapshot.controls.first { $0.name == "Increment" }?.ref)
        XCTAssertNotEqual(secondRef, firstRef)
        let submitted = try await secondRun.execute(clickCall(
            for: secondRun, documentID: secondSnapshot.documentID, ref: secondRef
        ))
        XCTAssertTrue(submitted.success)
        let countAfterFreshRef = try await clickCount(in: session)
        XCTAssertEqual(countAfterFreshRef, 1)
    }

    func testCommittedClickConsumesRefWithoutSuccessPublicationAndFreshSnapshotRestoresEligibility() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load(
            """
            <!doctype html><html><head><title>Single-use reference</title></head><body>
            <output id="count">0</output>
            <button aria-label="Increment"
              onclick="count.textContent = String(Number(count.textContent) + 1)">Increment</button>
            </body></html>
            """,
            in: session
        )
        try session.allowBrowserAgentOnCurrentSite()
        let binding = try NativeBrowserRunBinding(session: session)
        defer { binding.cancel() }
        let firstSnapshot = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
        let firstRef = try XCTUnwrap(firstSnapshot.controls.first { $0.name == "Increment" }?.ref)

        let unpublished = try await binding.execute(clickCall(
            for: binding, documentID: firstSnapshot.documentID, ref: firstRef
        ))
        XCTAssertTrue(unpublished.success)
        // Deliberately do not call unpublished.permit.authorize(): renderer
        // commitment must consume refs independently of success publication.
        let countAfterCommittedClick = try await clickCount(in: session)
        XCTAssertEqual(countAfterCommittedClick, 1)

        let rejectedReuse = try await binding.execute(clickCall(
            for: binding, documentID: firstSnapshot.documentID, ref: firstRef
        ))
        guard !rejectedReuse.success else {
            let count = try await clickCount(in: session)
            XCTFail("A committed browser_click reused its consumed ref; click count: \(count)")
            return
        }
        XCTAssertEqual(
            rejectedReuse.output,
            "Stale page: the page or control changed. Inspect the current page again before another action."
        )
        let countAfterRejectedReuse = try await clickCount(in: session)
        XCTAssertEqual(countAfterRejectedReuse, 1)

        let freshSnapshot = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
        let freshRef = try XCTUnwrap(freshSnapshot.controls.first { $0.name == "Increment" }?.ref)
        XCTAssertNotEqual(freshRef, firstRef)
        let freshClick = try await binding.execute(clickCall(
            for: binding, documentID: freshSnapshot.documentID, ref: freshRef
        ))
        XCTAssertTrue(freshClick.success)
        let countAfterFreshClick = try await clickCount(in: session)
        XCTAssertEqual(countAfterFreshClick, 2)
    }

    func testCancellationAfterCommittedClickSuppressesLateSuccessPublication() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load(
            """
            <!doctype html><html><head><title>Late publication</title></head><body>
            <output id="count">0</output>
            <button aria-label="Increment"
              onclick="count.textContent = String(Number(count.textContent) + 1)">Increment</button>
            </body></html>
            """,
            in: session
        )
        try session.allowBrowserAgentOnCurrentSite()
        let binding = try NativeBrowserRunBinding(session: session)
        let snapshot = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
        let ref = try XCTUnwrap(snapshot.controls.first { $0.name == "Increment" }?.ref)

        let committed = try await binding.execute(clickCall(
            for: binding, documentID: snapshot.documentID, ref: ref
        ))
        XCTAssertTrue(committed.success)
        let countAfterCommit = try await clickCount(in: session)
        XCTAssertEqual(countAfterCommit, 1)

        binding.cancel()

        XCTAssertFalse(committed.permit.authorize())
        let countAfterCancel = try await clickCount(in: session)
        XCTAssertEqual(countAfterCancel, 1)
        await assertCancelled {
            _ = try await binding.execute(self.snapshotCall(for: binding))
        }
    }

    func testWireClickRejectsOtherOriginWithClickSpecificDiagnostic() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load(
            """
            <!doctype html><html><head><title>Unsupported click</title></head><body>
            <output id="count">0</output>
            <a aria-label="Next page" href="https://other.example/next">Next</a>
            <button aria-label="Increment"
              onclick="count.textContent = String(Number(count.textContent) + 1)">Increment</button>
            </body></html>
            """,
            in: session
        )
        try session.allowBrowserAgentOnCurrentSite()
        let binding = try NativeBrowserRunBinding(session: session)
        defer { binding.cancel() }
        let snapshot = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
        let link = try XCTUnwrap(snapshot.controls.first { $0.name == "Next page" })
        XCTAssertFalse(link.actions.contains("click"))

        let result = try await binding.execute(clickCall(
            for: binding, documentID: snapshot.documentID, ref: link.ref
        ))

        XCTAssertFalse(result.success)
        XCTAssertEqual(
            result.output,
            "This control cannot be activated safely. Unsupported controls, another origin, or actions requiring a trusted user gesture need manual interaction."
        )
        XCTAssertNil(session.webView.url?.fragment)

        let increment = try XCTUnwrap(snapshot.controls.first { $0.name == "Increment" })
        let valid = try await binding.execute(clickCall(
            for: binding, documentID: snapshot.documentID, ref: increment.ref
        ))
        XCTAssertTrue(valid.success)
        let countAfterValidClick = try await clickCount(in: session)
        XCTAssertEqual(countAfterValidClick, 1)
    }

    func testWireFillConsumesSnapshotReferenceAndFreshSnapshotRestoresEligibility() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load(
            """
            <!doctype html><html><head><title>Fill binding</title></head><body>
            <label>Query <input id="query" type="text"></label>
            </body></html>
            """,
            in: session
        )
        try session.allowBrowserAgentOnCurrentSite()
        let binding = try NativeBrowserRunBinding(session: session)
        defer { binding.cancel() }
        let first = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
        let firstField = try XCTUnwrap(first.controls.first { $0.name == "Query" })
        XCTAssertEqual(firstField.actions, ["fill"])

        let filled = try await binding.execute(fillCall(
            for: binding, documentID: first.documentID, ref: firstField.ref, text: "first"
        ))
        XCTAssertTrue(filled.success)
        let firstValue = try await session.webView.evaluateJavaScript(
            "document.getElementById('query').value"
        ) as? String
        XCTAssertEqual(firstValue, "first")

        let rejectedReuse = try await binding.execute(fillCall(
            for: binding, documentID: first.documentID, ref: firstField.ref, text: "replayed"
        ))
        XCTAssertFalse(rejectedReuse.success)
        XCTAssertEqual(
            rejectedReuse.output,
            "Stale page: the page or control changed. Inspect the current page again before another action."
        )
        let valueAfterReuse = try await session.webView.evaluateJavaScript(
            "document.getElementById('query').value"
        ) as? String
        XCTAssertEqual(valueAfterReuse, "first")

        let fresh = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
        let freshField = try XCTUnwrap(fresh.controls.first { $0.name == "Query" })
        XCTAssertNotEqual(freshField.ref, firstField.ref)
        let filledAgain = try await binding.execute(fillCall(
            for: binding, documentID: fresh.documentID, ref: freshField.ref, text: "second"
        ))
        XCTAssertTrue(filledAgain.success)
        let finalValue = try await session.webView.evaluateJavaScript(
            "document.getElementById('query').value"
        ) as? String
        XCTAssertEqual(finalValue, "second")
    }

    func testWireSelectOptionUsesSnapshotOptionRefRedactsMetadataAndStopsBeforeLaterDispatch() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load(
            """
            <!doctype html><html><head><title>Select binding</title></head><body>
            <label>Scope <select id="scope">
              <option value="RAW_ONE" selected>One</option>
              <option value="RAW_TWO_🌵">Two 🌵</option>
            </select></label>
            <output id="events">none</output>
            <script>
            const scope = document.getElementById('scope');
            const eventOutput = document.getElementById('events');
            scope.addEventListener('input', () => eventOutput.textContent = 'input');
            scope.addEventListener('change', () => eventOutput.textContent += ',change');
            </script>
            </body></html>
            """,
            in: session
        )
        try session.allowBrowserAgentOnCurrentSite()
        let binding = try NativeBrowserRunBinding(session: session)
        let first = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
        let scope = try XCTUnwrap(first.controls.first { $0.name == "Scope" })
        let twoOptionRef = try XCTUnwrap(scope.options?.first { $0.name == "Two 🌵" }?.optionRef)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(first), as: UTF8.self).contains("RAW_"))

        let missing = try await binding.execute(selectCall(
            for: binding, documentID: first.documentID, ref: scope.ref,
            optionRef: "bo_00000000-0000-0000-0000-000000000000"
        ))
        XCTAssertFalse(missing.success)
        XCTAssertEqual(missing.output, "The requested option is not an exact current option. No selection was submitted.")

        let selected = try await binding.execute(selectCall(
            for: binding, documentID: first.documentID, ref: scope.ref, optionRef: twoOptionRef
        ))
        XCTAssertTrue(selected.success)
        let receipt = try JSONSerialization.jsonObject(with: Data(selected.output.utf8)) as? [String: Any]
        XCTAssertEqual(Set(try XCTUnwrap(receipt).keys), ["status", "documentId", "ref", "navigationMayFollow"])
        XCTAssertEqual(receipt?["status"] as? String, "submitted")
        XCTAssertEqual(receipt?["documentId"] as? String, first.documentID)
        XCTAssertEqual(receipt?["ref"] as? String, scope.ref)
        XCTAssertEqual(receipt?["navigationMayFollow"] as? Bool, true)
        XCTAssertNil(receipt?["value"])
        XCTAssertNil(receipt?["optionRef"])

        let rejectedReuse = try await binding.execute(selectCall(
            for: binding, documentID: first.documentID, ref: scope.ref, optionRef: twoOptionRef
        ))
        XCTAssertFalse(rejectedReuse.success)
        XCTAssertEqual(
            rejectedReuse.output,
            "Stale page: the page or control changed. Inspect the current page again before another action."
        )
        let valueAfterReuse = try await session.webView.evaluateJavaScript(
            "document.getElementById('scope').value"
        ) as? String
        XCTAssertEqual(valueAfterReuse, "RAW_TWO_🌵")

        let fresh = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
        XCTAssertTrue(fresh.text.contains("input,change"))
        let freshScope = try XCTUnwrap(fresh.controls.first { $0.name == "Scope" })
        let oneOptionRef = try XCTUnwrap(freshScope.options?.first { $0.name == "One" }?.optionRef)
        XCTAssertNotEqual(freshScope.ref, scope.ref)
        XCTAssertNotEqual(oneOptionRef, twoOptionRef)

        binding.cancel()
        await assertCancelled {
            _ = try await binding.execute(self.selectCall(
                for: binding, documentID: fresh.documentID, ref: freshScope.ref, optionRef: oneOptionRef
            ))
        }
        let finalValue = try await session.webView.evaluateJavaScript(
            "document.getElementById('scope').value"
        ) as? String
        XCTAssertEqual(finalValue, "RAW_TWO_🌵")
    }

    func testGrantRevocationInvalidatesPreviouslyReturnedPublicationPermit() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load(
            "<!doctype html><html><head><title>Permit fixture</title></head><body><main>Ready</main></body></html>",
            in: session
        )
        try session.allowBrowserAgentOnCurrentSite()
        let binding = try NativeBrowserRunBinding(session: session)
        let result = try await binding.execute(snapshotCall(for: binding))
        XCTAssertTrue(result.permit.authorize())

        session.stopBrowserAgentAccess()

        XCTAssertFalse(result.permit.authorize())
        await assertCancelled {
            _ = try await binding.execute(self.snapshotCall(for: binding))
        }
    }

    func testSameOriginFragmentButtonKeepsRunAndRequiresFreshSnapshot() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load(
            """
            <!doctype html><html><head><title>Navigation fixture</title></head><body>
            <main id="content">Before navigation</main>
            <button type="button" aria-label="Open next section"
               onclick="content.textContent='After navigation'; location.hash='next'">Next</button>
            </body></html>
            """,
            in: session
        )
        try session.allowBrowserAgentOnCurrentSite()
        let binding = try NativeBrowserRunBinding(session: session)
        let first = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
        let link = try XCTUnwrap(first.controls.first { $0.name == "Open next section" })

        let click = try await binding.execute(clickCall(
            for: binding,
            documentID: first.documentID,
            ref: link.ref
        ))
        XCTAssertTrue(click.success)
        try await waitUntil {
            session.webView.url?.fragment == "next" && !session.webView.isLoading
        }
        XCTAssertTrue(click.permit.authorize(), "A submitted click remains publishable across same-origin navigation")

        let fresh = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
        XCTAssertNotEqual(fresh.documentID, first.documentID)
        XCTAssertEqual(fresh.url, "https://example.com/binding-fixture#next")
        XCTAssertTrue(fresh.text.contains("After navigation"))
    }

    func testBindingForwardWithoutHistoryReturnsConcreteNoActionDiagnostic() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load("<html><body><main>No forward history</main></body></html>", in: session)
        try session.allowBrowserAgentOnCurrentSite()
        let binding = try NativeBrowserRunBinding(session: session)
        defer { binding.cancel() }
        let snapshot = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))

        let forward = NativeBrowserToolCall(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_navigate_forward",
            arguments: NativeBrowserToolArguments(documentId: snapshot.documentID)
        )
        let forwardResult = try await binding.execute(forward)

        XCTAssertFalse(forwardResult.success)
        XCTAssertTrue(forwardResult.permit.authorize())
        XCTAssertEqual(
            forwardResult.output,
            "There is no later page in this browser tab. No navigation was submitted."
        )
        XCTAssertEqual(session.webView.url, page)
        XCTAssertNil(session.browserAuthority.pending)
    }

    func testBindingReloadNilDispatchReturnsUncertainDiagnosticWithoutRevokingRun() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load("<html><body><main>Reload fixture</main></body></html>", in: session)
        try session.allowBrowserAgentOnCurrentSite()
        let binding = try NativeBrowserRunBinding(session: session)
        defer { binding.cancel() }
        let snapshot = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
        session.performAgentReload = { _ in nil }

        let reload = NativeBrowserToolCall(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_reload",
            arguments: NativeBrowserToolArguments(documentId: snapshot.documentID)
        )
        let result = try await binding.execute(reload)

        XCTAssertFalse(result.success)
        XCTAssertTrue(result.permit.authorize())
        XCTAssertEqual(
            result.output,
            "The browser operation could not be confirmed. Inspect the page; do not automatically repeat an action."
        )
        XCTAssertEqual(session.webView.url, page)
        XCTAssertNotNil(session.browserAuthority.run)
        XCTAssertNil(session.browserAuthority.pending)
    }

    func testPersonOpenedTabWithAccessCanClickAfterHandBack() async throws {
        try await withPersonOpenedTab { session, binding in
            session.takeOverBrowser()
            XCTAssertTrue(session.browserAuthority.isUserInControl)
            session.handBackBrowser()
            XCTAssertFalse(session.browserAuthority.isUserInControl)
            let snapshot = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
            let button = try XCTUnwrap(snapshot.controls.first { $0.name == "Mark ready" })

            let clicked = try await binding.execute(clickCall(for: binding, documentID: snapshot.documentID, ref: button.ref))

            XCTAssertTrue(clicked.success, clicked.output)
            let clickedValue = try await session.webView.evaluateJavaScript("document.body.dataset.state")
            XCTAssertEqual(clickedValue as? String, "ready")
            XCTAssertEqual(session.browserAuthority.grant?.id.uuidString.lowercased(), binding.configuration.grantId)
        }
    }

    func testPersonOpenedTabWithAccessCanFillWithoutAskingAgain() async throws {
        try await withPersonOpenedTab { session, binding in
            let snapshot = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
            let field = try XCTUnwrap(snapshot.controls.first { $0.name == "Sample field" })

            let filled = try await binding.execute(fillCall(for: binding, documentID: snapshot.documentID,
                                                           ref: field.ref, text: "Made-up entry"))

            XCTAssertTrue(filled.success, filled.output)
            let value = try await session.webView.evaluateJavaScript("document.querySelector('input').value")
            XCTAssertEqual(value as? String, "Made-up entry")
            XCTAssertTrue(binding.configuration.tools.contains("browser_navigate"))
            XCTAssertEqual(session.browserAuthority.grant?.id.uuidString.lowercased(), binding.configuration.grantId)
        }
    }

    private func withPersonOpenedTab(
        _ use: (LocalPreviewSession, NativeBrowserRunBinding) async throws -> Void
    ) async throws {
        let store = WorkspaceBrowserStore(profileID: "PersonalBrowserFixture")
        defer { store.retireAll() }
        let paneID = UUID()
        let owner = WorkspaceBrowserStore.ChatOwner(paneID: UUID(), threadID: UUID(), selection: 0)
        store.associate(paneID, with: owner)
        let session = try XCTUnwrap(store.ensureSession(for: paneID))
        session.isBrowserAgentVisible = { true }
        try await load("""
            <html><body data-state="waiting">
            <button onclick="document.body.dataset.state = 'ready'">Mark ready</button>
            <input aria-label="Sample field">
            </body></html>
            """, in: session)
        try store.allowAgent(on: paneID)
        let target = try store.target(for: paneID, owner: owner, approvalOwner: .init(paneID: owner.paneID, mode: .askForApproval))
        let binding = try target.bind()
        defer { binding.cancel() }
        try await use(session, binding)
        XCTAssertTrue(store.session(for: paneID) === session)
        XCTAssertTrue(store.agentTabs(for: owner).isEmpty)
    }

    func testSendTargetRefreshesSettledSPAAndRejectsChangedTarget() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load("<html><body><main>SPA ready</main></body></html>", in: session)
        try session.allowBrowserAgentOnCurrentSite()
        _ = try await session.webView.evaluateJavaScript("history.pushState({}, '', '#first'); true;")
        let target = try session.captureBrowserAgentTarget()
        let binding = try target.bind()
        let snapshot = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
        XCTAssertTrue(snapshot.url.hasSuffix("#first"))
        binding.cancel()
        let oldTarget = try session.captureBrowserAgentTarget()
        _ = try await session.webView.evaluateJavaScript("history.pushState({}, '', '#second'); true;")
        _ = try session.captureBrowserAgentTarget()
        XCTAssertThrowsError(try oldTarget.bind())
    }

    func testSecondChatCannotStealLiveBrowserBetweenCalls() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load("<html><body><main>Owner ready</main></body></html>", in: session)
        try session.allowBrowserAgentOnCurrentSite()
        let first = try NativeBrowserRunBinding(session: session)
        let result = try await first.execute(snapshotCall(for: first))
        XCTAssertNil(session.browserAuthority.pending)
        XCTAssertThrowsError(try NativeBrowserRunBinding(session: session))
        XCTAssertTrue(result.permit.authorize())
        first.cancel()
        XCTAssertFalse(result.permit.authorize())
        let second = try NativeBrowserRunBinding(session: session)
        let next = try await second.execute(snapshotCall(for: second))
        XCTAssertTrue(next.success)
    }

    func testUngrantedSPACanStillOfferAllowAccess() async throws {
        let session = LocalPreviewSession(paneID: UUID())
        defer { session.tearDown() }
        try await load("<html><body><main>Ready without grant</main></body></html>", in: session)
        XCTAssertNil(session.browserAuthority.grant)
        XCTAssertTrue(session.canAllowBrowserAgent)
        _ = try await session.webView.evaluateJavaScript("history.pushState({}, '', '#new-page'); true;")
        XCTAssertTrue(session.canAllowBrowserAgent, "Allow must stay actionable after settled SPA navigation")
        try session.allowBrowserAgentOnCurrentSite()
        XCTAssertNotNil(session.browserAuthority.documentID)
        let binding = try session.captureBrowserAgentTarget().bind()
        let result = try decodeSnapshot(try await binding.execute(snapshotCall(for: binding)))
        XCTAssertTrue(result.url.hasSuffix("#new-page"))
    }

    private func snapshotCall(for binding: NativeBrowserRunBinding) -> NativeBrowserToolCall {
        NativeBrowserToolCall(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_snapshot",
            arguments: NativeBrowserToolArguments()
        )
    }

    private func clickCall(
        for binding: NativeBrowserRunBinding,
        documentID: String,
        ref: String
    ) -> NativeBrowserToolCall {
        NativeBrowserToolCall(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_click",
            arguments: NativeBrowserToolArguments(documentId: documentID, ref: ref)
        )
    }

    private func fillCall(
        for binding: NativeBrowserRunBinding,
        documentID: String,
        ref: String,
        text: String
    ) -> NativeBrowserToolCall {
        NativeBrowserToolCall(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_fill",
            arguments: NativeBrowserToolArguments(documentId: documentID, ref: ref, text: text)
        )
    }

    private func selectCall(
        for binding: NativeBrowserRunBinding,
        documentID: String,
        ref: String,
        optionRef: String
    ) -> NativeBrowserToolCall {
        NativeBrowserToolCall(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_select_option",
            arguments: NativeBrowserToolArguments(documentId: documentID, ref: ref, optionRef: optionRef)
        )
    }

    func testRefusedNavigateReleasesExistingBindingForBrowserOpen() async throws {
        let existingSession = LocalPreviewSession(paneID: UUID())
        defer { existingSession.tearDown() }
        try await load("<html><body><h1>Existing</h1></body></html>", in: existingSession)
        try existingSession.allowBrowserAgentOnCurrentSite(tabScoped: true)
        let existingTarget = try existingSession.captureBrowserAgentTarget()

        let reopenedSession = LocalPreviewSession(paneID: UUID(), isAgentOwned: true)
        defer { reopenedSession.tearDown() }
        var openCount = 0
        let approval = NativeBrowserAuthority.TransferApprovalOwner(paneID: UUID(), mode: .approveForMe)
        let target = NativeBrowserSendTarget(transferApprovalOwner: approval, existing: existingTarget, consent: { _ in
            NativeBrowserNavigationConsent(mode: .approveForMe,
                                           userMessage: "Open https://www.iana.org/domains in the browser",
                                           projectAddresses: [],
                                           review: NativeBrowserNavigationReview(),
                                           isCurrent: { true })
        }, open: {
            openCount += 1
            return reopenedSession
        })
        let binding = try target.bind()
        defer { binding.cancel() }

        let staleNavigate = NativeBrowserToolCall(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_navigate",
            arguments: NativeBrowserToolArguments(documentId: UUID().uuidString.lowercased(), url: "https://www.iana.org/domains")
        )
        let refused = try await binding.execute(staleNavigate)
        XCTAssertFalse(refused.success)
        XCTAssertEqual(refused.outcomeStatus, .failed)
        XCTAssertTrue(refused.output.contains("Stale page"), refused.output)

        let openCall = NativeBrowserToolCall(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_open",
            arguments: NativeBrowserToolArguments(url: "https://www.iana.org/domains")
        )
        let opened = try await binding.execute(openCall)
        XCTAssertTrue(opened.success, opened.output)
        XCTAssertFalse(opened.output.contains("already open"), opened.output)
        XCTAssertEqual(openCount, 1)
    }

    private func waitCall(
        for binding: NativeBrowserRunBinding,
        documentID: String,
        text: String,
        timeoutMs: Int
    ) -> NativeBrowserToolCall {
        NativeBrowserToolCall(
            callID: UUID().uuidString.lowercased(),
            grantID: binding.configuration.grantId,
            toolName: "browser_wait",
            arguments: NativeBrowserToolArguments(
                documentId: documentID, text: text, timeoutMs: timeoutMs
            )
        )
    }

    private func decodeSnapshot(_ result: NativeBrowserToolResult) throws -> NativeBrowserDOMSnapshot {
        try JSONDecoder().decode(NativeBrowserDOMSnapshot.self, from: Data(result.output.utf8))
    }

    private func clickCount(in session: LocalPreviewSession) async throws -> Int {
        let value = try await session.webView.evaluateJavaScript(
            "Number(document.getElementById('count').textContent)"
        )
        return try XCTUnwrap(value as? NSNumber).intValue
    }

    private func load(_ html: String, in session: LocalPreviewSession) async throws {
        session.webView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        session.webView.loadHTMLString(html, baseURL: page)
        try await waitUntil {
            !session.webView.isLoading && session.webView.url == self.page
                && session.browserAuthority.documentID != nil
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition() {
            if ContinuousClock.now >= deadline {
                XCTFail("WK fixture did not settle")
                throw NativeBrowserAuthority.Failure.unavailable
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func assertCancelled(operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Expected browser binding cancellation")
        } catch let error as NativeRuntimeError {
            XCTAssertEqual(error, .cancelled)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    private struct ClickReceipt: Decodable {
        let status: String
        let documentID: String
        let ref: String
        let navigationMayFollow: Bool

        private enum CodingKeys: String, CodingKey {
            case status, ref, navigationMayFollow
            case documentID = "documentId"
        }
    }
}
