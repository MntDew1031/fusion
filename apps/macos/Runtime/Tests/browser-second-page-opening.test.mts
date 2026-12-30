import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import {
  NATIVE_RUNTIME_SECRET_ENV, NATIVE_RUNTIME_PROTOCOL, NATIVE_RUNTIME_VERSION,
  BoundedJsonLineDecoder, createAuthenticationProof, deriveSessionKey,
  createAuthenticatedRequestFrame, decodeAuthenticatedResponseFrame,
} from "../protocol";

const repositoryRoot = fileURLToPath(new URL("../../../..", import.meta.url));
const cliPath = fileURLToPath(new URL("../cli.ts", import.meta.url));
const loaderPath = fileURLToPath(new URL("../../../../scripts/register-ts-test-loader.mjs", import.meta.url));
const bundlePath = process.env.FUSION_TEST_NATIVE_CLI_BUNDLE;

const grantId = "87654321-4321-4321-4321-cba987654321";
const liveDocumentId = "11111111-2222-3333-4444-555555555555";
const staleDocumentId = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";

const STALE_REFUSAL = "Stale page: the page or control changed. Inspect the current page again before another action.";
const ACCESS_DECLINED = "Navigation to another site needs browser access. Open that destination in the browser and allow agent access, then send again.";
const UNKNOWN_RESULT = "The browser operation could not be confirmed. Inspect the page; do not automatically repeat an action.";

type ProviderStep = {
  toolCall?: { name: string; arguments: Record<string, unknown> };
  text?: string;
  assertRequest?: (body: Record<string, unknown>) => void;
};

type HostResponse = {
  success: boolean;
  output: string | Record<string, unknown>;
  cancelInstead?: boolean;
};

type TurnSpec = {
  requestId: string;
  prompt: string;
  history?: { role: "assistant" | "user"; content: string }[];
  providerSteps: ProviderStep[];
  hostHandler: (call: Record<string, unknown>, callIndex: number) => HostResponse;
};

type TurnOutcome = {
  result: Record<string, unknown>;
  requests: Record<string, unknown>[];
  hostCalls: Record<string, unknown>[];
  deltas: string[];
};

async function runTurns(turns: TurnSpec[]): Promise<TurnOutcome[]> {
  let activeTurnIndex = 0;
  const turnRequests: Record<string, unknown>[][] = turns.map(() => []);
  const turnHostCalls: Record<string, unknown>[][] = turns.map(() => []);
  const turnDeltas: string[][] = turns.map(() => []);
  let fail: ((error: unknown) => void) | undefined;

  const server = createServer((request, response) => {
    let raw = "";
    request.setEncoding("utf8").on("data", chunk => { raw += chunk; });
    request.on("end", () => {
      try {
        assert.equal(request.url, "/v1/chat/completions");
        const body = JSON.parse(raw) as Record<string, unknown>;
        const turn = turns[activeTurnIndex];
        const requests = turnRequests[activeTurnIndex];
        const stepIndex = requests.length;
        requests.push(body);
        assert(stepIndex < turn.providerSteps.length,
          `Unexpected extra provider request #${stepIndex + 1} for ${turn.requestId}`);
        const step = turn.providerSteps[stepIndex];
        step.assertRequest?.(body);
        const delta: Record<string, unknown> = step.toolCall
          ? {
              role: "assistant",
              tool_calls: [{
                index: 0,
                id: `call-${turn.requestId}-${stepIndex + 1}`,
                type: "function",
                function: { name: step.toolCall.name, arguments: JSON.stringify(step.toolCall.arguments) },
              }],
            }
          : { role: "assistant", content: step.text ?? "" };
        const finish = step.toolCall ? "tool_calls" : "stop";
        response.writeHead(200, { "content-type": "text/event-stream" });
        for (const [value, reason] of [[delta, null], [{}, finish]] as const) {
          response.write(`data: ${JSON.stringify({
            id: `chunk-${turn.requestId}-${stepIndex + 1}`,
            object: "chat.completion.chunk",
            created: 1,
            model: "fixture-model",
            choices: [{ index: 0, delta: value, finish_reason: reason }],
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
  const args = bundlePath ? [bundlePath] : [
    "--disable-warning=MODULE_TYPELESS_PACKAGE_JSON",
    "--experimental-strip-types",
    `--import=${loaderPath}`,
    cliPath,
  ];
  const child = spawn(process.execPath, args, {
    cwd: repositoryRoot,
    env: { ...process.env, [NATIVE_RUNTIME_SECRET_ENV]: secret.toString("base64url") },
    stdio: ["pipe", "pipe", "pipe"],
  });
  let closed = false;
  const close = new Promise<void>(resolve => child.once("close", () => { closed = true; resolve(); }));
  let stderr = "";
  child.stderr.setEncoding("utf8").on("data", chunk => { stderr += chunk; });

  const decoder = new BoundedJsonLineDecoder(262144);
  let sessionKey!: Buffer;
  let sessionId = "";
  let requestSequence = 0;
  let responseSequence = 0;
  const send = (payload: Record<string, unknown>) => child.stdin.write(
    JSON.stringify(createAuthenticatedRequestFrame(sessionKey, sessionId, ++requestSequence, payload)) + "\n",
  );

  let readyResolve!: () => void;
  let turnResolve: ((payload: Record<string, unknown>) => void) | undefined;
  let deadline: ReturnType<typeof setTimeout> | undefined;

  try {
    const ready = new Promise<void>((resolve, reject) => {
      readyResolve = resolve;
      fail = reject;
      deadline = setTimeout(() => reject(new Error(`Runtime did not become ready: ${stderr}`)), 8_000);
      child.once("error", reject);
      child.once("exit", code => reject(new Error(`Native CLI exited early (${code}): ${stderr}`)));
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
                requestId: "auth_second_page",
                clientNonce,
                proof: createAuthenticationProof(secret, "auth_second_page", frame.childNonce, clientNonce),
              }) + "\n");
              continue;
            }
            sessionId ||= frame.sessionId;
            const decoded = decodeAuthenticatedResponseFrame(sessionKey, sessionId, frame);
            assert.equal(decoded.sequence, ++responseSequence);
            const payload = decoded.payload;
            if (payload.type === "ready") {
              readyResolve();
              continue;
            }
            if (payload.type === "browser-tool-call") {
              const turn = turns[activeTurnIndex];
              const calls = turnHostCalls[activeTurnIndex];
              const idx = calls.length;
              calls.push(payload);
              const reply = turn.hostHandler(payload, idx);
              if (reply.cancelInstead) {
                send({ type: "cancel", requestId: "cancel_" + String(payload.requestId), targetRequestId: payload.requestId });
              } else {
                send({
                  type: "browser-tool-result",
                  requestId: payload.requestId,
                  callId: payload.callId,
                  grantId,
                  success: reply.success,
                  output: typeof reply.output === "string" ? reply.output : JSON.stringify(reply.output),
                });
              }
              continue;
            }
            if (payload.type === "delta") {
              turnDeltas[activeTurnIndex].push(String(payload.text));
              continue;
            }
            if (payload.type === "result" || payload.type === "failure") {
              turnResolve?.(payload);
            }
          }
        } catch (error) {
          fail?.(error);
        }
      });
    });

    await ready;
    clearTimeout(deadline);

    const outcomes: TurnOutcome[] = [];
    for (let i = 0; i < turns.length; i++) {
      activeTurnIndex = i;
      const turn = turns[i];
      const result = await new Promise<Record<string, unknown>>((resolve, reject) => {
        turnResolve = resolve;
        fail = reject;
        deadline = setTimeout(() => reject(new Error(`Turn ${turn.requestId} timed out`)), 8_000);
        send({
          type: "generate",
          requestId: turn.requestId,
          prompt: turn.prompt,
          history: turn.history ?? [],
          provider: {
            kind: "litellm",
            providerId: "litellm",
            modelId: "fixture-model",
            baseUrl: `http://127.0.0.1:${address.port}/v1`,
          },
          browser: {
            version: 1,
            grantId,
            origin: "https://browser.invalid",
            tabScoped: true,
            tools: ["browser_open", "browser_navigate", "browser_snapshot"],
          },
          timeoutMs: 8_000,
          maxOutputTokens: 256,
        });
      });
      clearTimeout(deadline);
      outcomes.push({
        result,
        requests: turnRequests[i],
        hostCalls: turnHostCalls[i],
        deltas: turnDeltas[i],
      });
    }
    assert.equal(stderr, "");
    return outcomes;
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
      clearTimeout(terminate);
      clearTimeout(kill);
      clearTimeout(closeDeadline);
      server.closeAllConnections();
      await new Promise<void>(resolve => server.close(() => resolve()));
    }
  }
}

test("navigate refused as stale, then open succeeds: one answer, one page load", { timeout: 12_000 }, async () => {
  const url = "https://www.iana.org/domains";
  const heading = "IANA-managed Reserved Domains";
  const [outcome] = await runTurns([{
    requestId: "stale_then_open",
    prompt: `Can you open ${url} in the browser and tell me the heading?`,
    history: [
      { role: "user", content: "Open https://example.com in the browser and tell me the heading of the page." },
      { role: "assistant", content: "Example Domain" },
    ],
    providerSteps: [
      { toolCall: { name: "browser_navigate", arguments: { documentId: staleDocumentId, url } } },
      {
        assertRequest: body => {
          const tools = body.tools as { function: { name: string } }[];
          assert.deepEqual(tools.map(t => t.function.name), ["browser_open"], "Retry offers only browser_open");
          assert.equal(body.tool_choice, "required");
        },
        toolCall: { name: "browser_open", arguments: { url } },
      },
      { toolCall: { name: "browser_snapshot", arguments: {} } },
      { text: heading },
    ],
    hostHandler: call => {
      if (call.toolName === "browser_navigate") return { success: false, output: STALE_REFUSAL };
      if (call.toolName === "browser_open") return { success: true, output: { status: "opened" } };
      return { success: true, output: { documentId: liveDocumentId, url, origin: "https://www.iana.org", title: heading, text: heading, controls: [] } };
    },
  }]);
  assert.equal(outcome.result.type, "result");
  assert.equal(outcome.result.text, heading);
  assert.equal(outcome.deltas.join(""), heading, "Only one final answer reaches the chat");
  assert.equal(outcome.hostCalls.filter(c => c.toolName === "browser_open").length, 1, "Exactly one page load via browser_open");
  assert.equal(outcome.hostCalls.filter(c => c.toolName === "browser_navigate").length, 1);
});

test("navigate succeeds to requested address: no extra open", { timeout: 12_000 }, async () => {
  const url = "https://www.iana.org/domains";
  const heading = "IANA-managed Reserved Domains";
  const [outcome] = await runTurns([{
    requestId: "navigate_succeeds",
    prompt: `Can you open ${url} in the browser and tell me the heading?`,
    providerSteps: [
      { toolCall: { name: "browser_navigate", arguments: { documentId: liveDocumentId, url } } },
      { toolCall: { name: "browser_snapshot", arguments: {} } },
      { text: heading },
    ],
    hostHandler: call => {
      if (call.toolName === "browser_navigate") {
        return { success: true, output: { status: "submitted", documentId: liveDocumentId, url, navigationMayFollow: true } };
      }
      return { success: true, output: { documentId: liveDocumentId, url, origin: "https://www.iana.org", title: heading, text: heading, controls: [] } };
    },
  }]);
  assert.equal(outcome.result.type, "result");
  assert.equal(outcome.result.text, heading);
  assert.equal(outcome.deltas.join(""), heading);
  assert.equal(outcome.hostCalls.filter(c => c.toolName === "browser_open").length, 0, "No extra browser_open when navigate succeeded");
  assert.equal(outcome.hostCalls.filter(c => c.toolName === "browser_navigate").length, 1);
});

test("navigate to a different address than requested: does not count", { timeout: 12_000 }, async () => {
  const requested = "https://www.iana.org/domains";
  const other = "https://other.example/wrong";
  const [outcome] = await runTurns([{
    requestId: "navigate_different_address",
    prompt: `Can you open ${requested} in the browser and tell me the heading?`,
    providerSteps: [
      { toolCall: { name: "browser_navigate", arguments: { documentId: liveDocumentId, url: other } } },
    ],
    hostHandler: () => ({
      success: true,
      output: { status: "submitted", documentId: liveDocumentId, url: other, navigationMayFollow: true },
    }),
  }]);
  assert.equal(outcome.result.type, "failure");
  assert.equal(outcome.result.code, "browser-open-not-called");
  assert.equal(outcome.requests.length, 1, "No retry after navigating to a different address");
  assert.equal(outcome.hostCalls.filter(c => c.toolName === "browser_open").length, 0);
  assert.equal(outcome.deltas.join(""), "");
});

test("navigate declined by user: no further attempt", { timeout: 12_000 }, async () => {
  const url = "https://www.iana.org/domains";
  const [outcome] = await runTurns([{
    requestId: "navigate_declined",
    prompt: `Can you open ${url} in the browser and tell me the heading?`,
    providerSteps: [
      { toolCall: { name: "browser_navigate", arguments: { documentId: liveDocumentId, url } } },
    ],
    hostHandler: () => ({ success: false, output: ACCESS_DECLINED }),
  }]);
  assert.equal(outcome.result.type, "failure");
  assert.equal(outcome.result.code, "browser-open-not-called");
  assert.equal(outcome.requests.length, 1, "No retry after user declined");
  assert.equal(outcome.hostCalls.filter(c => c.toolName === "browser_open").length, 0);
});

test("navigate with unknown result: no further attempt", { timeout: 12_000 }, async () => {
  const url = "https://www.iana.org/domains";
  const [outcome] = await runTurns([{
    requestId: "navigate_unknown",
    prompt: `Can you open ${url} in the browser and tell me the heading?`,
    providerSteps: [
      { toolCall: { name: "browser_navigate", arguments: { documentId: liveDocumentId, url } } },
    ],
    hostHandler: () => ({ success: false, output: UNKNOWN_RESULT }),
  }]);
  assert.equal(outcome.result.type, "failure");
  assert.equal(outcome.result.code, "browser-open-not-called");
  assert.equal(outcome.requests.length, 1, "No retry when outcome is unknown");
  assert.equal(outcome.hostCalls.filter(c => c.toolName === "browser_open").length, 0);
});

test("stopped during navigate: no further attempt", { timeout: 12_000 }, async () => {
  const url = "https://www.iana.org/domains";
  const [outcome] = await runTurns([{
    requestId: "navigate_stopped",
    prompt: `Can you open ${url} in the browser and tell me the heading?`,
    providerSteps: [
      { toolCall: { name: "browser_navigate", arguments: { documentId: liveDocumentId, url } } },
    ],
    hostHandler: () => ({ success: false, output: "", cancelInstead: true }),
  }]);
  assert.equal(outcome.result.type, "failure");
  assert.equal(outcome.result.code, "cancelled");
  assert.equal(outcome.requests.length, 1, "No retry after Stop");
  assert.equal(outcome.hostCalls.filter(c => c.toolName === "browser_open").length, 0);
});

test("three different pages in a row in one chat through the real app runtime", { timeout: 20_000 }, async () => {
  const pages = [
    { url: "https://example.com", heading: "Example Domain", staleFirst: false },
    { url: "https://www.iana.org/domains", heading: "IANA-managed Reserved Domains", staleFirst: true },
    { url: "https://example.org/about", heading: "About Example", staleFirst: true },
  ];
  const history: { role: "assistant" | "user"; content: string }[] = [];
  const turns: TurnSpec[] = pages.map((page, index) => {
    const prompt = index === 0
      ? `Open ${page.url} in the browser and tell me the heading of the page.`
      : `Can you open ${page.url} in the browser and tell me the heading?`;
    const turnHistory = [...history];
    history.push({ role: "user", content: prompt }, { role: "assistant", content: page.heading });
    return {
      requestId: `three_pages_${index + 1}`,
      prompt,
      history: turnHistory,
      providerSteps: page.staleFirst
        ? [
            { toolCall: { name: "browser_navigate", arguments: { documentId: staleDocumentId, url: page.url } } },
            { toolCall: { name: "browser_open", arguments: { url: page.url } } },
            { toolCall: { name: "browser_snapshot", arguments: {} } },
            { text: page.heading },
          ]
        : [
            { toolCall: { name: "browser_open", arguments: { url: page.url } } },
            { toolCall: { name: "browser_snapshot", arguments: {} } },
            { text: page.heading },
          ],
      hostHandler: call => {
        if (call.toolName === "browser_navigate") return { success: false, output: STALE_REFUSAL };
        if (call.toolName === "browser_open") return { success: true, output: { status: "opened" } };
        return {
          success: true,
          output: {
            documentId: liveDocumentId,
            url: page.url,
            origin: new URL(page.url).origin,
            title: page.heading,
            text: page.heading,
            controls: [],
          },
        };
      },
    };
  });

  const outcomes = await runTurns(turns);
  for (let i = 0; i < pages.length; i++) {
    assert.equal(outcomes[i].result.type, "result", `Turn ${i + 1} must succeed`);
    assert.equal(outcomes[i].result.text, pages[i].heading);
    assert.equal(outcomes[i].deltas.join(""), pages[i].heading);
    assert.equal(outcomes[i].hostCalls.filter(c => c.toolName === "browser_open").length, 1, `Turn ${i + 1} loads page once`);
  }
});

