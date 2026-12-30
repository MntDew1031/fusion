import WebKit
import XCTest
@testable import FusionMac

@MainActor
final class NativeBrowserDOMEngineTests: XCTestCase {
    func testWaitUsesBoundedSnapshotVisibleTextAndChangesRequireFreshReferences() async throws {
        let (webView, expectedURL) = try await load(html: """
        <!doctype html><html><head><title>Wait fixture</title></head><body>
        <main id="status">Starting build</main>
        <div hidden>HIDDEN_READY</div>
        <input value="INPUT_READY">
        <button aria-label="Keep reference">Keep reference</button>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        let snapshot = try await engine.snapshot(expectedURL: expectedURL)
        let retained = try XCTUnwrap(snapshot.controls.first { $0.name == "Keep reference" })

        let initialTextMatched = try await engine.waitForText("Starting build", timeoutMs: 250, expectedURL: expectedURL)
        let hiddenTextMatched = try await engine.waitForText("HIDDEN_READY", timeoutMs: 250, expectedURL: expectedURL)
        let inputTextMatched = try await engine.waitForText("INPUT_READY", timeoutMs: 250, expectedURL: expectedURL)
        XCTAssertTrue(initialTextMatched)
        XCTAssertFalse(hiddenTextMatched)
        XCTAssertFalse(inputTextMatched)

        let pending = Task { @MainActor in
            try await engine.waitForText("Build complete", timeoutMs: 2_000, expectedURL: expectedURL)
        }
        try await Task.sleep(for: .milliseconds(50))
        _ = try await webView.evaluateJavaScript(
            "document.getElementById('status').textContent = 'Build complete'"
        )
        let pendingMatched = try await pending.value
        XCTAssertTrue(pendingMatched)
        await assertEngineError(.staleDocument) { try await engine.click(ref: retained.ref, expectedURL: expectedURL) }
    }

    func testWaitCannotSeeTextBeyondSnapshotNodeVisitBound() async throws {
        let prefix = String(repeating: "<span></span>", count: 20_100)
        let (webView, expectedURL) = try await load(html:
            "<!doctype html><html><body>\(prefix)<main>OUTSIDE_SNAPSHOT_BOUND</main></body></html>")
        let engine = NativeBrowserDOMEngine(webView: webView)
        let snapshot = try await engine.snapshot(expectedURL: expectedURL)
        XCTAssertFalse(snapshot.text.contains("OUTSIDE_SNAPSHOT_BOUND"))

        let matched = try await engine.waitForText(
            "OUTSIDE_SNAPSHOT_BOUND", timeoutMs: 250, expectedURL: expectedURL
        )
        XCTAssertFalse(matched)
    }

    func testWaitFinalDeadlineCheckSeesCSSOnlyVisibilityChange() async throws {
        let (webView, expectedURL) = try await load(html:
            "<html><head><style>#status { display: none }</style></head><body><main id='status'>CSS_READY</main></body></html>")
        let engine = NativeBrowserDOMEngine(webView: webView)
        let snapshot = try await engine.snapshot(expectedURL: expectedURL)
        XCTAssertFalse(snapshot.text.contains("CSS_READY"))
        let pending = Task { @MainActor in
            try await engine.waitForText(
                "CSS_READY", timeoutMs: 1_000, expectedURL: expectedURL
            )
        }
        // The 750 ms interval still sees hidden text. CSSOM does not emit a DOM
        // mutation, so only the dedicated 900 ms final scan can observe this.
        try await Task.sleep(for: .milliseconds(800))
        _ = try await webView.evaluateJavaScript(
            "document.styleSheets[0].deleteRule(0); true"
        )
        let display = try await webView.evaluateJavaScript(
            "getComputedStyle(document.getElementById('status')).display"
        ) as? String
        XCTAssertEqual(display, "block")
        let matched = try await pending.value
        XCTAssertTrue(matched)
    }

    func testWaitNativeClaimSettlesDeadlineCancellationAndInvalidationWhileRendererIsAliveButBlocked() async throws {
        for mode in 0..<3 {
            let (webView, expectedURL) = try await load(html:
                "<html><body><main>Renderer blocker</main></body></html>")
            let engine = NativeBrowserDOMEngine(webView: webView)
            _ = try await engine.snapshot(expectedURL: expectedURL)
            let blocker = Task { @MainActor in
                try await webView.evaluateJavaScript(
                    "const until = performance.now() + 1200; while (performance.now() < until) {}"
                )
            }
            try await Task.sleep(for: .milliseconds(50))

            let started = ContinuousClock.now
            let pending = Task { @MainActor in
                try await engine.waitForText(
                    "NEVER_APPEARS", timeoutMs: mode == 0 ? 250 : 30_000,
                    expectedURL: expectedURL
                )
            }
            if mode == 1 {
                try await Task.sleep(for: .milliseconds(50))
                pending.cancel()
            } else if mode == 2 {
                try await Task.sleep(for: .milliseconds(50))
                engine.invalidate()
            }
            do {
                let matched = try await pending.value
                XCTAssertEqual(mode, 0)
                XCTAssertFalse(matched)
            } catch is CancellationError {
                XCTAssertEqual(mode, 1)
            } catch {
                XCTAssertEqual(mode, 2)
                XCTAssertEqual(error as? NativeBrowserDOMEngineError, .staleDocument)
            }
            XCTAssertLessThan(started.duration(to: .now), .seconds(1))
            _ = try await blocker.value
            engine.invalidate()
        }
    }

    func testWaitDoesNotExtendConditionWindowDuringRendererStartupDelay() async throws {
        let (webView, expectedURL) = try await load(html:
            "<html><body><main id='status'>Pending</main></body></html>")
        let engine = NativeBrowserDOMEngine(webView: webView)
        _ = try await engine.snapshot(expectedURL: expectedURL)
        let blocker = Task { @MainActor in
            try await webView.evaluateJavaScript(
                "const until = performance.now() + 350; while (performance.now() < until) {}"
            )
        }
        try await Task.sleep(for: .milliseconds(10))
        // This mutation is already queued ahead of the wait script, but the
        // blocked renderer cannot apply it until after the native 250 ms window.
        let lateMutation = Task { @MainActor in
            try await webView.evaluateJavaScript(
                "document.getElementById('status').textContent = 'LATE_READY'"
            )
        }
        try await Task.sleep(for: .milliseconds(10))

        let started = ContinuousClock.now
        await assertEngineError(.staleDocument) {
            _ = try await engine.waitForText("LATE_READY", timeoutMs: 250, expectedURL: expectedURL)
        }
        XCTAssertLessThan(started.duration(to: .now), .seconds(1))
        _ = try await blocker.value
        _ = try await lateMutation.value
        engine.invalidate()
    }

    func testWaitPreservesLateRendererStaleResultAfterNativeConditionDeadline() async throws {
        let (webView, expectedURL) = try await load(html:
            "<html><body><main>Pending</main></body></html>")
        let engine = NativeBrowserDOMEngine(webView: webView)
        _ = try await engine.snapshot(expectedURL: expectedURL)
        let blocker = Task { @MainActor in
            try await webView.evaluateJavaScript(
                "const until = performance.now() + 350; while (performance.now() < until) {}"
            )
        }
        try await Task.sleep(for: .milliseconds(10))
        let rootReplacement = Task { @MainActor in
            try await webView.evaluateJavaScript(
                "document.documentElement.replaceWith(document.createElement('html')); true"
            )
        }
        try await Task.sleep(for: .milliseconds(10))

        await assertEngineError(.staleDocument) {
            _ = try await engine.waitForText(
                "NEVER_APPEARS", timeoutMs: 250, expectedURL: expectedURL
            )
        }
        _ = try await blocker.value
        _ = try await rootReplacement.value
        engine.invalidate()
    }

    func testWaitCancellationAndInvalidationSettleWithoutWaitingForDeadline() async throws {
        let (webView, expectedURL) = try await load(html: "<html><body><main>Pending</main></body></html>")
        let engine = NativeBrowserDOMEngine(webView: webView)
        _ = try await engine.snapshot(expectedURL: expectedURL)
        let cancelled = Task { @MainActor in
            try await engine.waitForText("Never appears", timeoutMs: 30_000, expectedURL: expectedURL)
        }
        try await Task.sleep(for: .milliseconds(50))
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled wait completed normally")
        } catch is CancellationError { }

        let invalidated = Task { @MainActor in
            try await engine.waitForText("Still absent", timeoutMs: 30_000, expectedURL: expectedURL)
        }
        try await Task.sleep(for: .milliseconds(50))
        engine.invalidate()
        await assertEngineError(.staleDocument) { _ = try await invalidated.value }
    }

    func testScrollMovesActualViewportInBothDirectionsAndRejectsUnexpectedURL() async throws {
        let (webView, expectedURL) = try await load(html: """
        <!doctype html><html><head><title>Scroll fixture</title></head><body style="margin: 0">
        <main style="height: 9000px">SCROLL_START</main>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        await assertEngineError(.staleReference) {
            try await engine.scroll(deltaX: 0, deltaY: 1, expectedURL: expectedURL)
        }
        _ = try await engine.snapshot(expectedURL: expectedURL)
        let initialY = try await integerValue(in: webView, script: "Math.round(window.scrollY)")
        XCTAssertEqual(initialY, 0)

        try await engine.scroll(deltaX: 0, deltaY: 4000, expectedURL: expectedURL)
        let scrolled = try await integerValue(in: webView, script: "Math.round(window.scrollY)")
        XCTAssertGreaterThanOrEqual(scrolled, 4000)

        try await engine.scroll(deltaX: 0, deltaY: -4000, expectedURL: expectedURL)
        let returnedY = try await integerValue(in: webView, script: "Math.round(window.scrollY)")
        XCTAssertEqual(returnedY, 0)
        for (deltaX, deltaY) in [(0, 0), (4001, 0), (-4001, 0), (0, 4001), (0, -4001)] {
            await assertEngineError(.invalidText) {
                try await engine.scroll(deltaX: deltaX, deltaY: deltaY, expectedURL: expectedURL)
            }
        }

        await assertEngineError(.unexpectedURL) {
            try await engine.scroll(
                deltaX: 1,
                deltaY: 0,
                expectedURL: URL(string: "https://other.test/page")!
            )
        }
    }

    func testSnapshotDTORepeatedJSONEncodingRoundTripsWithinLimit() throws {
        let snapshot = NativeBrowserDOMSnapshot(
            documentID: "document",
            origin: "https://fixture.test",
            url: "https://fixture.test/a/b?value=é🙂",
            title: "Fixture \"title\"",
            text: "Visible text / line\nsecond line",
            controls: [
                NativeBrowserDOMControl(
                    ref: "br_reference",
                    role: "link",
                    name: "Open / next",
                    disabled: false,
                    href: "https://fixture.test/next?value=é🙂"
                ),
                NativeBrowserDOMControl(
                    ref: "br_disabled",
                    role: "button",
                    name: "Disabled",
                    disabled: true,
                    href: nil
                ),
            ]
        )
        let encoder = JSONEncoder()

        let first = try encoder.encode(snapshot)
        let second = try encoder.encode(snapshot)

        XCTAssertLessThanOrEqual(first.count, NativeBrowserDOMEngine.maximumSnapshotBytes)
        XCTAssertLessThanOrEqual(second.count, NativeBrowserDOMEngine.maximumSnapshotBytes)
        XCTAssertEqual(try JSONDecoder().decode(NativeBrowserDOMSnapshot.self, from: first), snapshot)
        XCTAssertEqual(try JSONDecoder().decode(NativeBrowserDOMSnapshot.self, from: second), snapshot)
    }

    func testSnapshotBoundsOutputAndOmitsFormHiddenAndScriptText() async throws {
        let longTitle = String(repeating: "T", count: 4_000)
        let longName = String(repeating: "é", count: 400)
        let longHref = "https://fixture.test/next?value=" + String(repeating: "h", count: 8_000)
        let controls = (0..<140).map { index in
            #"<a href="\#(longHref)" aria-label="\#(longName) \#(index)">control \#(index)</a>"#
        }.joined()
        let html = """
        <!doctype html><html><head><title>\(longTitle)</title>
        <style>.css-secret { display: none }</style></head><body>
        <main>VISIBLE_MARKER \(String(repeating: "V", count: 45_000))</main>
        <div hidden>HIDDEN_ATTRIBUTE_SECRET</div>
        <div class="css-secret">CSS_HIDDEN_SECRET</div>
        <script>const SCRIPT_SECRET = "SCRIPT_TEXT_SECRET";</script>
        <style>.STYLE_TEXT_SECRET { color: red }</style>
        <input aria-label="Account" value="INPUT_VALUE_SECRET">
        <input type="password" aria-label="Password" value="PASSWORD_VALUE_SECRET" hidden>
        <textarea aria-label="Notes">TEXTAREA_VALUE_SECRET</textarea>
        <select aria-label="Choice"><option>SELECT_VALUE_SECRET</option></select>
        <div contenteditable="true">CONTENTEDITABLE_VALUE_SECRET</div>
        \(controls)
        </body></html>
        """
        let (webView, expectedURL) = try await load(html: html)
        let engine = NativeBrowserDOMEngine(webView: webView)

        let snapshot = try await engine.snapshot(expectedURL: expectedURL)

        XCTAssertEqual(snapshot.url, expectedURL.absoluteString)
        XCTAssertEqual(snapshot.origin, "https://fixture.test")
        XCTAssertLessThanOrEqual(snapshot.title.utf8.count, NativeBrowserDOMEngine.maximumTitleBytes)
        XCTAssertLessThanOrEqual(snapshot.text.utf8.count, NativeBrowserDOMEngine.maximumTextBytes)
        XCTAssertTrue(snapshot.text.contains("VISIBLE_MARKER"))
        for secret in [
            "HIDDEN_ATTRIBUTE_SECRET", "CSS_HIDDEN_SECRET", "SCRIPT_TEXT_SECRET",
            "STYLE_TEXT_SECRET", "INPUT_VALUE_SECRET", "PASSWORD_VALUE_SECRET",
            "TEXTAREA_VALUE_SECRET", "SELECT_VALUE_SECRET", "CONTENTEDITABLE_VALUE_SECRET",
        ] {
            XCTAssertFalse(snapshot.text.contains(secret), "Snapshot leaked \(secret)")
        }
        XCTAssertLessThanOrEqual(snapshot.controls.count, NativeBrowserDOMEngine.maximumControls)
        XCTAssertEqual(Set(snapshot.controls.map(\.ref)).count, snapshot.controls.count)
        XCTAssertTrue(snapshot.controls.allSatisfy {
            $0.name.utf8.count <= NativeBrowserDOMEngine.maximumControlNameBytes
        })
        XCTAssertLessThanOrEqual(
            try JSONEncoder().encode(snapshot).count,
            NativeBrowserDOMEngine.maximumSnapshotBytes
        )
    }

    func testSnapshotIncludesBoundedVisibleHeadingsInDocumentOrder() async throws {
        let long = String(repeating: "é", count: 170)
        let more = (0..<65).map { "<h4>Extra heading \($0)</h4>" }.joined()
        let (webView, url) = try await load(html: """
            <!doctype html><html><head><title>Different document title</title></head><body>
            <h2>Earlier section</h2>
            <h1>Visible <span>page</span> <span hidden>HIDDEN_CHILD</span> heading</h1>
            <h3 style="display:none">HIDDEN_HEADING</h3>
            <div aria-hidden="true"><h4>HIDDEN_SECTION</h4></div>
            <h5><span contenteditable="true">EDITABLE_TEXT</span> \(long)</h5>
            \(more)
            </body></html>
            """)
        let snapshot = try await NativeBrowserDOMEngine(webView: webView).snapshot(expectedURL: url)
        let data = try JSONEncoder().encode(snapshot)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let headings = try XCTUnwrap(json["headings"] as? [[String: Any]])
        XCTAssertEqual(snapshot.title, "Different document title")
        XCTAssertEqual(headings.prefix(3).compactMap { $0["level"] as? Int }, [2, 1, 5])
        XCTAssertEqual(headings.prefix(2).compactMap { $0["text"] as? String },
                       ["Earlier section", "Visible page heading"])
        let clippedHeading = try XCTUnwrap(headings[2]["text"] as? String)
        XCTAssertTrue(long.hasPrefix(clippedHeading))
        XCTAssertGreaterThan(clippedHeading.utf8.count, 250)
        XCTAssertLessThanOrEqual(clippedHeading.utf8.count, 256)
        XCTAssertEqual(headings.count, 64)
        XCTAssertEqual(headings.last?["text"] as? String, "Extra heading 60")
        XCTAssertFalse(headings.contains { $0["ref"] != nil || $0["actions"] != nil })
        XCTAssertLessThanOrEqual(data.count, NativeBrowserDOMEngine.maximumSnapshotBytes)
    }

    func testClickUsesDirectElementIdentityAndNeverRetargetsReplacement() async throws {
        let html = """
        <!doctype html><html><head><title>Identity</title></head><body>
        <output id="count">0</output>
        <button id="target" onclick="count.textContent = String(Number(count.textContent) + 1)">Increment</button>
        </body></html>
        """
        let (webView, expectedURL) = try await load(html: html)
        let engine = NativeBrowserDOMEngine(webView: webView)
        let first = try await engine.snapshot(expectedURL: expectedURL)
        let oldRef = try XCTUnwrap(first.controls.first(where: { $0.name == "Increment" })?.ref)

        _ = try await webView.evaluateJavaScript("""
        const old = document.getElementById('target');
        old.replaceWith(old.cloneNode(true));
        """)
        await assertEngineError(.staleReference) {
            try await engine.click(ref: oldRef, expectedURL: expectedURL)
        }
        let countAfterReplacement = try await integerValue(
            in: webView,
            script: "Number(document.getElementById('count').textContent)"
        )
        XCTAssertEqual(countAfterReplacement, 0)

        let second = try await engine.snapshot(expectedURL: expectedURL)
        let newRef = try XCTUnwrap(second.controls.first(where: { $0.name == "Increment" })?.ref)
        XCTAssertNotEqual(oldRef, newRef)
        try await engine.click(ref: newRef, expectedURL: expectedURL)
        let countAfterClick = try await integerValue(
            in: webView,
            script: "Number(document.getElementById('count').textContent)"
        )
        XCTAssertEqual(countAfterClick, 1)
    }

    func testClickV1AcceptsNormalizedButtonTypesAndOmitsNonMainLightDOMButtons() async throws {
        let (webView, expectedURL) = try await load(html: """
        <!doctype html><html><head><title>V1 accepted button</title></head><body>
        <button id="default" aria-label="Default action">Default action</button>
        <button id="button" type="BuTtOn" aria-label="Button action">Button action</button>
        <button id="reset" type="ReSeT" aria-label="Reset action">Reset action</button>
        <div id="shadow-host"></div>
        <iframe srcdoc="<button aria-label='Frame action'>Frame action</button>"></iframe>
        <script>
        window.clickActivations = [];
        document.addEventListener('click', event => clickActivations.push(event.target.id), true);
        const root = document.getElementById('shadow-host').attachShadow({ mode: 'open' });
        root.innerHTML = '<button aria-label="Shadow action">Shadow action</button>';
        </script>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        for (id, name, expectedType) in [
            ("default", "Default action", "submit"),
            ("button", "Button action", "button"),
            ("reset", "Reset action", "reset"),
        ] {
            let snapshot = try await engine.snapshot(expectedURL: expectedURL)
            let control = try XCTUnwrap(snapshot.controls.first { $0.name == name })
            XCTAssertEqual(control.actions, ["click"])
            XCTAssertNil(snapshot.controls.first { $0.name == "Shadow action" })
            XCTAssertNil(snapshot.controls.first { $0.name == "Frame action" })
            let normalizedType = try await webView.evaluateJavaScript(
                "document.getElementById('\(id)').type"
            ) as? String
            XCTAssertEqual(normalizedType, expectedType)

            try await engine.click(ref: control.ref, expectedURL: expectedURL)

            let activations = try await activationCount(id, in: webView)
            XCTAssertEqual(activations, 1)
        }
    }

    func testClickAllowsOrdinaryLinksAndFormsButRejectsUnsupportedWidgets() async throws {
        let (webView, expectedURL) = try await load(html: """
        <!doctype html><html><head><title>V1 rejected controls</title></head><body>
        <a id="anchor" aria-label="Anchor action" href="#blocked">Anchor action</a>
        <div id="role-button" role="button" aria-label="Role action">Role action</div>
        <input id="input-button" type="button" aria-label="Input action" value="Input action">
        <form id="owner">
          <button id="form-button" type="button" aria-label="Form button action">Form button</button>
          <button id="submit-button" type="submit" aria-label="Submit action">Submit</button>
        </form>
        <button id="reset-target" type="reset" form="owner" aria-label="Reset target action">Reset</button>
        <button id="empty-form" type="button" form="" aria-label="Empty form action">Empty form</button>
        <button id="custom-is" type="button" is="x-action" aria-label="Custom is action">Custom</button>
        <button id="popover-target" type="button" popovertarget="popover" aria-label="Popover action">Popover</button>
        <div id="popover" popover>Popover content</div>
        <button id="command-target" type="button" commandfor="dialog" aria-label="Command action">Command</button>
        <dialog id="dialog">Dialog</dialog>
        <script>
        window.clickActivations = [];
        document.addEventListener('click', event => {
          clickActivations.push(event.target.id);
          event.preventDefault();
        }, true);
        document.addEventListener('submit', event => event.preventDefault());
        </script>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        let snapshot = try await engine.snapshot(expectedURL: expectedURL)
        let rejected = [
            ("role-button", "Role action"),
            ("reset-target", "Reset target action"),
            ("custom-is", "Custom is action"),
            ("popover-target", "Popover action"),
            ("command-target", "Command action"),
        ]

        for (id, name) in [("anchor", "Anchor action"), ("input-button", "Input action"),
                           ("form-button", "Form button action"), ("submit-button", "Submit action"),
                           ("empty-form", "Empty form action")] {
            let control = try XCTUnwrap(snapshot.controls.first { $0.name == name })
            XCTAssertTrue(control.actions.contains("click"))
            try await engine.click(ref: control.ref, expectedURL: expectedURL)
            let activations = try await activationCount(id, in: webView)
            XCTAssertEqual(activations, 1)
        }

        for (id, name) in rejected {
            let control = try XCTUnwrap(snapshot.controls.first { $0.name == name })
            XCTAssertFalse(control.actions.contains("click"))
            try await assertClickRejected(
                .unsupportedControl, ref: control.ref, id: id,
                engine: engine, webView: webView, expectedURL: expectedURL
            )
        }
    }

    func testClickV1RejectsUnactionableGeometryWithoutActivation() async throws {
        let (webView, expectedURL) = try await load(html: """
        <!doctype html><html><head><title>V1 actionability</title></head><body style="min-height: 1200px">
        <button id="offscreen" type="button" aria-label="Offscreen action"
          style="position:fixed;left:-1000px;top:20px;width:120px;height:40px">Offscreen</button>
        <button id="right-offscreen" type="button" aria-label="Right offscreen action"
          style="position:fixed;left:900px;top:20px;width:120px;height:40px">Right</button>
        <button id="bottom-offscreen" type="button" aria-label="Bottom offscreen action"
          style="position:fixed;left:20px;top:700px;width:120px;height:40px">Bottom</button>
        <button id="zero-geometry" type="button" aria-label="Zero geometry action"
          style="position:fixed;left:20px;top:20px;width:0;height:0;padding:0;border:0">Zero</button>
        <button id="covered" type="button" aria-label="Covered action"
          style="position:absolute;left:100px;top:100px;width:120px;height:40px">Covered</button>
        <div style="position:absolute;left:100px;top:100px;width:120px;height:40px;z-index:2">Cover</div>
        <button id="no-pointer" type="button" aria-label="No pointer action"
          style="position:absolute;left:300px;top:100px;width:120px;height:40px;pointer-events:none">No pointer</button>
        <button id="descendant-hit" type="button" aria-label="Descendant hit action"
          style="position:absolute;left:500px;top:100px;width:120px;height:40px"><span>Child hit</span></button>
        <script>
        window.clickActivations = [];
        document.addEventListener('click', event => clickActivations.push(event.target.id), true);
        </script>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        let snapshot = try await engine.snapshot(expectedURL: expectedURL)

        for (id, name) in [
            ("offscreen", "Offscreen action"),
            ("right-offscreen", "Right offscreen action"),
            ("bottom-offscreen", "Bottom offscreen action"),
            ("zero-geometry", "Zero geometry action"),
            ("covered", "Covered action"),
            ("no-pointer", "No pointer action"),
        ] {
            let ref = try XCTUnwrap(snapshot.controls.first { $0.name == name }?.ref)
            try await assertClickRejected(
                .changedControl, ref: ref, id: id,
                engine: engine, webView: webView, expectedURL: expectedURL
            )
        }

        let descendant = try XCTUnwrap(snapshot.controls.first { $0.name == "Descendant hit action" })
        XCTAssertEqual(descendant.actions, ["click"])
        try await engine.click(ref: descendant.ref, expectedURL: expectedURL)
        let descendantActivations = try await activationCount("descendant-hit", in: webView)
        XCTAssertEqual(descendantActivations, 1)
    }

    func testClickUsesIsolatedWorldPrimitiveDespitePageRealmClickOverrides() async throws {
        let (webView, expectedURL) = try await load(html: """
        <!doctype html><html><head><title>Hostile click overrides</title></head><body>
        <button id="target" type="button" aria-label="Safe activation">Activate</button>
        <output id="count">0</output>
        <script>
        window.overrideCalls = 0;
        HTMLButtonElement.prototype.click = function() { window.overrideCalls += 1; };
        document.getElementById('target').click = function() { window.overrideCalls += 100; };
        document.getElementById('target').addEventListener('click', () => {
          document.getElementById('count').textContent =
            String(Number(document.getElementById('count').textContent) + 1);
        });
        </script>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        let snapshot = try await engine.snapshot(expectedURL: expectedURL)
        let control = try XCTUnwrap(snapshot.controls.first { $0.name == "Safe activation" })

        try await engine.click(ref: control.ref, expectedURL: expectedURL)

        let clickCount = try await integerValue(
            in: webView, script: "Number(document.getElementById('count').textContent)"
        )
        let overrideCalls = try await integerValue(in: webView, script: "window.overrideCalls")
        XCTAssertEqual(clickCount, 1)
        XCTAssertEqual(overrideCalls, 0)
    }

    func testClickV1RejectsChangedTargetOrAncestorStructureWithoutActivation() async throws {
        let (webView, expectedURL) = try await load(html: """
        <!doctype html><html><head><title>V1 structure</title></head><body>
        <section id="first-parent">
          <button id="reparented" type="button" aria-label="Reparented action">Reparented</button>
        </section>
        <section id="second-parent"></section>
        <section id="ordered">
          <span id="before">Before</span>
          <button id="reordered" type="button" aria-label="Reordered action">Reordered</button>
          <span id="after">After</span>
        </section>
        <section id="ancestor-first">
          <div id="moved-wrapper"><button id="ancestor-moved" type="button"
            aria-label="Ancestor moved action">Ancestor moved</button></div>
        </section>
        <section id="ancestor-second"></section>
        <section id="ancestor-ordered">
          <div id="wrapper-before">Before wrapper</div>
          <div id="reordered-wrapper"><button id="ancestor-reordered" type="button"
            aria-label="Ancestor reordered action">Ancestor reordered</button></div>
          <div id="wrapper-after">After wrapper</div>
        </section>
        <script>
        window.clickActivations = [];
        document.addEventListener('click', event => clickActivations.push(event.target.id), true);
        </script>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        let snapshot = try await engine.snapshot(expectedURL: expectedURL)
        let reparented = try XCTUnwrap(snapshot.controls.first { $0.name == "Reparented action" }?.ref)
        let reordered = try XCTUnwrap(snapshot.controls.first { $0.name == "Reordered action" }?.ref)
        let ancestorMoved = try XCTUnwrap(snapshot.controls.first { $0.name == "Ancestor moved action" }?.ref)
        let ancestorReordered = try XCTUnwrap(snapshot.controls.first { $0.name == "Ancestor reordered action" }?.ref)

        _ = try await webView.evaluateJavaScript("""
        document.getElementById('second-parent').append(document.getElementById('reparented'));
        document.getElementById('ordered').prepend(document.getElementById('reordered'));
        document.getElementById('ancestor-second').append(document.getElementById('moved-wrapper'));
        document.getElementById('ancestor-ordered').prepend(document.getElementById('reordered-wrapper'));
        true;
        """)

        try await assertClickRejected(
            .changedControl, ref: reparented, id: "reparented",
            engine: engine, webView: webView, expectedURL: expectedURL
        )
        try await assertClickRejected(
            .changedControl, ref: reordered, id: "reordered",
            engine: engine, webView: webView, expectedURL: expectedURL
        )
        try await assertClickRejected(
            .changedControl, ref: ancestorMoved, id: "ancestor-moved",
            engine: engine, webView: webView, expectedURL: expectedURL
        )
        try await assertClickRejected(
            .changedControl, ref: ancestorReordered, id: "ancestor-reordered",
            engine: engine, webView: webView, expectedURL: expectedURL
        )
    }

    func testClickRejectsSameURLReplacementDocument() async throws {
        let (webView, expectedURL) = try await load(html: """
        <!doctype html><html><head><title>First</title></head><body>
        <button aria-label="First action">First action</button>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        let snapshot = try await engine.snapshot(expectedURL: expectedURL)
        let ref = try XCTUnwrap(snapshot.controls.first?.ref)

        _ = try await load(
            html: """
            <!doctype html><html><head><title>Second</title></head><body>
            <button aria-label="Second action">Second action</button>
            </body></html>
            """,
            in: webView,
            expectedURL: expectedURL
        )
        await assertEngineError(.staleDocument) {
            try await engine.click(ref: ref, expectedURL: expectedURL)
        }
    }

    func testDocumentOpenCannotReviveAReattachedOriginalElementRef() async throws {
        let (webView, expectedURL) = try await load(html: """
        <!doctype html><html data-clicked="no"><head><title>Original root</title></head><body>
        <button id="target" aria-label="Retained action"
          onclick="document.documentElement.dataset.clicked = 'yes'">Retained action</button>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        let snapshot = try await engine.snapshot(expectedURL: expectedURL)
        let ref = try XCTUnwrap(snapshot.controls.first(where: { $0.name == "Retained action" })?.ref)

        let replacementCompleted = try await webView.evaluateJavaScript("""
        const retained = document.getElementById('target');
        document.open();
        document.write('<!doctype html><html data-clicked="no"><head><title>New root</title></head><body></body></html>');
        document.close();
        document.body.appendChild(retained);
        true;
        """) as? Bool
        XCTAssertEqual(replacementCompleted, true)

        await assertEngineError(.staleDocument) {
            try await engine.click(ref: ref, expectedURL: expectedURL)
        }
        let clickState = try await webView.evaluateJavaScript(
            "document.documentElement.dataset.clicked"
        ) as? String
        XCTAssertEqual(clickState, "no")
    }

    func testInvalidateSynchronouslyRejectsPreviouslyReturnedRefs() async throws {
        let (webView, expectedURL) = try await load(html: """
        <!doctype html><html><head><title>Invalidate</title></head><body>
        <button aria-label="Action">Action</button>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        let snapshot = try await engine.snapshot(expectedURL: expectedURL)
        let ref = try XCTUnwrap(snapshot.controls.first?.ref)

        engine.invalidate()

        await assertEngineError(.staleReference) {
            try await engine.click(ref: ref, expectedURL: expectedURL)
        }
        let refreshed = try await engine.snapshot(expectedURL: expectedURL)
        XCTAssertNotEqual(snapshot.documentID, refreshed.documentID)
    }

    func testClickRejectsDisabledAndSemanticallyChangedControls() async throws {
        let (webView, expectedURL) = try await load(html: """
        <!doctype html><html><head><title>Changes</title></head><body>
        <button id="disabled" aria-label="Disabled" disabled>Disabled</button>
        <button id="changed" aria-label="Before">Before</button>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        let snapshot = try await engine.snapshot(expectedURL: expectedURL)
        let disabledControl = try XCTUnwrap(snapshot.controls.first(where: { $0.name == "Disabled" }))
        XCTAssertEqual(disabledControl.actions, [])
        let disabledRef = disabledControl.ref
        let changedRef = try XCTUnwrap(snapshot.controls.first(where: { $0.name == "Before" })?.ref)

        await assertEngineError(.disabledControl) {
            try await engine.click(ref: disabledRef, expectedURL: expectedURL)
        }
        _ = try await webView.evaluateJavaScript(
            "document.getElementById('changed').setAttribute('aria-label', 'After')"
        )
        await assertEngineError(.changedControl) {
            try await engine.click(ref: changedRef, expectedURL: expectedURL)
        }
    }

    func testFillPreservesUnicodeAndMultilineEventsAndRequiresFreshSnapshot() async throws {
        let priorText = "FORM_PRIOR_TEXT_SECRET"
        let priorNotes = "FORM_PRIOR_NOTES_SECRET"
        let (webView, expectedURL) = try await load(html: """
        <!doctype html><html><head><title>Fill events</title></head><body>
        <label>Query <input id="query" type="text" value="\(priorText)"></label>
        <label>Notes <textarea id="notes">\(priorNotes)</textarea></label>
        <script>
        window.fillEvents = [];
        for (const id of ['query', 'notes']) {
          for (const type of ['input', 'change']) {
            document.getElementById(id).addEventListener(type, event => {
              window.fillEvents.push({ id, type, value: event.target.value });
            });
          }
        }
        </script>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        let first = try await engine.snapshot(expectedURL: expectedURL)
        XCTAssertFalse(first.text.contains(priorText))
        XCTAssertFalse(first.text.contains(priorNotes))
        let notes = try XCTUnwrap(first.controls.first { $0.name == "Notes" })
        XCTAssertEqual(notes.actions, ["fill"])
        let notesRef = notes.ref
        let multiline = "First line é🙂\n第二行"

        try await engine.fill(ref: notesRef, text: multiline, expectedURL: expectedURL)

        let firstNotesValue = try await fieldValue("notes", in: webView)
        let firstEvents = try await fillEventSummary(in: webView)
        XCTAssertEqual(firstNotesValue, multiline)
        XCTAssertEqual(firstEvents, [
            "notes:input:\(multiline)",
            "notes:change:\(multiline)",
        ])
        await assertEngineError(.changedValue) {
            try await engine.fill(ref: notesRef, text: "must not apply", expectedURL: expectedURL)
        }
        let refusedNotesValue = try await fieldValue("notes", in: webView)
        let refusedEvents = try await fillEventSummary(in: webView)
        XCTAssertEqual(refusedNotesValue, multiline)
        XCTAssertEqual(refusedEvents.count, 2)

        let second = try await engine.snapshot(expectedURL: expectedURL)
        XCTAssertFalse(second.text.contains(multiline))
        let query = try XCTUnwrap(second.controls.first { $0.name == "Query" })
        XCTAssertEqual(query.actions, ["fill"])
        let queryRef = query.ref
        let notesRefreshed = try XCTUnwrap(second.controls.first { $0.name == "Notes" }?.ref)
        XCTAssertNotEqual(notesRef, notesRefreshed)
        let unicode = "café λ🙂"
        try await engine.fill(ref: queryRef, text: unicode, expectedURL: expectedURL)
        let queryValue = try await fieldValue("query", in: webView)
        let queryEvents = try await fillEventSummary(in: webView)
        XCTAssertEqual(queryValue, unicode)
        XCTAssertEqual(Array(queryEvents.suffix(2)), [
            "query:input:\(unicode)",
            "query:change:\(unicode)",
        ])

        let third = try await engine.snapshot(expectedURL: expectedURL)
        let latestNotesRef = try XCTUnwrap(third.controls.first { $0.name == "Notes" }?.ref)
        let replacement = "Fresh snapshot\npermits replacement"
        try await engine.fill(ref: latestNotesRef, text: replacement, expectedURL: expectedURL)
        let replacementValue = try await fieldValue("notes", in: webView)
        XCTAssertEqual(replacementValue, replacement)
    }

    func testFillRefusesExternallyChangedValueWithoutMutation() async throws {
        let (webView, expectedURL) = try await load(html: """
        <!doctype html><html><head><title>Changed value</title></head><body>
        <label>Search <input id="search" type="search" value="captured-secret"
          oninput="document.documentElement.dataset.events = 'input'"
          onchange="document.documentElement.dataset.events += ',change'"></label>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        let snapshot = try await engine.snapshot(expectedURL: expectedURL)
        XCTAssertFalse(snapshot.text.contains("captured-secret"))
        let ref = try XCTUnwrap(snapshot.controls.first { $0.name == "Search" }?.ref)
        _ = try await webView.evaluateJavaScript(
            "document.getElementById('search').value = 'human-edit'; true"
        )

        await assertEngineError(.changedValue) {
            try await engine.fill(ref: ref, text: "agent-edit", expectedURL: expectedURL)
        }

        let currentValue = try await fieldValue("search", in: webView)
        let events = try await webView.evaluateJavaScript(
            "document.documentElement.dataset.events"
        ) as? String
        XCTAssertEqual(currentValue, "human-edit")
        XCTAssertNil(events)
    }

    func testFillUsesElementIdentityAndDoesNotRetargetReplacement() async throws {
        let (webView, expectedURL) = try await load(html: """
        <!doctype html><html><head><title>Fill identity</title></head><body>
        <label>Target <input id="target" type="text" value="original"
          oninput="document.documentElement.dataset.events = 'input'"></label>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        let first = try await engine.snapshot(expectedURL: expectedURL)
        let oldRef = try XCTUnwrap(first.controls.first { $0.name == "Target" }?.ref)
        _ = try await webView.evaluateJavaScript("""
        const old = document.getElementById('target');
        old.replaceWith(old.cloneNode(true));
        true;
        """)

        await assertEngineError(.staleReference) {
            try await engine.fill(ref: oldRef, text: "must not apply", expectedURL: expectedURL)
        }
        let replacementValue = try await fieldValue("target", in: webView)
        let refusedEvents = try await webView.evaluateJavaScript(
            "document.documentElement.dataset.events"
        ) as? String
        XCTAssertEqual(replacementValue, "original")
        XCTAssertNil(refusedEvents)

        let fresh = try await engine.snapshot(expectedURL: expectedURL)
        let newRef = try XCTUnwrap(fresh.controls.first { $0.name == "Target" }?.ref)
        XCTAssertNotEqual(oldRef, newRef)
        try await engine.fill(ref: newRef, text: "accepted", expectedURL: expectedURL)
        let acceptedValue = try await fieldValue("target", in: webView)
        XCTAssertEqual(acceptedValue, "accepted")
    }

    func testFillRefusesDisabledReadonlyAndSensitiveInputsWithoutMutation() async throws {
        let secrets = [
            "disabled-secret", "readonly-secret", "password-secret",
            "username-secret", "payment-secret",
        ]
        let (webView, expectedURL) = try await load(html: """
        <!doctype html><html><head><title>Unsupported fields</title></head><body>
        <input id="disabled" aria-label="Disabled" value="disabled-secret" disabled>
        <input id="readonly" aria-label="Readonly" value="readonly-secret" readonly>
        <input id="password" aria-label="Password" type="password" value="password-secret">
        <input id="file" aria-label="File" type="file">
        <input id="username" aria-label="Username" value="username-secret" autocomplete="username">
        <input id="payment" aria-label="Payment" value="payment-secret" autocomplete="cc-number">
        <script>
        window.refusedEvents = [];
        for (const element of document.querySelectorAll('input')) {
          element.addEventListener('input', () => window.refusedEvents.push(element.id + ':input'));
          element.addEventListener('change', () => window.refusedEvents.push(element.id + ':change'));
        }
        </script>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        await assertEngineError(.needsUser) { _ = try await engine.snapshot(expectedURL: expectedURL) }
        _ = try await webView.evaluateJavaScript("document.getElementById('password').hidden=true; document.getElementById('payment').hidden=true; true")
        let snapshot = try await engine.snapshot(expectedURL: expectedURL)
        for secret in secrets {
            XCTAssertFalse(snapshot.text.contains(secret), "Snapshot leaked \(secret)")
        }
        let cases: [(String, String, NativeBrowserDOMEngineError)] = [
            ("Disabled", "disabled", .disabledControl),
            ("Readonly", "readonly", .unsupportedControl),
            ("File", "file", .unsupportedControl),
            ("Username", "username", .unsupportedControl),
        ]
        for (name, id, error) in cases {
            let ref = try XCTUnwrap(snapshot.controls.first { $0.name == name }?.ref)
            let before = try await fieldValue(id, in: webView)
            await assertEngineError(error) {
                try await engine.fill(ref: ref, text: "replacement", expectedURL: expectedURL)
            }
            let after = try await fieldValue(id, in: webView)
            XCTAssertEqual(after, before, name)
        }
        let eventCount = try await webView.evaluateJavaScript(
            "window.refusedEvents.length"
        ) as? NSNumber
        XCTAssertEqual(eventCount?.intValue, 0)
    }

    func testFillRejectsUTF16MaxLengthAndSingleLineSanitizationWithoutMutation() async throws {
        let (webView, expectedURL) = try await load(html: """
        <!doctype html><html><head><title>Invalid fill text</title></head><body>
        <label>Limited <input id="limited" value="old" maxlength="3"></label>
        <label>Single line <input id="single" type="email" value="before@example.com"></label>
        <script>
        window.invalidEvents = [];
        for (const element of document.querySelectorAll('input')) {
          element.addEventListener('input', () => window.invalidEvents.push(element.id + ':input'));
          element.addEventListener('change', () => window.invalidEvents.push(element.id + ':change'));
        }
        </script>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        let snapshot = try await engine.snapshot(expectedURL: expectedURL)
        XCTAssertFalse(snapshot.text.contains("before@example.com"))
        let limited = try XCTUnwrap(snapshot.controls.first { $0.name == "Limited" }?.ref)
        let single = try XCTUnwrap(snapshot.controls.first { $0.name == "Single line" }?.ref)

        await assertEngineError(.invalidText) {
            // Two emoji are eight UTF-8 bytes but four UTF-16 code units, so
            // they exceed the DOM maxlength of three.
            try await engine.fill(ref: limited, text: "🙂🙂", expectedURL: expectedURL)
        }
        await assertEngineError(.invalidText) {
            // A single-line input silently removes CR/LF. The detached setter
            // probe must reject that lossy transformation before mutation.
            try await engine.fill(ref: single, text: "first\r\nsecond", expectedURL: expectedURL)
        }

        let limitedValue = try await fieldValue("limited", in: webView)
        let singleValue = try await fieldValue("single", in: webView)
        XCTAssertEqual(limitedValue, "old")
        XCTAssertEqual(singleValue, "before@example.com")
        let eventCount = try await webView.evaluateJavaScript(
            "window.invalidEvents.length"
        ) as? NSNumber
        XCTAssertEqual(eventCount?.intValue, 0)
    }

    func testFillRefusesChangedFormOwnerWithoutMutation() async throws {
        let (webView, expectedURL) = try await load(html: """
        <!doctype html><html><head><title>Form owner</title></head><body>
        <form id="first"><input id="owned" aria-label="Owned field" value="before"></form>
        <form id="second"></form>
        <script>
        window.ownerEvents = [];
        const owned = document.getElementById('owned');
        owned.addEventListener('input', () => window.ownerEvents.push('input'));
        owned.addEventListener('change', () => window.ownerEvents.push('change'));
        </script>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        let snapshot = try await engine.snapshot(expectedURL: expectedURL)
        let ref = try XCTUnwrap(snapshot.controls.first { $0.name == "Owned field" }?.ref)
        _ = try await webView.evaluateJavaScript(
            "document.getElementById('second').appendChild(document.getElementById('owned')); true"
        )

        await assertEngineError(.changedValue) {
            try await engine.fill(ref: ref, text: "must not apply", expectedURL: expectedURL)
        }

        let value = try await fieldValue("owned", in: webView)
        let eventCount = try await webView.evaluateJavaScript(
            "window.ownerEvents.length"
        ) as? NSNumber
        XCTAssertEqual(value, "before")
        XCTAssertEqual(eventCount?.intValue, 0)
    }

    func testFillStopsChangeEventWhenInputHandlerReplacesElement() async throws {
        let (webView, expectedURL) = try await load(html: """
        <!doctype html><html><head><title>Event mutation</title></head><body>
        <input id="mutating" aria-label="Mutating field" value="before">
        <script>
        window.mutationEvents = [];
        const field = document.getElementById('mutating');
        field.addEventListener('input', event => {
          window.mutationEvents.push('input:' + event.target.value);
          event.target.replaceWith(event.target.cloneNode(true));
        });
        field.addEventListener('change', () => window.mutationEvents.push('change'));
        </script>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        let snapshot = try await engine.snapshot(expectedURL: expectedURL)
        let ref = try XCTUnwrap(snapshot.controls.first { $0.name == "Mutating field" }?.ref)

        try await engine.fill(ref: ref, text: "replacement", expectedURL: expectedURL)

        let encodedEvents = try await webView.evaluateJavaScript(
            "JSON.stringify(window.mutationEvents)"
        ) as? String
        let events = try JSONDecoder().decode(
            [String].self,
            from: Data(try XCTUnwrap(encodedEvents).utf8)
        )
        XCTAssertEqual(events, ["input:replacement"])
        await assertEngineError(.staleReference) {
            try await engine.fill(ref: ref, text: "second", expectedURL: expectedURL)
        }
    }

    func testMultipleEmailFillRejectsSanitizationAndChangedMultipleAttribute() async throws {
        let prior = "first@example.com,second@example.com"
        let (webView, expectedURL) = try await load(html: """
        <!doctype html><html><head><title>Multiple email</title></head><body>
        <label>Recipients <input id="recipients" type="email" multiple value="\(prior)"></label>
        <script>
        window.emailEvents = [];
        const recipients = document.getElementById('recipients');
        recipients.addEventListener('input', () => window.emailEvents.push('input'));
        recipients.addEventListener('change', () => window.emailEvents.push('change'));
        </script>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        let first = try await engine.snapshot(expectedURL: expectedURL)
        XCTAssertFalse(first.text.contains(prior))
        let ref = try XCTUnwrap(first.controls.first { $0.name == "Recipients" }?.ref)

        await assertEngineError(.invalidText) {
            try await engine.fill(
                ref: ref,
                text: "alpha@example.com, beta@example.com",
                expectedURL: expectedURL
            )
        }
        let valueAfterSanitizationRefusal = try await fieldValue("recipients", in: webView)
        let eventsAfterSanitizationRefusal = try await emailEventSummary(in: webView)
        XCTAssertEqual(valueAfterSanitizationRefusal, prior)
        XCTAssertTrue(eventsAfterSanitizationRefusal.isEmpty)

        let canonical = "alpha@example.com,beta@example.com"
        try await engine.fill(ref: ref, text: canonical, expectedURL: expectedURL)
        let acceptedValue = try await fieldValue("recipients", in: webView)
        let acceptedEvents = try await emailEventSummary(in: webView)
        XCTAssertEqual(acceptedValue, canonical)
        XCTAssertEqual(acceptedEvents, ["input", "change"])

        let fresh = try await engine.snapshot(expectedURL: expectedURL)
        let freshRef = try XCTUnwrap(fresh.controls.first { $0.name == "Recipients" }?.ref)
        _ = try await webView.evaluateJavaScript(
            "document.getElementById('recipients').multiple = false; true"
        )
        await assertEngineError(.changedValue) {
            try await engine.fill(ref: freshRef, text: "third@example.com", expectedURL: expectedURL)
        }
        let valueAfterAttributeChange = try await fieldValue("recipients", in: webView)
        let eventsAfterAttributeChange = try await emailEventSummary(in: webView)
        XCTAssertEqual(valueAfterAttributeChange, canonical)
        XCTAssertEqual(eventsAfterAttributeChange, ["input", "change"])
    }

    func testSelectOptionUsesRetainedRealOptionDispatchesEventsAndRequiresFreshSnapshot() async throws {
        let (webView, expectedURL) = try await load(html: """
        <!doctype html><html><head><title>Select option</title></head><body>
        <label>Scope <select id="scope" multiple>
          <option value="RAW_VALUE_ONE" selected>One</option>
          <option value="RAW_VALUE_TWO_🌵">Two 🌵</option>
          <option value="RAW_VALUE_EXTRA" selected>Extra</option>
        </select></label>
        <script>
        window.selectEvents = [];
        const scope = document.getElementById('scope');
        for (const type of ['input', 'change']) {
          scope.addEventListener(type, event => window.selectEvents.push(type + ':' + event.target.value));
        }
        </script>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        let first = try await engine.snapshot(expectedURL: expectedURL)
        let encoded = String(decoding: try JSONEncoder().encode(first), as: UTF8.self)
        XCTAssertFalse(encoded.contains("RAW_VALUE"))
        XCTAssertFalse(encoded.contains("selected"))
        let control = try XCTUnwrap(first.controls.first { $0.name == "Scope" })
        XCTAssertEqual(control.actions, ["selectOption"])
        let ref = control.ref
        let optionRef = try XCTUnwrap(control.options?.first { $0.name == "Two 🌵" }?.optionRef)

        try await engine.selectOption(ref: ref, optionRef: optionRef, expectedURL: expectedURL)

        let selected = try await webView.evaluateJavaScript(
            "JSON.stringify(Array.from(document.getElementById('scope').selectedOptions, option => option.value))"
        ) as? String
        XCTAssertEqual(selected, #"["RAW_VALUE_TWO_🌵"]"#)
        let events = try await webView.evaluateJavaScript(
            "JSON.stringify(window.selectEvents)"
        ) as? String
        XCTAssertEqual(events, #"["input:RAW_VALUE_TWO_🌵","change:RAW_VALUE_TWO_🌵"]"#)
        await assertEngineError(.staleReference) {
            try await engine.selectOption(ref: ref, optionRef: optionRef, expectedURL: expectedURL)
        }

        let fresh = try await engine.snapshot(expectedURL: expectedURL)
        let freshControl = try XCTUnwrap(fresh.controls.first { $0.name == "Scope" })
        let freshRef = freshControl.ref
        let freshOptionRef = try XCTUnwrap(freshControl.options?.first { $0.name == "Two 🌵" }?.optionRef)
        XCTAssertNotEqual(freshRef, ref)
        XCTAssertNotEqual(freshOptionRef, optionRef)
        try await engine.selectOption(ref: freshRef, optionRef: freshOptionRef, expectedURL: expectedURL)
        let unchangedEvents = try await webView.evaluateJavaScript(
            "JSON.stringify(window.selectEvents)"
        ) as? String
        XCTAssertEqual(unchangedEvents, #"["input:RAW_VALUE_TWO_🌵","change:RAW_VALUE_TWO_🌵"]"#)
    }

    func testSelectOptionUsesExactDuplicateOptionAndRejectsMissingDisabledOrChangedOptions() async throws {
        let (webView, expectedURL) = try await load(html: """
        <!doctype html><html><head><title>Select refusal</title></head><body>
        <label>Target <select id="target">
          <option value="accepted" selected>Accepted</option>
          <option value="disabled" disabled>Disabled</option>
          <optgroup label="Unavailable" disabled><option value="group-disabled">Group disabled</option></optgroup>
          <option value="duplicate">Duplicate A</option><option value="duplicate">Duplicate B</option>
        </select></label>
        <label>Disabled select <select id="disabled-select" disabled><option value="x">X</option></select></label>
        <label>Text field <input id="text" value="before"></label>
        <script>
        window.refusedSelectEvents = [];
        document.getElementById('target').addEventListener('input', () => window.refusedSelectEvents.push('input'));
        document.getElementById('target').addEventListener('change', () => window.refusedSelectEvents.push('change'));
        </script>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        let first = try await engine.snapshot(expectedURL: expectedURL)
        let targetRef = try XCTUnwrap(first.controls.first { $0.name == "Target" }?.ref)
        let targetOptions = try XCTUnwrap(first.controls.first { $0.name == "Target" }?.options)
        let acceptedRef = try XCTUnwrap(targetOptions.first { $0.name == "Accepted" }?.optionRef)
        let disabledRef = try XCTUnwrap(targetOptions.first { $0.name == "Disabled" }?.optionRef)
        let groupDisabledRef = try XCTUnwrap(targetOptions.first { $0.name == "Group disabled" }?.optionRef)
        let duplicateBRef = try XCTUnwrap(targetOptions.first { $0.name == "Duplicate B" }?.optionRef)
        let disabledSelect = try XCTUnwrap(first.controls.first { $0.name == "Disabled select" })
        let disabledSelectRef = disabledSelect.ref
        let disabledSelectOptionRef = try XCTUnwrap(disabledSelect.options?.first?.optionRef)
        let textRef = try XCTUnwrap(first.controls.first { $0.name == "Text field" }?.ref)

        await assertEngineError(.missingOption) {
            try await engine.selectOption(ref: targetRef, optionRef: "bo_00000000-0000-0000-0000-000000000000", expectedURL: expectedURL)
        }
        await assertEngineError(.disabledOption) {
            try await engine.selectOption(ref: targetRef, optionRef: disabledRef, expectedURL: expectedURL)
        }
        await assertEngineError(.disabledOption) {
            try await engine.selectOption(ref: targetRef, optionRef: groupDisabledRef, expectedURL: expectedURL)
        }
        await assertEngineError(.disabledControl) {
            try await engine.selectOption(ref: disabledSelectRef, optionRef: disabledSelectOptionRef, expectedURL: expectedURL)
        }
        await assertEngineError(.unsupportedControl) {
            try await engine.selectOption(ref: textRef, optionRef: acceptedRef, expectedURL: expectedURL)
        }

        // Duplicate private values remain unambiguous because selection is by
        // the exact retained option element, never by its undisclosed value.
        try await engine.selectOption(ref: targetRef, optionRef: duplicateBRef, expectedURL: expectedURL)
        let duplicateValue = try await fieldValue("target", in: webView)
        XCTAssertEqual(duplicateValue, "duplicate")
        _ = try await webView.evaluateJavaScript("window.refusedSelectEvents = []; true")

        let labelSnapshot = try await engine.snapshot(expectedURL: expectedURL)
        let labelControl = try XCTUnwrap(labelSnapshot.controls.first { $0.name == "Target" })
        let labelAccepted = try XCTUnwrap(labelControl.options?.first { $0.name == "Accepted" }?.optionRef)
        _ = try await webView.evaluateJavaScript(
            "document.querySelector('#target option[value=accepted]').label = 'Relabeled'; true"
        )
        await assertEngineError(.changedControl) {
            try await engine.selectOption(ref: labelControl.ref, optionRef: labelAccepted, expectedURL: expectedURL)
        }
        _ = try await webView.evaluateJavaScript(
            "document.querySelector('#target option[value=accepted]').label = 'Accepted'; true"
        )

        let orderSnapshot = try await engine.snapshot(expectedURL: expectedURL)
        let orderControl = try XCTUnwrap(orderSnapshot.controls.first { $0.name == "Target" })
        let orderAccepted = try XCTUnwrap(orderControl.options?.first { $0.name == "Accepted" }?.optionRef)
        _ = try await webView.evaluateJavaScript(
            "document.getElementById('target').append(document.getElementById('target').options[0]); true"
        )
        await assertEngineError(.changedControl) {
            try await engine.selectOption(ref: orderControl.ref, optionRef: orderAccepted, expectedURL: expectedURL)
        }
        _ = try await webView.evaluateJavaScript("""
        document.getElementById('target').insertBefore(
          document.getElementById('target').options[document.getElementById('target').options.length - 1],
          document.getElementById('target').options[0]
        ); true;
        """)

        let valueSnapshot = try await engine.snapshot(expectedURL: expectedURL)
        let valueControl = try XCTUnwrap(valueSnapshot.controls.first { $0.name == "Target" })
        let valueAccepted = try XCTUnwrap(valueControl.options?.first { $0.name == "Accepted" }?.optionRef)
        _ = try await webView.evaluateJavaScript(
            "document.querySelector('#target option[value=accepted]').value = 'changed-raw-value'; true"
        )
        await assertEngineError(.changedControl) {
            try await engine.selectOption(ref: valueControl.ref, optionRef: valueAccepted, expectedURL: expectedURL)
        }
        _ = try await webView.evaluateJavaScript(
            "document.querySelector('#target option[value=changed-raw-value]').value = 'accepted'; true"
        )

        let disabledSnapshot = try await engine.snapshot(expectedURL: expectedURL)
        let enabledControl = try XCTUnwrap(disabledSnapshot.controls.first { $0.name == "Target" })
        let enabledAccepted = try XCTUnwrap(enabledControl.options?.first { $0.name == "Accepted" }?.optionRef)
        _ = try await webView.evaluateJavaScript(
            "document.querySelector('#target option[value=accepted]').disabled = true; true"
        )
        await assertEngineError(.changedControl) {
            try await engine.selectOption(ref: enabledControl.ref, optionRef: enabledAccepted, expectedURL: expectedURL)
        }
        _ = try await webView.evaluateJavaScript(
            "document.querySelector('#target option[value=accepted]').disabled = false; true"
        )

        let replacementSnapshot = try await engine.snapshot(expectedURL: expectedURL)
        let replacementControl = try XCTUnwrap(replacementSnapshot.controls.first { $0.name == "Target" })
        let replacementAccepted = try XCTUnwrap(replacementControl.options?.first { $0.name == "Accepted" }?.optionRef)
        _ = try await webView.evaluateJavaScript("""
        const old = document.querySelector('#target option[value="accepted"]');
        old.replaceWith(old.cloneNode(true)); true;
        """)
        await assertEngineError(.changedControl) {
            try await engine.selectOption(ref: replacementControl.ref, optionRef: replacementAccepted, expectedURL: expectedURL)
        }

        let fresh = try await engine.snapshot(expectedURL: expectedURL)
        let freshControl = try XCTUnwrap(fresh.controls.first { $0.name == "Target" })
        let freshRef = freshControl.ref
        let freshAccepted = try XCTUnwrap(freshControl.options?.first { $0.name == "Accepted" }?.optionRef)
        _ = try await webView.evaluateJavaScript(
            "document.getElementById('target').value = 'duplicate'; true"
        )
        await assertEngineError(.changedValue) {
            try await engine.selectOption(ref: freshRef, optionRef: freshAccepted, expectedURL: expectedURL)
        }
        let currentValue = try await fieldValue("target", in: webView)
        let eventCount = try await webView.evaluateJavaScript(
            "window.refusedSelectEvents.length"
        ) as? NSNumber
        XCTAssertEqual(currentValue, "duplicate")
        XCTAssertEqual(eventCount?.intValue, 0)
    }

    func testSelectOptionOmitsOversizedAndGloballyPartialOptionDisclosure() async throws {
        let tooMany = (0...NativeBrowserDOMEngine.maximumOptionsPerSelect).map {
            "<option value='too-\($0)'>Too \($0)</option>"
        }.joined()
        let bounded = (0..<5).map { selectIndex in
            let options = (0..<NativeBrowserDOMEngine.maximumOptionsPerSelect).map { optionIndex in
                "<option value='raw-\(selectIndex)-\(optionIndex)'>O\(optionIndex)</option>"
            }.joined()
            return "<select aria-label='Bounded \(selectIndex)'>\(options)</select>"
        }.joined()
        let html = """
        <!doctype html><html><head><title>Bounded options</title></head><body>
        <select aria-label="Too many">\(tooMany)</select>
        <select aria-label="Huge label"><option value="raw-huge">\(String(repeating: "L", count: 257))</option></select>
        <select aria-label="Huge value" id="huge-value"><option>Value</option></select>
        <select aria-label="NUL label" id="nul-label"><option>NUL</option></select>
        <select aria-label="Ill-formed label" id="ill-formed-label"><option>Surrogate</option></select>
        \(bounded)
        </body></html>
        """
        let (webView, expectedURL) = try await load(html: html)
        _ = try await webView.evaluateJavaScript("""
        const valueSetter = Object.getOwnPropertyDescriptor(HTMLOptionElement.prototype, 'value').set;
        const labelSetter = Object.getOwnPropertyDescriptor(HTMLOptionElement.prototype, 'label').set;
        valueSetter.call(document.querySelector('#huge-value option'), 'V'.repeat(8193));
        labelSetter.call(document.querySelector('#nul-label option'), 'Before' + String.fromCharCode(0) + 'After');
        labelSetter.call(document.querySelector('#ill-formed-label option'), 'Before' + String.fromCharCode(0xD800) + 'After');
        true;
        """)
        let snapshot = try await NativeBrowserDOMEngine(webView: webView).snapshot(expectedURL: expectedURL)

        XCTAssertNil(snapshot.controls.first { $0.name == "Too many" })
        XCTAssertNil(snapshot.controls.first { $0.name == "Huge label" })
        XCTAssertNil(snapshot.controls.first { $0.name == "Huge value" })
        XCTAssertNil(snapshot.controls.first { $0.name == "NUL label" })
        XCTAssertNil(snapshot.controls.first { $0.name == "Ill-formed label" })
        XCTAssertNil(snapshot.controls.first { $0.name == "Bounded 4" })
        let disclosed = snapshot.controls.filter { $0.name.hasPrefix("Bounded ") }
        XCTAssertFalse(disclosed.isEmpty)
        XCTAssertTrue(disclosed.allSatisfy {
            $0.options?.count == NativeBrowserDOMEngine.maximumOptionsPerSelect
        })
        XCTAssertLessThanOrEqual(
            disclosed.reduce(0) { $0 + ($1.options?.count ?? 0) },
            NativeBrowserDOMEngine.maximumOptionsPerSnapshot
        )
        let json = try JSONEncoder().encode(snapshot)
        XCTAssertLessThanOrEqual(json.count, NativeBrowserDOMEngine.maximumSnapshotBytes)
        XCTAssertFalse(String(decoding: json, as: UTF8.self).contains("raw-"))
    }

    func testSelectOptionIgnoresHostilePageRealmOptionPrototypeOverrides() async throws {
        let (webView, expectedURL) = try await load(html: """
        <!doctype html><html><head><title>Hostile select</title></head><body>
        <select aria-label="Safe scope" id="scope">
          <option id="first" value="RAW_FIRST" selected>First label</option>
          <option id="second" value="RAW_SECOND">Second label</option>
        </select>
        <script>
        for (const property of ['value', 'label', 'disabled', 'selected']) {
          try { Object.defineProperty(HTMLOptionElement.prototype, property, {
            configurable: true,
            get() { throw new Error('page realm getter must not run'); },
            set() { throw new Error('page realm setter must not run'); }
          }); } catch {}
        }
        </script>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        let snapshot = try await engine.snapshot(expectedURL: expectedURL)
        let control = try XCTUnwrap(snapshot.controls.first { $0.name == "Safe scope" })
        let optionRef = try XCTUnwrap(control.options?.first { $0.name == "Second label" }?.optionRef)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self).contains("RAW_"))

        try await engine.selectOption(ref: control.ref, optionRef: optionRef, expectedURL: expectedURL)

        let selectedID = try await webView.evaluateJavaScript(
            "document.getElementById('scope').selectedOptions[0].id"
        ) as? String
        XCTAssertEqual(selectedID, "second")
    }

    func testBrowser287UnrelatedMutationRefusesPreviouslyInspectedAction() async throws {
        let (webView, url) = try await load(html: "<html><body><p id='status'>Before</p><button onclick='window.activated=true'>Continue</button></body></html>")
        let engine = NativeBrowserDOMEngine(webView: webView)
        let snapshot = try await engine.snapshot(expectedURL: url)
        let ref = try XCTUnwrap(snapshot.controls.first?.ref)
        _ = try await webView.evaluateJavaScript("document.getElementById('status').textContent='Changed'; true")
        do {
            try await engine.click(ref: ref, expectedURL: url)
            XCTFail("A changed page must require a fresh snapshot")
        } catch { XCTAssertEqual(error as? NativeBrowserDOMEngineError, .staleDocument) }
        let activated = try await webView.evaluateJavaScript("window.activated === true") as? Bool
        XCTAssertEqual(activated, false)
    }

    func testBrowser287SensitiveAndCaptchaPagesNeedUserBeforeAnyAction() async throws {
        for field in ["<input type='password'>", "<div class='g-recaptcha'>Verify you are human</div>", "<input autocomplete='one-time-code'>", "<input autocomplete='cc-number'>", "<label>Credit card number<input></label>", "<label>One-time verification code<input></label>"] {
            let (webView, url) = try await load(html: "<html><body>\(field)<button>Continue</button></body></html>")
            let engine = NativeBrowserDOMEngine(webView: webView)
            do {
                _ = try await engine.snapshot(expectedURL: url)
                XCTFail("Sensitive pages must return needs the user")
            } catch { XCTAssertTrue(error.localizedDescription.contains("user")) }
        }
    }

    func testBrowser287FixtureDivAffordancesExposeOpaqueActionTargets() async throws {
        let (webView, url) = try await load(html: """
        <html><body>
        <div id="hover" tabindex="0" onmouseenter="this.textContent='Hovered'">Hover target</div>
        <div id="drag-source" draggable="true">Drag source</div>
        <div id="drop-target" ondragover="event.preventDefault()" ondrop="event.preventDefault();this.textContent='Dropped'">Drop target</div>
        </body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        var snapshot = try await engine.snapshot(expectedURL: url)
        let hover = try XCTUnwrap(snapshot.controls.first { $0.name == "Hover target" })
        _ = try await engine.governedAction("hover", ref: hover.ref, expectedURL: url)
        snapshot = try await engine.snapshot(expectedURL: url)
        let source = try XCTUnwrap(snapshot.controls.first { $0.name == "Drag source" })
        let target = try XCTUnwrap(snapshot.controls.first { $0.name == "Drop target" })
        _ = try await engine.governedAction("drag", ref: source.ref, targetRef: target.ref, expectedURL: url)
        let result = try await webView.evaluateJavaScript("document.getElementById('drop-target').textContent") as? String
        XCTAssertEqual(result, "Dropped")
    }

    func testBrowser300DefaultTypeReplacesPrefilledSearch() async throws {
        let (webView, url) = try await load(html: "<html><body><input id='query' aria-label='Search' type='search' value='same query'></body></html>")
        let engine = NativeBrowserDOMEngine(webView: webView)
        let snapshot = try await engine.snapshot(expectedURL: url)
        let field = try XCTUnwrap(snapshot.controls.first { $0.name == "Search" })
        let receipt = try await engine.governedAction("type", ref: field.ref, text: "same query", expectedURL: url)
        XCTAssertEqual(receipt.mode, "replace")
        XCTAssertEqual(receipt.finalValueLength, 10)
        let final = try await fieldValue("query", in: webView)
        XCTAssertEqual(final, "same query")
    }

    func testBrowser287FormTypingAppendingAndSubmitUseCurrentRefs() async throws {
        let (webView, url) = try await load(html: """
        <html><body><form onsubmit="event.preventDefault(); document.getElementById('result').textContent='Submitted '+this.elements.namedItem('name').value">
        <input name="name" aria-label="Name" value="A"><button type="submit">Submit</button></form><output id="result">Waiting</output></body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        let first = try await engine.snapshot(expectedURL: url)
        let name = try XCTUnwrap(first.controls.first { $0.name == "Name" })
        let receipt = try await engine.governedAction("type", ref: name.ref, text: "da", mode: "append", expectedURL: url)
        XCTAssertEqual(receipt.mode, "append")
        XCTAssertEqual(receipt.finalValueLength, 3)
        let second = try await engine.snapshot(expectedURL: url)
        let submit = try XCTUnwrap(second.controls.first { $0.name == "Submit" })
        XCTAssertTrue(submit.actions.contains("click"))
        try await engine.click(ref: submit.ref, expectedURL: url)
        let text = try await webView.evaluateJavaScript("document.getElementById('result').textContent") as? String
        XCTAssertEqual(text, "Submitted Ada")
    }

    func testBrowser287MultiFieldValidationPrecedesEveryWrite() async throws {
        let (webView, url) = try await load(html: "<html><body><input id='first' aria-label='First' value='old'><input id='second' aria-label='Second' disabled value='keep'></body></html>")
        let engine = NativeBrowserDOMEngine(webView: webView)
        let snapshot = try await engine.snapshot(expectedURL: url)
        let first = try XCTUnwrap(snapshot.controls.first { $0.name == "First" })
        let second = try XCTUnwrap(snapshot.controls.first { $0.name == "Second" })
        await assertEngineError(.disabledControl) {
            _ = try await engine.governedAction("fillForm", fields: [.init(ref: first.ref, text: "new"), .init(ref: second.ref, text: "new")], expectedURL: url)
        }
        let value = try await fieldValue("first", in: webView)
        XCTAssertEqual(value, "old")
    }

    func testBrowser287SemanticFindHoverDragAndKeyReportEffects() async throws {
        let (webView, url) = try await load(html: """
        <html><body><p>VISIBLE RESULT</p><p hidden>HIDDEN RESULT</p>
        <button draggable="true" aria-label="Source" onmouseover="window.hovered=true">Source</button>
        <button aria-label="Destination" ondrop="window.dropped=true">Destination</button>
        <input id="edit" aria-label="Edit" value="A🙂"></body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        var snapshot = try await engine.snapshot(expectedURL: url)
        let visible = try await engine.governedAction("find", text: "VISIBLE RESULT", expectedURL: url)
        let hidden = try await engine.governedAction("find", text: "HIDDEN RESULT", expectedURL: url)
        XCTAssertTrue(visible.matched); XCTAssertFalse(hidden.matched)
        let source = try XCTUnwrap(snapshot.controls.first { $0.name == "Source" })
        let destination = try XCTUnwrap(snapshot.controls.first { $0.name == "Destination" })
        _ = try await engine.governedAction("hover", ref: source.ref, expectedURL: url)
        _ = try await engine.governedAction("drag", ref: source.ref, targetRef: destination.ref, expectedURL: url)
        let hovered = try await webView.evaluateJavaScript("window.hovered===true") as? Bool
        let dropped = try await webView.evaluateJavaScript("window.dropped===true") as? Bool
        XCTAssertEqual(hovered, true); XCTAssertEqual(dropped, true)
        snapshot = try await engine.snapshot(expectedURL: url)
        let edit = try XCTUnwrap(snapshot.controls.first { $0.name == "Edit" })
        _ = try await engine.governedAction("pressKey", ref: edit.ref, key: "End", expectedURL: url)
        _ = try await engine.governedAction("pressKey", ref: edit.ref, key: "Backspace", expectedURL: url)
        let value = try await fieldValue("edit", in: webView)
        XCTAssertEqual(value, "A")
    }

    func testBrowser287WheelHonorsPageCancellationAndScrollsVisibleViewport() async throws {
        let (webView, url) = try await load(html: """
        <html><body style="margin:0"><main style="height:9000px">Wheel fixture</main>
        <script>window.cancelWheel=true;window.wheels=0;document.addEventListener('wheel',event=>{window.wheels++;if(window.cancelWheel)event.preventDefault()},{passive:false});</script></body></html>
        """)
        let engine = NativeBrowserDOMEngine(webView: webView)
        _ = try await engine.snapshot(expectedURL: url)
        _ = try await engine.governedAction("wheel", deltaY: 500, expectedURL: url)
        let cancelledY = try await integerValue(in: webView, script: "Math.round(scrollY)")
        XCTAssertEqual(cancelledY, 0)
        _ = try await webView.evaluateJavaScript("window.cancelWheel=false;true")
        _ = try await engine.governedAction("wheel", deltaY: 500, expectedURL: url)
        let scrolledY = try await integerValue(in: webView, script: "Math.round(scrollY)")
        let events = try await integerValue(in: webView, script: "window.wheels")
        XCTAssertGreaterThanOrEqual(scrolledY, 500)
        XCTAssertEqual(events, 2)
    }

    func testBrowser287ScreenshotIsBoundedJPEGAndRejectsChangedInspection() async throws {
        let (webView, url) = try await load(html: "<html><body><p id='status'>Visible fixture image</p></body></html>")
        let engine = NativeBrowserDOMEngine(webView: webView)
        _ = try await engine.snapshot(expectedURL: url)
        let screenshot = try await engine.screenshot(expectedURL: url)
        XCTAssertEqual(screenshot.mimeType, "image/jpeg")
        let bytes = try XCTUnwrap(Data(base64Encoded: screenshot.base64))
        XCTAssertEqual(Array(bytes.prefix(2)), [0xff, 0xd8])
        XCTAssertLessThanOrEqual(try JSONEncoder().encode(screenshot).count, 65_536)
        XCTAssertGreaterThan(screenshot.width, 0); XCTAssertLessThanOrEqual(screenshot.width, 640)
        XCTAssertGreaterThan(screenshot.height, 0); XCTAssertLessThanOrEqual(screenshot.height, 1440)
        _ = try await webView.evaluateJavaScript("document.getElementById('status').textContent='Changed'; true")
        await assertEngineError(.staleDocument) { _ = try await engine.screenshot(expectedURL: url) }
    }

    func testBrowser287NewSensitiveFieldStopsAnExistingInspection() async throws {
        let (webView, url) = try await load(html: "<html><body><input aria-label='Name'></body></html>")
        let engine = NativeBrowserDOMEngine(webView: webView)
        let snapshot = try await engine.snapshot(expectedURL: url)
        let ref = try XCTUnwrap(snapshot.controls.first?.ref)
        _ = try await webView.evaluateJavaScript("const input=document.createElement('input'); input.type='password';document.body.append(input);true")
        await assertEngineError(.needsUser) {
            _ = try await engine.governedAction("type", ref: ref, text: "Never enter", expectedURL: url)
        }
    }

    private func load(html: String) async throws -> (WKWebView, URL) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
#if DEBUG
        NativeTestWebKitNetwork.configure(configuration)
#endif
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        let expectedURL = try XCTUnwrap(URL(string: "https://fixture.test/page"))
        try await load(html: html, in: webView, expectedURL: expectedURL)
        return (webView, expectedURL)
    }

    @discardableResult
    private func load(html: String, in webView: WKWebView, expectedURL: URL) async throws -> WKWebView {
        let completed = expectation(description: "WK fixture loaded")
        let delegate = FixtureNavigationDelegate(completed: completed)
        webView.navigationDelegate = delegate
        webView.loadHTMLString(html, baseURL: expectedURL)
        await fulfillment(of: [completed], timeout: 5)
        webView.navigationDelegate = nil
        if let error = delegate.error { throw error }
        XCTAssertEqual(webView.url?.absoluteString, expectedURL.absoluteString)
        XCTAssertFalse(webView.isLoading)
        return webView
    }

    private func integerValue(in webView: WKWebView, script: String) async throws -> Int {
        let value = try await webView.evaluateJavaScript(script)
        return try XCTUnwrap(value as? NSNumber).intValue
    }

    private func activationCount(_ id: String, in webView: WKWebView) async throws -> Int {
        let value = try await webView.callAsyncJavaScript(
            "return clickActivations.filter(value => value === identifier).length;",
            arguments: ["identifier": id],
            in: nil,
            contentWorld: .page
        )
        return try XCTUnwrap(value as? NSNumber).intValue
    }

    private func assertClickRejected(
        _ expected: NativeBrowserDOMEngineError,
        ref: String,
        id: String,
        engine: NativeBrowserDOMEngine,
        webView: WKWebView,
        expectedURL: URL
    ) async throws {
        let before = try await activationCount(id, in: webView)
        do {
            try await engine.click(ref: ref, expectedURL: expectedURL)
            let after = try await activationCount(id, in: webView)
            XCTFail("Expected \(expected) for \(id); activation count changed from \(before) to \(after)")
            return
        } catch let error as NativeBrowserDOMEngineError {
            XCTAssertEqual(error, expected, "Unexpected refusal for \(id)")
        } catch {
            XCTFail("Unexpected error for \(id): \(error)")
        }
        let after = try await activationCount(id, in: webView)
        XCTAssertEqual(after, before, "Rejected click activated \(id)")
    }

    private func fieldValue(_ id: String, in webView: WKWebView) async throws -> String {
        let value = try await webView.callAsyncJavaScript(
            "return document.getElementById(identifier).value;",
            arguments: ["identifier": id],
            in: nil,
            contentWorld: .page
        )
        return try XCTUnwrap(value as? String)
    }

    private func fillEventSummary(in webView: WKWebView) async throws -> [String] {
        let json = try await webView.evaluateJavaScript(
            "JSON.stringify(window.fillEvents.map(event => `${event.id}:${event.type}:${event.value}`))"
        ) as? String
        return try JSONDecoder().decode([String].self, from: Data(try XCTUnwrap(json).utf8))
    }

    private func emailEventSummary(in webView: WKWebView) async throws -> [String] {
        let json = try await webView.evaluateJavaScript(
            "JSON.stringify(window.emailEvents)"
        ) as? String
        return try JSONDecoder().decode([String].self, from: Data(try XCTUnwrap(json).utf8))
    }

    private func assertEngineError(
        _ expected: NativeBrowserDOMEngineError,
        operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("Expected \(expected)")
        } catch let error as NativeBrowserDOMEngineError {
            XCTAssertEqual(error, expected)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}

@MainActor
private final class FixtureNavigationDelegate: NSObject, WKNavigationDelegate {
    private let completed: XCTestExpectation
    private(set) var error: Error?

    init(completed: XCTestExpectation) {
        self.completed = completed
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        completed.fulfill()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        self.error = error
        completed.fulfill()
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        self.error = error
        completed.fulfill()
    }
}
