import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { fileURLToPath } from "node:url";
import { test } from "node:test";

/**
 * Regression test candidate for lossless transient outbound browser snapshot prompt deduplication.
 *
 * Contract:
 * - ONLY repeated identical successful browser_snapshot text (>=1024 UTF-8 bytes) is replaced
 *   in outbound prompts by an explicit reference to the LATEST matching snapshot toolCallId.
 * - Match complete snapshot.text exactly (not prefix/hash-only).
 * - Differing-tail text MUST remain full (no false dedup).
 * - Failed snapshot (success: false) remains intact.
 * - Newest complete snapshot text remains byte-for-byte complete.
 * - Every snapshot retains complete controls, original documentId, origin, url, and title.
 * - Tool pairs (assistant tool_calls <-> tool results) remain intact.
 * - Original semantic texts are 100% losslessly recoverable from each outbound request.
 * - Outbound request bytes are strictly lower than all-original history.
 * - Changes occur in Mastra processLLMRequest and do not mutate MessageList.
 *
 * Patterned after: apps/macos/Runtime/Tests/browser-cli.test.mts
 * Runs source CLI, or the exact bundle selected by FUSION_TEST_NATIVE_CLI_BUNDLE.
 */

const repositoryRoot = fileURLToPath(new URL("../../../..", import.meta.url));
const cliPath = fileURLToPath(new URL("../cli.ts", import.meta.url));
const loaderPath = fileURLToPath(new URL("../../../../scripts/register-ts-test-loader.mjs", import.meta.url));
const bundlePath = process.env.FUSION_TEST_NATIVE_CLI_BUNDLE;
import {
  NATIVE_RUNTIME_SECRET_ENV, NATIVE_RUNTIME_PROTOCOL, NATIVE_RUNTIME_VERSION,
  BoundedJsonLineDecoder, createAuthenticationProof, deriveSessionKey,
  createAuthenticatedRequestFrame, decodeAuthenticatedResponseFrame,
} from "../protocol";

// UUIDs for distinct document states and control refs
const documentIdA1 = "11111111-1111-4111-8111-111111111111";
const documentIdA2 = "22222222-2222-4222-8222-222222222222";
const documentIdB  = "33333333-3333-4333-8333-333333333333";
const documentIdA3 = "44444444-4444-4444-8444-444444444444";
const documentIdA4 = "55555555-5555-4555-8555-555555555555";

const linkRefA1   = "br_11111111-1111-4111-8111-111111111111";
const submitRefA1 = "br_22222222-2222-4222-8222-222222222222";
const linkRefA2   = "br_33333333-3333-4333-8333-333333333333";
const submitRefA2 = "br_44444444-4444-4444-8444-444444444444";
const backRefB    = "br_55555555-5555-4555-8555-555555555555";
const linkRefA3   = "br_66666666-6666-4666-8666-666666666666";
const linkRefA4   = "br_77777777-7777-4777-8777-777777777777";

// Large structured DOM snapshot texts (>=1024 UTF-8 bytes)
const snapshotAPrefix = "=== Page A Content Surface ===\n" +
  "Heading: Fusion Live Acceptance Surface\n" +
  "Sentinel: SENTINEL_PAGE_A_TOP_20260913\n" +
  "Description: This document verifies native WKWebView scroll, navigation, and lossless prompt dedup.\n" +
  "Canvas dimensions: 2000px width x 11000px height.\n" +
  "Interactive elements: Link to Page B, Scroll Waypoints, pushState controls.\n" +
  "Telemetry in-flow echo: SCROLL_POS: X=0, Y=0 | MILESTONE: TOP_ORIGIN (0px).\n";
const snapshotARepeatedBody = "Section row data entry line with unique structured text for verification.\n".repeat(400);
const snapshotAText = snapshotAPrefix + snapshotARepeatedBody + "Footer: End of Page A semantic snapshot tree.\n";

const snapshotBPrefix = "=== Page B Destination Surface ===\n" +
  "Heading: Secondary Navigation Target\n" +
  "Sentinel: SENTINEL_PAGE_B_20260913\n" +
  "Status: PAGE_B_LOADED: true\n" +
  "Description: Reached destination page on same origin. History Back navigation target.\n";
const snapshotBRepeatedBody = "Destination page table record entry line confirming full navigation state.\n".repeat(20);
const snapshotBText = snapshotBPrefix + snapshotBRepeatedBody + "Footer: End of Page B semantic snapshot tree.\n";

// Differing-tail text: shares large prefix with snapshotAText but differs at the very end
const tailDifference = "=== TAIL_DIFFERENCE: SECTION_MODIFIED_AT_END_20260913 ===";
const snapshotATailDiffText = snapshotAText.slice(0, -Buffer.byteLength("Footer: End of Page A semantic snapshot tree.\n", "utf8")) + tailDifference;

assert(Buffer.byteLength(snapshotAText, "utf8") >= 1024, "Snapshot A text must be >= 1024 bytes");
assert(Buffer.byteLength(snapshotBText, "utf8") >= 1024, "Snapshot B text must be >= 1024 bytes");
assert(Buffer.byteLength(snapshotATailDiffText, "utf8") >= 1024, "Snapshot A tail diff text must be >= 1024 bytes");
assert(snapshotATailDiffText !== snapshotAText, "Tail diff must not match snapshot A exactly");
assert(snapshotATailDiffText.startsWith(snapshotAText.slice(0, 1000)), "Tail diff must share large prefix with snapshot A");

// Complete control sets per snapshot
const snapshotA1Controls = [
  { ref: linkRefA1, role: "link", name: "Go to Page B", disabled: false, actions: [] },
  { ref: submitRefA1, role: "button", name: "Submit Form", disabled: false, actions: ["click"] },
];
const snapshotA2Controls = [
  { ref: linkRefA2, role: "link", name: "Go to Page B", disabled: false, actions: [] },
  { ref: submitRefA2, role: "button", name: "Submit Form", disabled: false, actions: ["click"] },
];
const snapshotBControls = [
  { ref: backRefB, role: "button", name: "History Back", disabled: false, actions: ["click"] },
];
const snapshotA3Controls = [
  { ref: linkRefA3, role: "link", name: "Go to Page B", disabled: false, actions: [] },
];
const snapshotA4Controls = [
  { ref: linkRefA4, role: "link", name: "Go to Page B", disabled: false, actions: [] },
];

const grant = {
  version: 1,
  grantId: "87654321-4321-4321-4321-cba987654321",
  origin: "https://example.com",
  tools: ["browser_snapshot", "browser_scroll", "browser_navigate", "browser_navigate_back"],
};

/**
 * Helper to unwrap tool result content from OpenAI / Mastra messages.
 * Handles JSON strings, nested output wrappers, or raw objects.
 */
function isRecord(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}
function extractToolResultOutput(content: unknown): unknown {
  if (content === null || content === undefined) return content;
  if (isRecord(content)) {
    const obj = content;
    if (obj.output && typeof obj.output === "string") {
      try { return JSON.parse(obj.output); } catch { return obj.output; }
    }
    if (obj.output && typeof obj.output === "object") return obj.output;
    return obj;
  }
  if (typeof content === "string") {
    try {
      const parsed = JSON.parse(content);
      return extractToolResultOutput(parsed);
    } catch {
      return content;
    }
  }
  return content;
}

/**
 * Recursively search data for an explicit reference to any target toolCallId.
 * Does not assume a private field name (e.g. ref, textRef, deduplicatedOf, etc.).
 */
function findReferencedToolCallId(data: unknown, validTargetIds: Set<string>): string | undefined {
  if (typeof data === "string") {
    for (const targetId of validTargetIds) {
      if (data === targetId || data.includes(targetId)) return targetId;
    }
    if (data.startsWith("{") || data.startsWith("[")) {
      try {
        return findReferencedToolCallId(JSON.parse(data), validTargetIds);
      } catch {}
    }
    return undefined;
  }
  if (Array.isArray(data)) {
    for (const item of data) {
      const found = findReferencedToolCallId(item, validTargetIds);
      if (found) return found;
    }
    return undefined;
  }
  if (data && typeof data === "object") {
    for (const value of Object.values(data)) {
      if (typeof value === "string") {
        for (const targetId of validTargetIds) {
          if (value === targetId || value.includes(targetId)) return targetId;
        }
      }
      const found = findReferencedToolCallId(value, validTargetIds);
      if (found) return found;
    }
  }
  return undefined;
}

test("outbound prompt dedup losslessly replaces repeated snapshot text with latest toolCallId reference", { timeout: 25000 }, async () => {
  const bodies: Record<string, unknown>[] = [];
  const calls: Record<string, unknown>[] = [];
  let fail: ((error: unknown) => void) | undefined;

  // 10 distinct tools in sequence
  const tools = [
    // Step 1: Snapshot A (first instance)
    { name: "browser_snapshot", arguments: "{}" },
    // Step 2: Scroll
    { name: "browser_scroll", arguments: JSON.stringify({ documentId: documentIdA1, deltaX: 0, deltaY: 800 }) },
    // Step 3: Snapshot A (second instance, identical text to step 1, new refs)
    { name: "browser_snapshot", arguments: "{}" },
    // Step 4: Navigate to Page B
    { name: "browser_navigate", arguments: JSON.stringify({ documentId: documentIdA2, url: "https://example.com/page_b" }) },
    // Step 5: Snapshot B (unique text >= 1024 bytes)
    { name: "browser_snapshot", arguments: "{}" },
    // Step 6: Navigate Back
    { name: "browser_navigate_back", arguments: JSON.stringify({ documentId: documentIdB }) },
    // Step 7: Snapshot A (third instance, identical text to steps 1 and 3)
    { name: "browser_snapshot", arguments: "{}" },
    // Step 8: Scroll
    { name: "browser_scroll", arguments: JSON.stringify({ documentId: documentIdA3, deltaX: 0, deltaY: 200 }) },
    // Step 9: Snapshot A with differing tail (shares prefix with A, differs near end)
    { name: "browser_snapshot", arguments: "{}" },
    // Step 10: Failed Snapshot (returns success: false, must remain intact)
    { name: "browser_snapshot", arguments: "{}" },
  ];

  // Loopback fake OpenAI provider server
  const server = createServer((request, response) => {
    let body = "";
    request.setEncoding("utf8").on("data", chunk => { body += chunk; });
    request.on("end", () => {
      try {
        assert.equal(request.url, "/v1/chat/completions");
        bodies.push(JSON.parse(body));
        const step = bodies.length;
        assert(step <= tools.length + 1, "CLI exceeded expected step count");

        const delta = step <= tools.length
          ? { role: "assistant", tool_calls: [{ index: 0, id: `browser-provider-call-${step}`, type: "function", function: tools[step - 1] }] }
          : { role: "assistant", content: "Completed navigation roundtrip with lossless prompt dedup verification." };

        response.writeHead(200, { "content-type": "text/event-stream" });
        for (const [value, finish] of [[delta, null], [{}, step <= tools.length ? "tool_calls" : "stop"]]) {
          response.write(`data: ${JSON.stringify({
            id: "browser-dedup-fixture",
            object: "chat.completion.chunk",
            created: 1,
            model: "fixture-model",
            choices: [{ index: 0, delta: value, finish_reason: finish }],
          })}\n\n`);
        }
        response.end("data: [DONE]\n\n");
      } catch (error) {
        fail?.(error);
        response.destroy();
      }
    });
  });

  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  const address = server.address();
  assert(address && typeof address === "object");

  const secret = randomBytes(32);
  const args = bundlePath
    ? [bundlePath]
    : ["--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", "--experimental-strip-types", `--import=${loaderPath}`, cliPath];

  const child = spawn(process.execPath, args, {
    cwd: repositoryRoot,
    env: { ...process.env, [NATIVE_RUNTIME_SECRET_ENV]: secret.toString("base64url") },
    stdio: ["pipe", "pipe", "pipe"],
  });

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

    const send = (payload: Record<string, unknown>) => child.stdin.write(
      JSON.stringify(createAuthenticatedRequestFrame(sessionKey, sessionId, ++requestSequence, payload)) + "\n"
    );

    const result = await new Promise<Record<string, unknown>>((resolve, reject) => {
      fail = reject;
      deadline = setTimeout(() => reject(new Error("CLI browser dedup execution timed out")), 20000);
      child.once("error", reject);
      child.once("exit", code => reject(new Error(`CLI exited prematurely with code: ${code}`)));
      child.stdin.on("error", reject);

      child.stdout.on("data", bytes => {
        try {
          for (const line of decoder.feed(bytes)) {
            assert.equal(line.type, "line");
            if (line.type !== "line") continue;
            const frame = JSON.parse(line.value);

            if (frame.type === "challenge") {
              const clientNonce = randomBytes(32).toString("base64url");
              sessionKey = deriveSessionKey(secret, frame.childNonce, clientNonce);
              child.stdin.write(JSON.stringify({
                protocol: NATIVE_RUNTIME_PROTOCOL,
                version: NATIVE_RUNTIME_VERSION,
                type: "authenticate",
                requestId: "auth_browser_dedup",
                clientNonce,
                proof: createAuthenticationProof(secret, "auth_browser_dedup", frame.childNonce, clientNonce),
              }) + "\n");
              continue;
            }

            sessionId ||= frame.sessionId;
            const decoded = decodeAuthenticatedResponseFrame(sessionKey, sessionId, frame);
            assert.equal(decoded.sequence, ++responseSequence);
            const payload = decoded.payload;

            if (payload.type === "ready") {
              send({
                type: "generate",
                requestId: "cli_browser_dedup",
                prompt: "Execute snapshot sequence, scroll, navigate, verify dedup and error handling.",
                history: [],
                provider: { kind: "litellm", providerId: "litellm", modelId: "fixture-model", baseUrl: `http://127.0.0.1:${address.port}/v1` },
                browser: grant,
                timeoutMs: 8000,
                maxOutputTokens: 256,
              });
            }

            if (payload.type === "browser-tool-call") {
              calls.push(payload);
              const callIndex = calls.length; // 1-indexed

              let output: Record<string, unknown>;
              let success = true;

              switch (callIndex) {
                case 1:
                  // Snapshot A (first instance)
                  output = {
                    documentId: documentIdA1,
                    origin: grant.origin,
                    url: `${grant.origin}/app`,
                    title: "Page A - Initial",
                    text: snapshotAText,
                    controls: snapshotA1Controls,
                  };
                  break;
                case 2:
                  // Scroll
                  output = {
                    status: "submitted",
                    documentId: documentIdA1,
                    inspectAgain: true,
                  };
                  break;
                case 3:
                  // Snapshot A (second instance: identical text, new documentId/refs)
                  output = {
                    documentId: documentIdA2,
                    origin: grant.origin,
                    url: `${grant.origin}/app`,
                    title: "Page A - Scrolled",
                    text: snapshotAText,
                    controls: snapshotA2Controls,
                  };
                  break;
                case 4:
                  // Navigate to Page B
                  output = {
                    status: "submitted",
                    documentId: documentIdA2,
                    url: `${grant.origin}/page_b`,
                    navigationMayFollow: true,
                  };
                  break;
                case 5:
                  // Snapshot B (unique text)
                  output = {
                    documentId: documentIdB,
                    origin: grant.origin,
                    url: `${grant.origin}/page_b`,
                    title: "Page B - Destination",
                    text: snapshotBText,
                    controls: snapshotBControls,
                  };
                  break;
                case 6:
                  // Navigate Back
                  output = {
                    status: "submitted",
                    documentId: documentIdB,
                    inspectAgain: true,
                  };
                  break;
                case 7:
                  // Snapshot A (third instance: identical text)
                  output = {
                    documentId: documentIdA3,
                    origin: grant.origin,
                    url: `${grant.origin}/app`,
                    title: "Page A - Restored",
                    text: snapshotAText,
                    controls: snapshotA3Controls,
                  };
                  break;
                case 8:
                  // Scroll
                  output = {
                    status: "submitted",
                    documentId: documentIdA3,
                    inspectAgain: true,
                  };
                  break;
                case 9:
                  // Snapshot A with differing tail
                  output = {
                    documentId: documentIdA4,
                    origin: grant.origin,
                    url: `${grant.origin}/app`,
                    title: "Page A - Tail Difference",
                    text: snapshotATailDiffText,
                    controls: snapshotA4Controls,
                  };
                  break;
                case 10:
                  // Failed Snapshot
                  output = {
                    error: "Document temporarily busy during transition",
                    code: "DOCUMENT_BUSY",
                  };
                  success = false;
                  break;
                default:
                  throw new Error(`Unexpected tool call index: ${callIndex}`);
              }

              send({
                type: "browser-tool-result",
                requestId: payload.requestId,
                callId: payload.callId,
                grantId: payload.grantId,
                success,
                output: JSON.stringify(output),
              });
            }

            if (payload.type === "failure") reject(new Error(`CLI failed: ${String(payload.code)}`));
            if (payload.type === "result") resolve(payload);
          }
        } catch (error) {
          reject(error);
        }
      });
    });

    assert.equal(result.text, "Completed navigation roundtrip with lossless prompt dedup verification.");
    assert.equal(calls.length, 10, "Expected exactly 10 tool calls to native host");
    assert.equal(bodies.length, 11, "Expected exactly 11 HTTP requests to loopback provider");

    // -------------------------------------------------------------------------
    // Assertion 1: Tool call / result pairs remain intact across all requests
    // -------------------------------------------------------------------------
    for (let reqIdx = 0; reqIdx < bodies.length; reqIdx++) {
      const reqMessages: unknown = bodies[reqIdx].messages;
      assert(Array.isArray(reqMessages), `Request ${reqIdx} messages must be an array`);

      const toolCalls = new Map<string, Record<string, unknown>>();
      const toolResults = new Map<string, Record<string, unknown>>();

      for (const msg of reqMessages) {
        assert(isRecord(msg));
        if (msg.role === "assistant" && Array.isArray(msg.tool_calls)) {
          for (const tc of msg.tool_calls) {
            assert(isRecord(tc) && typeof tc.id === "string");
            toolCalls.set(tc.id, tc);
          }
        } else if (msg.role === "tool") {
          assert(typeof msg.tool_call_id === "string" && msg.tool_call_id.length > 0, `Tool message in request ${reqIdx} missing tool_call_id`);
          toolResults.set(msg.tool_call_id, msg);
        }
      }

      for (const [id] of toolResults) {
        assert(toolCalls.has(id), `Tool result ${id} in request ${reqIdx} must match preceding assistant tool_call`);
      }
    }

    // -------------------------------------------------------------------------
    // Assertion 2: Inspect Final Outbound Request Body
    // -------------------------------------------------------------------------
    const finalBody = bodies[bodies.length - 1];
    const finalMessages: unknown = finalBody.messages;
    assert(Array.isArray(finalMessages) && finalMessages.every(isRecord));

    // Map tool results by tool_call_id
    const toolResultsById = new Map<string, Record<string, unknown>>();
    for (const msg of finalMessages) {
      if (msg.role === "tool" && typeof msg.tool_call_id === "string") {
        toolResultsById.set(msg.tool_call_id, msg);
      }
    }

    // Tool call IDs emitted by our fake provider
    const idCall1 = "browser-provider-call-1"; // Snapshot A (1st)
    const idCall3 = "browser-provider-call-3"; // Snapshot A (2nd)
    const idCall5 = "browser-provider-call-5"; // Snapshot B (unique)
    const idCall7 = "browser-provider-call-7"; // Snapshot A (3rd - latest matching for A)
    const idCall9 = "browser-provider-call-9"; // Snapshot A tail diff
    const idCall10 = "browser-provider-call-10"; // Failed Snapshot

    const toolMsg1 = toolResultsById.get(idCall1);
    const toolMsg3 = toolResultsById.get(idCall3);
    const toolMsg5 = toolResultsById.get(idCall5);
    const toolMsg7 = toolResultsById.get(idCall7);
    const toolMsg9 = toolResultsById.get(idCall9);
    const toolMsg10 = toolResultsById.get(idCall10);

    assert(toolMsg1, "Final messages must include Call 1 tool result");
    assert(toolMsg3, "Final messages must include Call 3 tool result");
    assert(toolMsg5, "Final messages must include Call 5 tool result");
    assert(toolMsg7, "Final messages must include Call 7 tool result");
    assert(toolMsg9, "Final messages must include Call 9 tool result");
    assert(toolMsg10, "Final messages must include Call 10 tool result");

    const out1 = extractToolResultOutput(toolMsg1.content);
    const out3 = extractToolResultOutput(toolMsg3.content);
    const out5 = extractToolResultOutput(toolMsg5.content);
    const out7 = extractToolResultOutput(toolMsg7.content);
    const out9 = extractToolResultOutput(toolMsg9.content);
    assert(isRecord(out1) && isRecord(out3) && isRecord(out5) && isRecord(out7) && isRecord(out9));
    assert(typeof out7.text === "string");

    // -------------------------------------------------------------------------
    // Assertion 3: Newest Snapshot A (Call 7) must remain byte-for-byte complete
    // -------------------------------------------------------------------------
    assert.equal(out7.text, snapshotAText, "Newest matching snapshot (Call 7) text must remain byte-for-byte complete");
    assert(Buffer.byteLength(out7.text, "utf8") >= 1024, "Call 7 text must be >= 1024 bytes");
    assert.deepEqual(out7.controls, snapshotA3Controls, "Call 7 controls must remain complete and unomitted");
    assert.equal(out7.documentId, documentIdA3, "Call 7 documentId must be preserved");
    assert.equal(out7.url, `${grant.origin}/app`, "Call 7 url must be preserved");

    // -------------------------------------------------------------------------
    // Assertion 4: Unique Snapshot B (Call 5) must NOT be deduplicated
    // -------------------------------------------------------------------------
    assert.equal(out5.text, snapshotBText, "Unique snapshot B (Call 5) must NOT be deduplicated");
    assert.deepEqual(out5.controls, snapshotBControls, "Call 5 controls must remain complete");
    assert.equal(out5.documentId, documentIdB, "Call 5 documentId must be preserved");

    // -------------------------------------------------------------------------
    // Assertion 5: Differing-tail Snapshot (Call 9) must NOT be deduplicated
    // -------------------------------------------------------------------------
    assert.equal(out9.text, snapshotATailDiffText, "Differing-tail snapshot (Call 9) must NOT be deduplicated against Snapshot A");
    assert.deepEqual(out9.controls, snapshotA4Controls, "Call 9 controls must remain complete");
    assert.equal(out9.documentId, documentIdA4, "Call 9 documentId must be preserved");

    // -------------------------------------------------------------------------
    // Assertion 6: Failed Snapshot (Call 10) must remain intact
    // -------------------------------------------------------------------------
    const rawOut10 = typeof toolMsg10.content === "string" ? JSON.parse(toolMsg10.content) : toolMsg10.content;
    assert.equal(rawOut10.success, false, "Failed snapshot must retain success: false");
    assert(JSON.stringify(rawOut10).includes("DOCUMENT_BUSY"), "Failed snapshot error receipt must remain intact");

    // -------------------------------------------------------------------------
    // Assertion 7: Earlier identical Snapshots (Call 1 and Call 3) must be deduplicated
    // to reference the latest matching snapshot toolCallId (Call 7)
    // -------------------------------------------------------------------------
    // Set of acceptable identifiers for the latest matching snapshot:
    // includes the provider tool_call_id ("browser-provider-call-7") and native host callId
    const validTargetIds = new Set<string>([idCall7]);
    if (calls[6] && calls[6].callId) validTargetIds.add(String(calls[6].callId));

    const refInCall1 = findReferencedToolCallId(toolMsg1, validTargetIds);
    const refInCall3 = findReferencedToolCallId(toolMsg3, validTargetIds);

    assert(
      refInCall1 !== undefined,
      `Earlier snapshot (Call 1) must contain a reference to latest matching snapshot (${idCall7}), but was: ${JSON.stringify(toolMsg1.content)}`
    );
    assert(
      refInCall3 !== undefined,
      `Earlier snapshot (Call 3) must contain a reference to latest matching snapshot (${idCall7}), but was: ${JSON.stringify(toolMsg3.content)}`
    );

    // Ensure earlier snapshots do not retain the raw duplicate text
    assert(
      out1.text !== snapshotAText,
      "Earlier snapshot (Call 1) text must not retain the raw 1024+ byte duplicate text"
    );
    assert(
      out3.text !== snapshotAText,
      "Earlier snapshot (Call 3) text must not retain the raw 1024+ byte duplicate text"
    );

    // Ensure controls on earlier snapshots are NEVER omitted or deduplicated
    assert.deepEqual(out1.controls, snapshotA1Controls, "Call 1 controls must remain complete");
    assert.deepEqual(out3.controls, snapshotA2Controls, "Call 3 controls must remain complete");
    assert.equal(out1.documentId, documentIdA1, "Call 1 documentId must be preserved");
    assert.equal(out3.documentId, documentIdA2, "Call 3 documentId must be preserved");

    // -------------------------------------------------------------------------
    // Assertion 8: Lossless Semantic Text Recovery
    // -------------------------------------------------------------------------
    function resolveSemanticText(out: unknown, msg: unknown): string {
      if (isRecord(out) && typeof out.text === "string" && (out.text === snapshotAText || out.text === snapshotBText || out.text === snapshotATailDiffText)) {
        return out.text;
      }
      const refId = findReferencedToolCallId(msg, validTargetIds);
      if (refId) {
        const targetMsg = toolResultsById.get(refId);
        assert(targetMsg, `Referenced target message ${refId} must exist in messages`);
        const targetOut = extractToolResultOutput(targetMsg.content);
        assert(isRecord(targetOut) && typeof targetOut.text === "string");
        return targetOut.text;
      }
      throw new Error(`Cannot recover semantic text from snapshot tool message: ${JSON.stringify(msg)}`);
    }

    assert.equal(resolveSemanticText(out1, toolMsg1), snapshotAText, "Call 1 semantic text must be 100% recoverable");
    assert.equal(resolveSemanticText(out3, toolMsg3), snapshotAText, "Call 3 semantic text must be 100% recoverable");
    assert.equal(resolveSemanticText(out5, toolMsg5), snapshotBText, "Call 5 semantic text must be 100% recoverable");
    assert.equal(resolveSemanticText(out7, toolMsg7), snapshotAText, "Call 7 semantic text must be 100% recoverable");
    assert.equal(resolveSemanticText(out9, toolMsg9), snapshotATailDiffText, "Call 9 semantic text must be 100% recoverable");

    // -------------------------------------------------------------------------
    // Assertion 9: Final outbound request bytes must be strictly lower than all-original history
    // -------------------------------------------------------------------------
    // Calculate un-deduplicated history byte baseline (where every snapshot retained full raw text)
    const unDeduplicatedMessages = finalMessages.map(m => {
      if (m.role === "tool" && (m.tool_call_id === idCall1 || m.tool_call_id === idCall3)) {
        const fullOutput = {
          documentId: m.tool_call_id === idCall1 ? documentIdA1 : documentIdA2,
          origin: grant.origin,
          url: `${grant.origin}/app`,
          title: m.tool_call_id === idCall1 ? "Page A - Initial" : "Page A - Scrolled",
          text: snapshotAText,
          controls: m.tool_call_id === idCall1 ? snapshotA1Controls : snapshotA2Controls,
        };
        return { ...m, content: JSON.stringify({ success: true, output: JSON.stringify(fullOutput) }) };
      }
      return m;
    });

    const unDeduplicatedBytes = Buffer.byteLength(JSON.stringify({ ...finalBody, messages: unDeduplicatedMessages }), "utf8");
    const actualRequestBytes = Buffer.byteLength(JSON.stringify(finalBody), "utf8");
    process.stdout.write(JSON.stringify({ fixture: "browser-snapshot-dedup", requests: bodies.length,
      originalRequestBytes: unDeduplicatedBytes, deduplicatedRequestBytes: actualRequestBytes,
      savedBytes: unDeduplicatedBytes - actualRequestBytes }) + "\n");

    assert(
      actualRequestBytes < unDeduplicatedBytes,
      `Final outbound prompt bytes (${actualRequestBytes}) must be strictly lower than all-original history (${unDeduplicatedBytes}). Expected prompt dedup to reduce byte footprint.`
    );

    assert.equal(stderr, "");
  } finally {
    clearTimeout(deadline);
    child.stdin.end();
    const terminate = setTimeout(() => { if (!closed) child.kill("SIGTERM"); }, 200);
    const kill = setTimeout(() => { if (!closed) child.kill("SIGKILL"); }, 1000);
    let closeDeadline: ReturnType<typeof setTimeout> | undefined;
    try {
      await Promise.race([
        close,
        new Promise<never>((_, reject) => {
          closeDeadline = setTimeout(() => reject(new Error("CLI child did not close after termination")), 2000);
        }),
      ]);
    } finally {
      clearTimeout(terminate);
      clearTimeout(kill);
      clearTimeout(closeDeadline);
      server.closeAllConnections();
      await new Promise<void>(resolve => server.close(() => resolve()));
    }
    assert(closed, "Child process close must be observed before fixture teardown finishes");
  }
});
