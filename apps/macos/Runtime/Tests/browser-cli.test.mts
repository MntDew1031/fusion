import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { fileURLToPath } from "node:url";
import { test } from "node:test";
import { NATIVE_BROWSER_MAX_CALLS, NATIVE_BROWSER_TOOL_NAMES } from "../../../../src/mastra/tools/native-browser-tool-schema";
import {
  NATIVE_RUNTIME_SECRET_ENV, NATIVE_RUNTIME_PROTOCOL, NATIVE_RUNTIME_VERSION,
  BoundedJsonLineDecoder, createAuthenticationProof, deriveSessionKey,
  createAuthenticatedRequestFrame, decodeAuthenticatedResponseFrame,
} from "../protocol";

// Place in apps/macos/Runtime/Tests. Run once through source, and optionally
// through an explicitly selected freshly built/installed bundle using this env.
const repositoryRoot = fileURLToPath(new URL("../../../..", import.meta.url));
const cliPath = fileURLToPath(new URL("../cli.ts", import.meta.url));
const loaderPath = fileURLToPath(new URL("../../../../scripts/register-ts-test-loader.mjs", import.meta.url));
const bundlePath = process.env.FUSION_TEST_NATIVE_CLI_BUNDLE;
const documentId = "11111111-2222-3333-4444-555555555555";
const nextDocumentId = "22222222-3333-4444-5555-666666666666";
const backDocumentId = "33333333-4444-5555-6666-777777777777";
const fieldRef = "br_aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";
const submitRef = "br_bbbbbbbb-cccc-dddd-eeee-ffffffffffff";
const selectRef = "br_cccccccc-dddd-eeee-ffff-000000000000";
const selectOptionRef = "bo_cccccccc-dddd-eeee-ffff-000000000001";
const fillText = "café 🌵\nsecond line";
const navigateURL = "https://example.com/next";
const grant = { version: 1, grantId: "87654321-4321-4321-4321-cba987654321", origin: "https://example.com",
  tools: ["browser_snapshot", "browser_click", "browser_fill", "browser_select_option", "browser_navigate", "browser_scroll", "browser_navigate_back", "browser_navigate_forward", "browser_reload", "browser_wait"] };

test(`actual ${bundlePath ? "bundled" : "source"} CLI forwards browser callback through authenticated native tool continuation`, { timeout: 15000 }, async () => {
  const bodies: Record<string, unknown>[] = [];
  const calls: Record<string, unknown>[] = [];
  let fail: ((error: unknown) => void) | undefined;
  const server = createServer((request, response) => {
    let body = "";
    request.setEncoding("utf8").on("data", chunk => { body += chunk; });
    request.on("end", () => {
      try {
        assert.equal(request.url, "/v1/chat/completions");
        bodies.push(JSON.parse(body));
        const step = bodies.length;
        assert(step <= 11, "CLI retried or failed to finish its browser steps");
        const tools = [
          { name: "browser_snapshot", arguments: "{}" },
          { name: "browser_fill", arguments: JSON.stringify({ documentId, ref: fieldRef, text: fillText }) },
          { name: "browser_select_option", arguments: JSON.stringify({ documentId, ref: selectRef, optionRef: selectOptionRef }) },
          { name: "browser_scroll", arguments: JSON.stringify({ documentId, deltaX: -40, deltaY: 720 }) },
          { name: "browser_click", arguments: JSON.stringify({ documentId, ref: submitRef }) },
          { name: "browser_snapshot", arguments: "{}" },
          { name: "browser_navigate", arguments: JSON.stringify({ documentId, url: navigateURL }) },
          { name: "browser_snapshot", arguments: "{}" },
          { name: "browser_navigate_back", arguments: JSON.stringify({ documentId: nextDocumentId }) },
          { name: "browser_snapshot", arguments: "{}" },
        ];
        const delta = step <= tools.length
          ? { role: "assistant", tool_calls: [{ index: 0, id: `browser-provider-${step}`, type: "function", function: tools[step - 1] }] }
          : { role: "assistant", content: "The scroll was submitted, the form echoed the Unicode text, and same-origin navigation reached the destination and returned." };
        response.writeHead(200, { "content-type": "text/event-stream" });
        for (const [value, finish] of [[delta, null], [{}, step <= tools.length ? "tool_calls" : "stop"]]) {
          response.write(`data: ${JSON.stringify({ id: "browser-cli-fixture", object: "chat.completion.chunk", created: 1,
            model: "fixture-model", choices: [{ index: 0, delta: value, finish_reason: finish }] })}\n\n`);
        }
        response.end("data: [DONE]\n\n");
      } catch (error) { fail?.(error); response.destroy(); }
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  const address = server.address(); assert(address && typeof address === "object");
  const secret = randomBytes(32);
  const args = bundlePath ? [bundlePath] : ["--disable-warning=MODULE_TYPELESS_PACKAGE_JSON",
    "--experimental-strip-types", `--import=${loaderPath}`, cliPath];
  const child = spawn(process.execPath, args, { cwd: repositoryRoot,
    env: { ...process.env, [NATIVE_RUNTIME_SECRET_ENV]: secret.toString("base64url") }, stdio: ["pipe", "pipe", "pipe"] });
  let closed = false;
  const close = new Promise<void>(resolve => child.once("close", () => { closed = true; resolve(); }));
  let stderr = "";
  child.stderr.setEncoding("utf8").on("data", chunk => { stderr += chunk; });
  let deadline: ReturnType<typeof setTimeout> | undefined;
  try {
    const decoder = new BoundedJsonLineDecoder(262144);
    let sessionKey!: Buffer;
    let sessionId = "";
    let requestSequence = 0;
    let responseSequence = 0;
    const send = (payload: Record<string, unknown>) => child.stdin.write(JSON.stringify(
      createAuthenticatedRequestFrame(sessionKey, sessionId, ++requestSequence, payload)) + "\n");
    const result = await new Promise<Record<string, unknown>>((resolve, reject) => {
      fail = reject;
      deadline = setTimeout(() => reject(new Error("CLI browser continuation timed out")), 10000);
      child.once("error", reject);
      child.once("exit", code => reject(new Error(`CLI exited before completion: ${code}`)));
      child.stdin.on("error", reject);
      child.stdout.on("data", bytes => {
        try {
          for (const line of decoder.feed(bytes)) {
            assert.equal(line.type, "line"); if (line.type !== "line") continue;
            const frame = JSON.parse(line.value);
            if (frame.type === "challenge") {
              const clientNonce = randomBytes(32).toString("base64url");
              sessionKey = deriveSessionKey(secret, frame.childNonce, clientNonce);
              child.stdin.write(JSON.stringify({ protocol: NATIVE_RUNTIME_PROTOCOL, version: NATIVE_RUNTIME_VERSION,
                type: "authenticate", requestId: "auth_browser_cli", clientNonce,
                proof: createAuthenticationProof(secret, "auth_browser_cli", frame.childNonce, clientNonce) }) + "\n");
              continue;
            }
            sessionId ||= frame.sessionId;
            const decoded = decodeAuthenticatedResponseFrame(sessionKey, sessionId, frame);
            assert.equal(decoded.sequence, ++responseSequence);
            const payload = decoded.payload;
            if (payload.type === "ready") {
              assert.deepEqual((payload.capabilities as Record<string, unknown>).browserTools,
                { version: 1, toolNames: [...NATIVE_BROWSER_TOOL_NAMES], maximumResultUTF8Bytes: 65536, maximumResultUTF8BytesPerTurn: 524288, maximumCallsPerTurn: NATIVE_BROWSER_MAX_CALLS });
              send({ type: "generate", requestId: "cli_browser_only", prompt: "Inspect the form, fill it, select the requested option, scroll, submit, verify the echo, navigate to /next, then go back and inspect again.", history: [],
                provider: { kind: "litellm", providerId: "litellm", modelId: "fixture-model", baseUrl: `http://127.0.0.1:${address.port}/v1` },
                browser: grant, timeoutMs: 5000, maxOutputTokens: 256 });
            }
            if (payload.type === "tool-call") reject(new Error("Browser-only CLI attempted a workspace operation"));
            if (payload.type === "browser-tool-call") {
              calls.push(payload);
              assert.equal(payload.requestId, "cli_browser_only"); assert.equal(payload.grantId, grant.grantId);
              assert.equal(payload.toolName, ["browser_snapshot", "browser_fill", "browser_select_option", "browser_scroll", "browser_click", "browser_snapshot", "browser_navigate", "browser_snapshot", "browser_navigate_back", "browser_snapshot"][calls.length - 1]);
              assert(!String(payload.callId).startsWith("browser-provider-"));
              const expectedArguments = [
                {},
                { documentId, ref: fieldRef, text: fillText },
                { documentId, ref: selectRef, optionRef: selectOptionRef },
                { documentId, deltaX: -40, deltaY: 720 },
                { documentId, ref: submitRef },
                {},
                { documentId, url: navigateURL },
                {},
                { documentId: nextDocumentId },
                {},
              ];
              assert.deepEqual(payload.arguments, expectedArguments[calls.length - 1]);
              const output = calls.length === 1
                ? { documentId, origin: grant.origin, url: `${grant.origin}/form`, title: "Search", text: "Ready",
                    controls: [{ ref: fieldRef, role: "textbox", name: "Search", disabled: false, actions: ["fill"] },
                      { ref: selectRef, role: "combobox", name: "Scope", disabled: false,
                        options: [{ optionRef: selectOptionRef, name: "Requested scope", disabled: false }], actions: ["selectOption"] },
                      { ref: submitRef, role: "button", name: "Submit", disabled: false, actions: ["click"] }] }
                : calls.length === 2 ? { status: "submitted", documentId, ref: fieldRef, navigationMayFollow: true }
                : calls.length === 3 ? { status: "submitted", documentId, ref: selectRef, navigationMayFollow: true }
                : calls.length === 4 ? { status: "submitted", documentId, inspectAgain: true }
                : calls.length === 5 ? { status: "submitted", documentId, ref: submitRef, navigationMayFollow: true }
                : calls.length === 6 ? { documentId, origin: grant.origin, url: `${grant.origin}/form`, title: "Search", text: `Echo: ${fillText}`,
                    controls: [{ ref: fieldRef, role: "textbox", name: "Search", disabled: false, actions: ["fill"] },
                      { ref: submitRef, role: "button", name: "Submit", disabled: false, actions: ["click"] }] }
                : calls.length === 7 ? { status: "submitted", documentId, url: navigateURL, navigationMayFollow: true }
                : calls.length === 8 ? { documentId: nextDocumentId, origin: grant.origin, url: navigateURL, title: "Destination", text: "Destination reached", controls: [] }
                : calls.length === 9 ? { status: "submitted", documentId: nextDocumentId, inspectAgain: true }
                : { documentId: backDocumentId, origin: grant.origin, url: `${grant.origin}/form`, title: "Search", text: `Echo: ${fillText}`, controls: [] };
              send({ type: "browser-tool-result", requestId: payload.requestId, callId: payload.callId,
                grantId: payload.grantId, success: true, output: JSON.stringify(output) });
            }
            if (payload.type === "failure") reject(new Error(`CLI failed: ${String(payload.code)}`));
            if (payload.type === "result") resolve(payload);
          }
        } catch (error) { reject(error); }
      });
    });
    assert.equal(result.text, "The scroll was submitted, the form echoed the Unicode text, and same-origin navigation reached the destination and returned.");
    assert.equal(calls.length, 10); assert.equal(bodies.length, 11);
    assert.equal(new Set(calls.map(call => call.callId)).size, 10);
    for (const body of bodies) {
      const tools = body.tools as { function: { name: string } }[];
      assert.deepEqual(tools.map(tool => tool.function.name).sort(), ["browser_click", "browser_fill", "browser_navigate", "browser_navigate_back", "browser_navigate_forward", "browser_reload", "browser_scroll", "browser_select_option", "browser_snapshot", "browser_wait"]);
      assert.equal(body.parallel_tool_calls, false);
    }
    const finalMessages = JSON.stringify(bodies[10].messages);
    assert(finalMessages.includes(documentId)); assert(finalMessages.includes(fieldRef)); assert(finalMessages.includes(selectRef)); assert(finalMessages.includes(submitRef));
    assert(finalMessages.includes(selectOptionRef));
    assert(finalMessages.includes("café")); assert(finalMessages.includes("second line")); assert(finalMessages.includes("Echo:"));
    assert(finalMessages.includes(navigateURL)); assert(finalMessages.includes(nextDocumentId)); assert(finalMessages.includes("Destination reached"));
    assert(finalMessages.includes(backDocumentId)); assert(finalMessages.includes("deltaY")); assert(finalMessages.includes("inspectAgain"));
    assert.equal(stderr, "");
  } finally {
    clearTimeout(deadline);
    child.stdin.end();
    const terminate = setTimeout(() => { if (!closed) child.kill("SIGTERM"); }, 200);
    const kill = setTimeout(() => { if (!closed) child.kill("SIGKILL"); }, 1000);
    let closeDeadline: ReturnType<typeof setTimeout> | undefined;
    try {
      await Promise.race([close, new Promise<never>((_, reject) => {
        closeDeadline = setTimeout(() => reject(new Error("CLI child did not close after termination")), 2000);
      })]);
    } finally {
      clearTimeout(terminate); clearTimeout(kill); clearTimeout(closeDeadline);
      server.closeAllConnections();
      await new Promise<void>(resolve => server.close(() => resolve()));
    }
    assert(closed, "child close must be observed before fixture teardown finishes");
  }
});
