import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { isDeepStrictEqual } from "node:util";
import {
  NATIVE_RUNTIME_SECRET_ENV, NATIVE_RUNTIME_PROTOCOL, NATIVE_RUNTIME_VERSION,
  BoundedJsonLineDecoder, createAuthenticationProof, deriveSessionKey,
  createAuthenticatedRequestFrame, decodeAuthenticatedResponseFrame,
} from "../protocol";

// Use the real native CLI, from either this source tree or an explicitly selected frozen bundle.
// The fake LiteLLM-like server can see and return only top-level schema properties.
const repositoryRoot = fileURLToPath(new URL("../../../..", import.meta.url));
const cliPath = fileURLToPath(new URL("../cli.ts", import.meta.url));
const loaderPath = fileURLToPath(new URL("../../../../scripts/register-ts-test-loader.mjs", import.meta.url));
const bundlePath = process.env.FUSION_TEST_NATIVE_CLI_BUNDLE;
const grantId = "87654321-4321-4321-4321-cba987654321";
const documentId = "11111111-2222-3333-4444-555555555555";
const url = "https://example.com/heading";

type Action = {
  name: "browser_open" | "browser_snapshot" | "browser_tabs";
  arguments: Record<string, unknown>;
  output: string | Record<string, unknown>;
};

type Case = Action & {
  directOpeningPrompt?: string;
  firstOpeningReply?: "refuse-once" | "refuse-twice";
  history?: { role: "assistant" | "user"; content: string }[];
  contextCapacity?: number;
  inspectFixture?: { url: string; heading: string; headingLevel?: number };
};

const browserOpeningChoice = { type: "function", function: { name: "browser_open" } };
const providerOpeningRefusal = "The browser tools aren't in my granted tool set right now.";

async function runNativePropertiesLoopback(fixture: Case) {
  const requests: Record<string, unknown>[] = [];
  const hostCalls: Record<string, unknown>[] = [];
  const deltas: string[] = [];
  const actions = [fixture];
  if (fixture.inspectFixture) {
    const { url, heading, headingLevel } = fixture.inspectFixture;
    // This adapter maps the requested URL to a synthetic native snapshot.
    // The provider and the browser host communicate over loopback and IPC only.
    actions.push({ name: "browser_snapshot", arguments: {}, output: {
      documentId, url, origin: new URL(url).origin, title: "Loopback page",
      text: headingLevel ? "Earlier section " + heading : heading, controls: [],
      ...(headingLevel ? { headings: [{ level: 2, text: "Earlier section" }, { level: headingLevel, text: heading }] } : {}),
    } });
  }
  const finalText = fixture.inspectFixture?.heading
    ?? (typeof fixture.output === "string" ? fixture.output : "Browser action delivered to the native host.");
  let fail: ((error: unknown) => void) | undefined;
  const server = createServer((request, response) => {
    let raw = "";
    request.setEncoding("utf8").on("data", chunk => { raw += chunk; });
    request.on("end", () => {
      try {
        assert.equal(request.url, "/v1/chat/completions");
        const body = JSON.parse(raw) as Record<string, unknown>;
        requests.push(body);
        assert(requests.length <= 5, "Native runtime repeated invalid browser calls too long");
        const tools = body.tools as { function: { name: string; parameters: Record<string, unknown> } }[];
        const action = actions[hostCalls.length];
        const ignoredChoice = fixture.firstOpeningReply !== undefined && (requests.length === 1
          || (fixture.firstOpeningReply === "refuse-twice" && requests.length === 2));
        const openingRetry = fixture.firstOpeningReply !== undefined && requests.length === 2 && hostCalls.length === 0;
        if (ignoredChoice || openingRetry) {
          const opening = tools.find(tool => tool.function.name === "browser_open");
          assert(opening);
          assert("url" in (opening.function.parameters.properties as Record<string, unknown>));
          if (requests.length === 1) {
            assert.deepEqual(body.tool_choice, browserOpeningChoice);
            assert(JSON.stringify(body.messages).includes(providerOpeningRefusal),
              "The original turn still carries the earlier refusal in history");
          } else {
            assert.deepEqual(tools.map(tool => tool.function.name), ["browser_open"], "Recovery offers only the opener");
            assert.equal(body.tool_choice, "required");
            assert.equal(JSON.stringify(body.messages).split(providerOpeningRefusal).length - 1, 1,
              "Only the earlier turn's refusal is present on the recovery request");
          }
        }
        const ignoredOpen = fixture.directOpeningPrompt !== undefined && hostCalls.length === 0
          && !openingRetry && !isDeepStrictEqual(body.tool_choice, browserOpeningChoice);
        const stopped = !action || ignoredOpen || ignoredChoice;
        let delta: Record<string, unknown> = { role: "assistant",
          content: ignoredChoice ? providerOpeningRefusal : ignoredOpen ? "I cannot open the browser." : finalText };
        if (action) {
          const offered = tools.find(tool => tool.function.name === action.name);
          assert(offered, `${action.name} was not offered to the model`);
          if (!ignoredOpen && !ignoredChoice) {
            const properties = offered.function.parameters.properties;
            const visible = properties && typeof properties === "object" && !Array.isArray(properties)
              ? new Set(Object.keys(properties)) : new Set<string>();
            // The synthetic provider can return only the schema's root properties.
            const transmitted = Object.fromEntries(Object.entries(action.arguments)
              .filter(([key]) => visible.has(key)));
            delta = { role: "assistant", tool_calls: [{ index: 0, id: `properties-${requests.length}`,
              type: "function", function: { name: action.name, arguments: JSON.stringify(transmitted) } }] };
          }
        } else if (fixture.inspectFixture || typeof fixture.output === "string") {
          const messages = JSON.stringify(body.messages);
          assert(messages.includes(finalText), "The answer must follow the native receipt");
          if (fixture.inspectFixture?.headingLevel) {
            const toolMessages = (body.messages as { role: string; content: string }[]).filter(message => message.role === "tool");
            const observations = toolMessages.flatMap(message => {
              const receipt = JSON.parse(message.content) as { output?: string };
              return receipt.output?.startsWith("{") ? [JSON.parse(receipt.output)] : [];
            });
            assert(observations.some(snapshot => snapshot.headings?.some((heading: { level: number; text: string }) =>
              heading.level === fixture.inspectFixture?.headingLevel && heading.text === finalText)),
              "The provider receives the observed heading with its level before answering");
          }
        }
        response.writeHead(200, { "content-type": "text/event-stream" });
        for (const [value, finish] of [[delta, null], [{}, stopped ? "stop" : "tool_calls"]] as const) {
          response.write(`data: ${JSON.stringify({ id: "properties-loopback", object: "chat.completion.chunk",
            created: 1, model: "fixture-model", choices: [{ index: 0, delta: value, finish_reason: finish }] })}\n\n`);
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
    env: { ...process.env, [NATIVE_RUNTIME_SECRET_ENV]: secret.toString("base64url") },
    stdio: ["pipe", "pipe", "pipe"] });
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
      deadline = setTimeout(() => reject(new Error(`${fixture.name} native loopback timed out; ${requests.length} provider requests, ${hostCalls.length} host calls`)), 10_000);
      child.once("error", reject);
      child.once("exit", code => reject(new Error(`Native CLI exited before completion (${code}): ${stderr}`)));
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
                type: "authenticate", requestId: `auth_${fixture.name}`, clientNonce,
                proof: createAuthenticationProof(secret, `auth_${fixture.name}`, frame.childNonce, clientNonce) }) + "\n");
              continue;
            }
            sessionId ||= frame.sessionId;
            const decoded = decodeAuthenticatedResponseFrame(sessionKey, sessionId, frame);
            assert.equal(decoded.sequence, ++responseSequence);
            const payload = decoded.payload;
            if (payload.type === "ready") {
              send({ type: "generate", requestId: `properties_${fixture.name}`,
                prompt: fixture.directOpeningPrompt ?? (fixture.name === "browser_open"
                  ? `Open ${url} in the browser.` : `Open ${url} in a new browser tab.`),
                history: fixture.history ?? [], provider: { kind: "litellm", providerId: "litellm", modelId: "fixture-model",
                  baseUrl: `http://127.0.0.1:${address.port}/v1` },
                browser: { version: 1, grantId, origin: "https://example.com", tabScoped: true,
                  tools: actions.map(action => action.name) },
                timeoutMs: 8_000, maxOutputTokens: 256,
                ...(fixture.contextCapacity ? { contextPolicy: { version: 1, capacityTokens: fixture.contextCapacity,
                  capacityProvenance: "manual", outputReserveTokens: 256, accountingPolicy: "estimated-openai-compatible-body-v1" } } : {}),
              });
            }
            if (payload.type === "tool-call") reject(new Error("Browser-only run attempted a workspace call"));
            if (payload.type === "browser-tool-call") {
              const action = actions[hostCalls.length];
              assert(action, "The model repeated a browser action after the fixture finished");
              hostCalls.push(payload);
              assert.equal(payload.toolName, action.name);
              assert.equal(payload.grantId, grantId);
              assert.deepEqual(payload.arguments, action.arguments);
              const success = typeof action.output !== "string";
              send({ type: "browser-tool-result", requestId: payload.requestId, callId: payload.callId,
                grantId, success, output: success ? JSON.stringify(action.output) : action.output });
            }
            if (payload.type === "delta") deltas.push(String(payload.text));
            if (payload.type === "failure" && fixture.firstOpeningReply === "refuse-twice") resolve(payload);
            else if (payload.type === "failure") reject(new Error(`${fixture.name} native failure ${String(payload.code)} after ${requests.length} provider requests and ${hostCalls.length} host calls`));
            if (payload.type === "result") resolve(payload);
          }
        } catch (error) { reject(error); }
      });
    });
    if (fixture.directOpeningPrompt !== undefined) {
      assert.deepEqual(requests[0]?.tool_choice, browserOpeningChoice,
        "The provider received browser_open but was free to ignore the explicit current-user request");
      for (const request of requests.slice(fixture.firstOpeningReply ? 2 : 1)) {
        assert.equal(request.tool_choice, "auto", "Only the first provider step selects browser_open");
      }
    }
    if (fixture.firstOpeningReply === "refuse-twice") {
      assert.equal(result.type, "failure", "Two ignored browser choices must fail the opening");
      assert.equal(result.code, "browser-open-not-called");
      assert.equal(requests.length, 2, "The runtime retries only once");
      assert.equal(hostCalls.length, 0);
      assert.equal(deltas.join(""), "", "A false refusal must not become chat text");
    } else {
      assert.equal(result.text, finalText);
      assert.equal(hostCalls.length, actions.length, "Each expected browser action must reach the native host exactly once");
      assert.equal(requests.length, actions.length + 1 + (fixture.firstOpeningReply ? 1 : 0),
        "Expected the browser steps and a final model reply");
      assert.equal(deltas.join(""), finalText, "Only the final answer reaches the chat");
    }
    assert.equal(stderr, "");
  } finally {
    clearTimeout(deadline);
    child.stdin.end();
    const terminate = setTimeout(() => { if (!closed) child.kill("SIGTERM"); }, 200);
    const kill = setTimeout(() => { if (!closed) child.kill("SIGKILL"); }, 1000);
    let closeDeadline: ReturnType<typeof setTimeout> | undefined;
    try {
      await Promise.race([close, new Promise<never>((_, reject) => {
        closeDeadline = setTimeout(() => reject(new Error("Native CLI did not close after termination")), 2_000);
      })]);
    } finally {
      clearTimeout(terminate); clearTimeout(kill); clearTimeout(closeDeadline);
      server.closeAllConnections();
      await new Promise<void>(resolve => server.close(() => resolve()));
    }
    assert(closed);
  }
}

test("native browser_open survives a properties-only LiteLLM-like loopback", { timeout: 15_000 }, async () => {
  await runNativePropertiesLoopback({ name: "browser_open", arguments: { url }, output: { status: "opened" } });
});

test("explicit current-user opening selects native browser_open on the first provider request", { timeout: 15_000 }, async () => {
  const url = "https://example.test";
  await runNativePropertiesLoopback({ name: "browser_open", directOpeningPrompt: `Open ${url} in the browser`,
    arguments: { url }, output: { status: "opened" } });
});

test("one snapshot supplies the requested H1 to the native model after opening", { timeout: 15_000 }, async () => {
  await runNativePropertiesLoopback({ name: "browser_open", directOpeningPrompt: `Open ${url} in the browser and tell me the main heading.`,
    arguments: { url }, output: { status: "opened" },
    inspectFixture: { url, heading: "Main heading from the fixture", headingLevel: 1 } });
});

for (const firstOpeningReply of ["refuse-once", "refuse-twice"] as const) {
  test(`a provider can ignore the forced opening on the auditor's second turn (${firstOpeningReply})`,
    { timeout: 15_000 }, async () => {
      const url = "https://example.com";
      await runNativePropertiesLoopback({ name: "browser_open",
        directOpeningPrompt: "Can you open https://example.com in the browser and tell me the heading?",
        history: [{ role: "user", content: "Open the earlier sample page." },
          { role: "assistant", content: providerOpeningRefusal }],
        contextCapacity: 16_384,
        firstOpeningReply,
        arguments: { url },
        output: { status: "opened" },
        inspectFixture: { url, heading: "Synthetic example page heading" },
      });
    });
}

const headingURL = "https://www.iana.org";
const openingCases = [
  { name: "auditor sentence opens, inspects the local fixture and answers", prompt:
    "Open https://www.iana.org in the browser and tell me the heading.", url: headingURL,
    inspectFixture: { url: headingURL, heading: "Registry services fixture heading" } },
  { name: "auditor Markdown link opens, inspects the local fixture and answers", prompt:
    "Open [https://www.iana.org](https://www.iana.org) in the browser and tell me the heading.", url: headingURL,
    inspectFixture: { url: headingURL, heading: "Registry services fixture heading" } },
  { name: "polite question requests opening", prompt: "Can you open https://example.com in the browser?",
    url: "https://example.com" },
  { name: "bare domain requests opening", prompt: "Open example.com in the browser", url: "https://example.com" },
  { name: "a lead-in and a follow-up preserve opening", prompt:
    "I need to verify the page. For a quick check, please open https://example.com in a browser and tell me its title.",
    url: "https://example.com" },
  { name: "a contextual lead-in preserves a polite opening request", prompt:
    "I’m checking the heading, could you open https://example.com in the browser and tell me what it says?",
    url: "https://example.com" },
];
for (const opening of openingCases) {
  test(`auditor browser opening: ${opening.name}`, { timeout: 15_000 }, async () => {
    await runNativePropertiesLoopback({ name: "browser_open", directOpeningPrompt: opening.prompt,
      arguments: { url: opening.url }, output: { status: "opened" }, inspectFixture: opening.inspectFixture });
  });
}

test("declining a local-network browser destination returns the native refusal and does not repeat opening", { timeout: 15_000 }, async () => {
  await runNativePropertiesLoopback({ name: "browser_open",
    directOpeningPrompt: "Open https://example.test in the browser",
    arguments: { url: "http://192.168.50.10" }, output: "The browser was not opened." });
});

test("native browser_tabs new survives a properties-only LiteLLM-like loopback", { timeout: 15_000 }, async () => {
  await runNativePropertiesLoopback({ name: "browser_tabs", arguments: { documentId, action: "new", url },
    output: { status: "scheduled", documentId, inspectAgain: true,
      message: "Tab change queued after this result; new tab needs user access" } });
});
