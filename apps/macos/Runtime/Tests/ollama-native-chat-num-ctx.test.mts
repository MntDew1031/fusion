import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { createServer } from "node:http";
import test from "node:test";
import { generateNativeLocalResponse } from "../mastra-engine.ts";
import { nativeFailureDiagnostic } from "../diagnostics.ts";
import { createNativeProviderModel, prepareNativeOllamaTurn } from "../../../../src/mastra/native-model.ts";
import { createNativeContextSummarizer } from "../../../../src/mastra/native-context-summary.ts";
import { NATIVE_WORKSPACE_TOOL_NAMES } from "../../../../src/mastra/tools/native-workspace-tool-schema.ts";

const TEST_MODEL = "local-test-9b";

// Made-up Ollama that behaves like the auditor's measurement:
// /v1/chat/completions loads the model with 4096; /api/chat without options loads
// ollamaOwnContext; /api/chat with options.num_ctx loads num_ctx (or fails OOM).
function startMeasuredOllama(options: {
  apiChatMissing?: boolean;
  modelMissing?: boolean;
  ollamaOwnContext?: number;
  initiallyLoaded?: boolean;
  oomAbove?: number;
  activeContextCap?: number;
  attemptTool?: boolean;
  toolsUnsupported?: boolean;
  loadDelayMs?: number;
  psUnavailable?: boolean;
} = {}) {
  const ownContext = options.ollamaOwnContext ?? 4096;
  let loadedContext: number | undefined = options.initiallyLoaded ? ownContext : undefined;
  const paths: string[] = [];
  const numCtxSeen: Array<number | undefined> = [];
  const bodies: Array<Record<string, unknown>> = [];
  const server = createServer(async (req, res) => {
    let body = "";
    for await (const chunk of req) body += chunk;
    const path = (req.url ?? "").split("?")[0];
    paths.push(req.method + " " + path);
    if (req.method === "GET" && path === "/api/ps") {
      if (options.psUnavailable) {
        res.writeHead(404);
        res.end();
        return;
      }
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({
        models: loadedContext === undefined ? [] : [{ name: TEST_MODEL, model: TEST_MODEL, context_length: loadedContext }],
      }));
      return;
    }
    if (req.method === "POST" && path === "/api/chat") {
      if (options.apiChatMissing || options.modelMissing) {
        res.writeHead(404, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: options.modelMissing ? `model "${TEST_MODEL}" not found` : "not found" }));
        return;
      }
      const parsed = JSON.parse(body || "{}") as Record<string, any>;
      bodies.push(parsed);
      const numCtx = parsed?.options?.num_ctx;
      const isLoadProbe = Array.isArray(parsed.messages) && parsed.messages.length === 0 && parsed.options === undefined;
      if (isLoadProbe) {
        if (options.loadDelayMs) await new Promise(resolve => setTimeout(resolve, options.loadDelayMs));
        loadedContext = ownContext;
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ model: TEST_MODEL, message: { role: "assistant", content: "" }, done: true }));
        return;
      }
      numCtxSeen.push(typeof numCtx === "number" ? numCtx : undefined);
      const asked = typeof numCtx === "number" ? numCtx : ownContext;
      if (options.oomAbove !== undefined && asked > options.oomAbove) {
        res.writeHead(500, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: "model requires more system memory (12.4 GiB) than is available (8.1 GiB)" }));
        return;
      }
      if (options.toolsUnsupported && parsed.tools?.length > 0) {
        res.writeHead(400, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: `${TEST_MODEL} does not support tools` }));
        return;
      }
      loadedContext = Math.min(asked, options.activeContextCap ?? asked);
      if (parsed.stream === false) {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({
          model: TEST_MODEL, created_at: "2027-01-01T00:00:01Z",
          message: { role: "assistant", content: "Done" }, done: true, done_reason: "stop",
          prompt_eval_count: 10, eval_count: 1,
        }));
        return;
      }
      res.writeHead(200, { "content-type": "application/x-ndjson" });
      if (options.attemptTool && numCtxSeen.length === 1) {
        res.end([
          { model: TEST_MODEL, message: { role: "assistant", thinking: "Read the fixture.",
            tool_calls: [{ function: { name: "readFile", arguments: { path: "fixture.txt" } } }] }, done: false },
          { model: TEST_MODEL, message: { role: "assistant", content: "" }, done: true, done_reason: "stop" },
        ].map(frame => JSON.stringify(frame) + "\n").join(""));
        return;
      }
      res.end(
        JSON.stringify({ model: TEST_MODEL, created_at: "2027-01-01T00:00:00Z", message: { role: "assistant", content: "Done" }, done: false }) + "\n" +
        JSON.stringify({ model: TEST_MODEL, created_at: "2027-01-01T00:00:01Z", message: { role: "assistant", content: "" }, done: true, done_reason: "stop", prompt_eval_count: 10, eval_count: 1 }) + "\n",
      );
      return;
    }
    if (req.method === "POST" && path.endsWith("/chat/completions")) {
      loadedContext = 4096;
      const chunk = (delta: unknown, finishReason: string | null) =>
        "data: " + JSON.stringify({ id: "f", object: "chat.completion.chunk", model: TEST_MODEL, created: 1,
          choices: [{ index: 0, delta, finish_reason: finishReason }] }) + "\n\n";
      res.writeHead(200, { "content-type": "text/event-stream" });
      res.end(chunk({ content: "Done" }, null) + chunk({}, "stop") + "data: [DONE]\n\n");
      return;
    }
    res.writeHead(404);
    res.end();
  });
  return { server, paths, numCtxSeen, bodies, loaded: () => loadedContext };
}

function request(
  baseUrl: string,
  kind: "ollama" | "llamacpp",
  namedAdapter?: "ollama",
  overrides: Record<string, unknown> = {},
) {
  return {
    type: "generate" as const,
    requestId: "m88-" + kind + (namedAdapter ? "-named" : ""),
    prompt: "Say done.",
    history: [],
    provider: {
      kind,
      providerId: namedAdapter ? "12345678-1234-4234-8234-123456789abc" : kind,
      modelId: TEST_MODEL,
      ...(namedAdapter ? { namedAdapter } : {}),
      baseUrl,
    },
    timeoutMs: 8_000,
    maxOutputTokens: 8_192,
    contextPolicy: {
      version: 1 as const,
      capacityTokens: 16_384,
      capacityProvenance: "fallback" as const,
      outputReserveTokens: 8_192,
      accountingPolicy: "estimated-openai-compatible-body-v1" as const,
    },
    ...overrides,
  };
}

async function runResult(req: unknown) {
  let reply = "";
  const result = await generateNativeLocalResponse(
    req as any,
    AbortSignal.timeout(8_000),
    async d => { reply += d; },
    async () => { throw new Error("no tool"); },
    async () => { throw new Error("no tool"); },
  );
  return { reply, estimatedInputTokens: result.estimatedInputTokens, ollamaContext: result.ollamaContext };
}
async function run(req: unknown) { return (await runResult(req)).reply; }

for (const c of [
  { label: "old Ollama connection", kind: "ollama" as const, namedAdapter: undefined },
  { label: "named Ollama connection", kind: "ollama" as const, namedAdapter: "ollama" as const },
]) {
  test("M88: " + c.label + " sends chat to /api/chat with num_ctx so Ollama runs with the asked size", async context => {
    const fake = startMeasuredOllama();
    await new Promise<void>(resolve => fake.server.listen(0, "127.0.0.1", resolve));
    context.after(() => new Promise<void>(resolve => fake.server.close(() => resolve())));
    const address = fake.server.address();
    assert(address && typeof address === "object");
    const reply = await run(request("http://127.0.0.1:" + address.port + "/v1", c.kind, c.namedAdapter));
    assert.equal(reply, "Done");
    assert.ok(fake.paths.includes("POST /api/chat"), "Ollama chat must use /api/chat, saw: " + fake.paths.join(", "));
    assert.ok(!fake.paths.some(p => p.endsWith("/chat/completions")), "Ollama chat must not use /v1, saw: " + fake.paths.join(", "));
    assert.ok((fake.numCtxSeen[0] ?? 0) >= 16_384, "num_ctx must be at least 16,384, saw " + fake.numCtxSeen[0]);
    assert.ok((fake.loaded() ?? 0) >= 16_384, "Ollama must end up loaded with at least 16,384, saw " + fake.loaded());
  });
}

test("M88: a llama.cpp connection keeps using /v1", async context => {
  const fake = startMeasuredOllama();
  await new Promise<void>(resolve => fake.server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => fake.server.close(() => resolve())));
  const address = fake.server.address();
  assert(address && typeof address === "object");
  const reply = await run(request("http://127.0.0.1:" + address.port + "/v1", "llamacpp"));
  assert.equal(reply, "Done");
  assert.ok(fake.paths.some(p => p.endsWith("/chat/completions")));
  assert.ok(!fake.paths.includes("POST /api/chat"));
});

test("M88: when /api/chat is missing (404) an Ollama connection falls back to /v1", async context => {
  const fake = startMeasuredOllama({ apiChatMissing: true });
  await new Promise<void>(resolve => fake.server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => fake.server.close(() => resolve())));
  const address = fake.server.address();
  assert(address && typeof address === "object");
  const reply = await run(request("http://127.0.0.1:" + address.port + "/v1", "ollama"));
  assert.equal(reply, "Done");
  assert.ok(fake.paths.some(p => p.endsWith("/chat/completions")), "fallback to /v1 expected, saw: " + fake.paths.join(", "));
});

test("M88: a missing Ollama model returns a clear error without retrying the prompt through /v1", async context => {
  const fake = startMeasuredOllama({ modelMissing: true, initiallyLoaded: true });
  await new Promise<void>(resolve => fake.server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => fake.server.close(() => resolve())));
  const address = fake.server.address();
  assert(address && typeof address === "object");
  const provider = { kind: "ollama", namedAdapter: "ollama", providerId: "12345678-1234-4234-8234-123456789abc",
    modelId: TEST_MODEL, baseUrl: "http://127.0.0.1:" + address.port + "/v1" } as const;
  const signal = AbortSignal.timeout(5_000);
  const ollamaTurn = await prepareNativeOllamaTurn(provider, undefined, undefined, signal);
  assert(ollamaTurn);
  const model = createNativeProviderModel(provider, { ollamaTurn });
  const [outcome] = await Promise.allSettled([model.doGenerate({
    abortSignal: signal, prompt: [{ role: "user", content: [{ type: "text", text: "Check." }] }],
  })]);
  assert.deepEqual(fake.paths.filter(path => path.startsWith("POST ")), ["POST /api/chat"]);
  assert.equal(ollamaTurn.nativeAvailable, true);
  assert.equal(outcome.status, "rejected");
  if (outcome.status === "rejected") {
    const diagnostic = nativeFailureDiagnostic(outcome.reason);
    assert.equal(diagnostic.code, "provider-model-unavailable");
    assert.match(diagnostic.message, /check the model ID/i);
  }
});

test("M88 point 2: learns Ollama's own context by loading once without options and reading /api/ps, and never shrinks a larger Ollama setting", async context => {
  const fake = startMeasuredOllama({ ollamaOwnContext: 32_768, initiallyLoaded: false });
  await new Promise<void>(resolve => fake.server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => fake.server.close(() => resolve())));
  const address = fake.server.address();
  assert(address && typeof address === "object");
  const reply = await run(request("http://127.0.0.1:" + address.port + "/v1", "ollama", "ollama"));
  assert.ok(
    fake.bodies.some(b => Array.isArray(b.messages) && b.messages.length === 0 && b.options === undefined),
    "the real Send must load the model without options to learn Ollama's own size",
  );
  assert.ok(fake.paths.includes("GET /api/ps"));
  assert.equal(reply, "Done");
  assert.equal(fake.numCtxSeen[0], 32_768, "must never shrink Ollama's larger 32,768 setting to 16,384");
  assert.equal(fake.loaded(), 32_768);
});

test("M88 point 3: every request of a chat, summaries included, uses the same num_ctx", async context => {
  const fake = startMeasuredOllama();
  await new Promise<void>(resolve => fake.server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => fake.server.close(() => resolve())));
  const address = fake.server.address();
  assert(address && typeof address === "object");
  const baseUrl = "http://127.0.0.1:" + address.port + "/v1";
  const policy = {
    version: 1 as const,
    capacityTokens: 24_576,
    capacityProvenance: "manual" as const,
    outputReserveTokens: 4_096,
    accountingPolicy: "estimated-openai-compatible-body-v1" as const,
  };
  const req = request(baseUrl, "ollama", "ollama", { contextPolicy: policy, maxOutputTokens: 4_096 });
  await run(req);
  const summarize = createNativeContextSummarizer(req.provider as any, policy);
  await summarize("Summarize this short turn.", AbortSignal.timeout(5_000), () => {});
  assert.equal(fake.numCtxSeen.length, 2, "primary + summary should both hit /api/chat");
  assert.equal(fake.numCtxSeen[0], 24_576);
  assert.equal(fake.numCtxSeen[1], 24_576, "summary must use the exact same num_ctx as the chat");
});

test("M88 point 5: Ollama memory error fails plainly naming a smaller limit with no silent retry", async context => {
  const fake = startMeasuredOllama({ oomAbove: 8_192 });
  await new Promise<void>(resolve => fake.server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => fake.server.close(() => resolve())));
  const address = fake.server.address();
  assert(address && typeof address === "object");
  let caught: unknown;
  try {
    await run(request("http://127.0.0.1:" + address.port + "/v1", "ollama", "ollama"));
  } catch (error) {
    caught = error;
  }
  assert.ok(caught, "OOM must fail, not succeed");
  assert.equal(fake.numCtxSeen.length, 1, "must NOT silently retry with a cut context");
  const diag = nativeFailureDiagnostic(caught);
  assert.equal(diag.code, "provider-model-memory-exceeded", "expected memory failure code, got: " + diag.code);
  assert.match(diag.message, /memory/i, "message must plainly mention memory: " + diag.message);
  assert.match(diag.message, /8,192|8192/, "message must name a smaller limit to try: " + diag.message);
});

test("M88 point 8: engine settles real request estimatedInputTokens including instructions and tools", async context => {
  const fake = startMeasuredOllama();
  await new Promise<void>(resolve => fake.server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => fake.server.close(() => resolve())));
  const address = fake.server.address();
  assert(address && typeof address === "object");
  const req = request("http://127.0.0.1:" + address.port + "/v1", "ollama", "ollama", {
    prompt: "Hi",
    workspace: {
      version: 1,
      grantId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
      tools: [...NATIVE_WORKSPACE_TOOL_NAMES],
    },
  });
  const result = await runResult(req);
  const maxEstimated = result.estimatedInputTokens ?? 0;
  assert.ok(
    maxEstimated > 500,
    "engine must report real request size including instructions and tools (> 500 tokens), saw: " + maxEstimated,
  );
});


test("M88 review: an active 4,096-token Ollama accepts a larger automatic request", async context => {
  const fake = startMeasuredOllama({ initiallyLoaded: true });
  await new Promise<void>(resolve => fake.server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => fake.server.close(() => resolve())));
  const address = fake.server.address();
  assert(address && typeof address === "object");
  const baseUrl = "http://127.0.0.1:" + address.port + "/v1";
  const reply = await run(request(baseUrl, "ollama", "ollama", {
    prompt: "Describe this fixture. " + "seed ".repeat(3500),
    maxOutputTokens: 1_024,
    contextPolicy: {
      version: 1,
      capacityTokens: 4_096,
      capacityProvenance: "advertised",
      outputReserveTokens: 1_024,
      accountingPolicy: "estimated-openai-compatible-body-v1",
    },
  }));
  assert.equal(reply, "Done");
  assert.deepEqual(fake.numCtxSeen, [16_384]);
});

test("M88 review: a rejected request settles with its instructions and tool size", async context => {
  const fake = startMeasuredOllama();
  await new Promise<void>(resolve => fake.server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => fake.server.close(() => resolve())));
  const address = fake.server.address();
  assert(address && typeof address === "object");
  const req = request("http://127.0.0.1:" + address.port + "/v1", "ollama", "ollama", {
    prompt: "Check.",
    maxOutputTokens: 512,
    contextPolicy: {
      version: 1,
      capacityTokens: 1_024,
      capacityProvenance: "manual",
      outputReserveTokens: 512,
      accountingPolicy: "estimated-openai-compatible-body-v1",
    },
    workspace: { version: 1, grantId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", tools: [...NATIVE_WORKSPACE_TOOL_NAMES] },
  });
  let settledSize: number | undefined;
  await assert.rejects(generateNativeLocalResponse(req as any, AbortSignal.timeout(5000), async () => {},
    async () => { throw new Error("No tool should run"); }, undefined, undefined,
    async (_charges, _confirmed, estimated) => { settledSize = estimated; }),
    error => nativeFailureDiagnostic(error).code === "provider-context-exceeded");
  assert.equal(fake.numCtxSeen.length, 0);
  assert.ok((settledSize ?? 0) > 512, "settlement must report the real serialized request size");
});

test("M88 review: named HTTPS Ollama posts the native body to /api/chat", async () => {
  const seen: string[] = [];
  const model = createNativeProviderModel({
    kind: "ollama", namedAdapter: "ollama", providerId: "12345678-1234-4234-8234-123456789abc",
    modelId: TEST_MODEL, baseUrl: "https://models.example.invalid/v1",
  }, { transport: async (input, init) => {
    seen.push(new URL(String(input)).pathname);
    assert.equal(JSON.parse(String(init?.body)).options.num_ctx, 16_384);
    return Response.json({ message: { role: "assistant", content: "Done" }, done: true });
  } });
  await model.doGenerate({ prompt: [{ role: "user", content: [{ type: "text", text: "Check." }] }] });
  assert.deepEqual(seen, ["/api/chat"]);
});

for (const adapter of [undefined, "ollama"] as const) {
  test(`M88 review: ${adapter ? "named" : "legacy"} Ollama reports a clamp and uses the confirmed size on the next send`, async context => {
    const fake = startMeasuredOllama({ activeContextCap: 12_288, initiallyLoaded: true });
    await new Promise<void>(resolve => fake.server.listen(0, "127.0.0.1", resolve));
    context.after(() => new Promise<void>(resolve => fake.server.close(() => resolve())));
    const address = fake.server.address();
    assert(address && typeof address === "object");
    const req = request("http://127.0.0.1:" + address.port + "/v1", "ollama", adapter);
    const first = await runResult(req);
    assert.equal(first.reply, "Done");
    assert.deepEqual(first.ollamaContext, { requestedTokens: 16_384, activeTokens: 12_288 });
    assert.equal(fake.paths.at(-1), "GET /api/ps", "read the active size after the answer");
    const next = { ...req, provider: { ...req.provider, ollamaPreviousContext: first.ollamaContext } };
    assert.equal(await run(next), "Done");
    assert.deepEqual(fake.numCtxSeen, [16_384, 12_288]);
  });
}

test("M88 review: a reported Ollama limit wins over the general default", async context => {
  const fake = startMeasuredOllama({ ollamaOwnContext: 32_768, initiallyLoaded: true });
  await new Promise<void>(resolve => fake.server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => fake.server.close(() => resolve())));
  const address = fake.server.address();
  assert(address && typeof address === "object");
  const req = request("http://127.0.0.1:" + address.port + "/v1", "ollama", "ollama");
  assert.equal(await run({ ...req, provider: { ...req.provider, ollamaGeneralDefaultTokens: 16_384 },
    contextPolicy: { ...req.contextPolicy, capacityProvenance: "manual" } }), "Done");
  assert.deepEqual(fake.numCtxSeen, [32_768]);
});

test("M88 review: an automatic larger Ollama window pins both primary and nested summary without changing the IPC reservation", async context => {
  const fake = startMeasuredOllama({ ollamaOwnContext: 32_768, initiallyLoaded: true });
  await new Promise<void>(resolve => fake.server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => fake.server.close(() => resolve())));
  const address = fake.server.address();
  assert(address && typeof address === "object");
  const history = Array.from({ length: 18 }, (_, index) => ({
    role: index % 2 ? "assistant" : "user",
    content: `Earlier turn ${index}: ` + "Previous observation. ".repeat(370),
  }));
  const req = request("http://127.0.0.1:" + address.port + "/v1", "ollama", "ollama", { history });
  let reservations: number[] = [];
  const result = await generateNativeLocalResponse(req as any, AbortSignal.timeout(8_000), async () => {},
    undefined, undefined, undefined, async charges => { reservations = charges.map(charge => charge.reservedInputTokens); });
  assert.equal(result.text, "Done");
  assert.ok(fake.numCtxSeen.length >= 2, "the real Send must make at least one nested summary");
  assert.ok(fake.numCtxSeen.every(value => value === 32_768));
  assert.ok(reservations.length > 0);
  assert.deepEqual(new Set(reservations), new Set([req.contextPolicy.capacityTokens]));
});

test("M88 review: the native engine runs an allowed tool once and sends its named result on the same window", async context => {
  const fake = startMeasuredOllama({ attemptTool: true, initiallyLoaded: true, ollamaOwnContext: 32_768 });
  await new Promise<void>(resolve => fake.server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => fake.server.close(() => resolve())));
  const address = fake.server.address();
  assert(address && typeof address === "object");
  const grantId = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
  const req = request("http://127.0.0.1:" + address.port + "/v1", "ollama", "ollama", {
    prompt: "Read fixture.txt and tell me when done.",
    workspace: { version: 1, grantId, tools: ["readFile"] },
  });
  let calls = 0;
  const result = await generateNativeLocalResponse(req as any, AbortSignal.timeout(8_000), async () => {}, async call => {
    calls++;
    assert.equal(call.grantId, grantId);
    assert.equal(call.toolName, "readFile");
    assert.deepEqual(call.arguments, { path: "fixture.txt" });
    return { success: true, output: JSON.stringify({ path: "fixture.txt", text: "Sample note", byteCount: 11, sha256: "a".repeat(64) }) };
  });
  assert.equal(result.text, "Done");
  assert.equal(calls, 1);
  assert.deepEqual(fake.numCtxSeen, [32_768, 32_768]);
  const messages = fake.bodies[1].messages as Array<{ role: string; tool_name?: string; content: string }>;
  const receipt = messages.find(message => message.role === "tool");
  assert.equal(receipt?.tool_name, "readFile");
  assert.match(receipt?.content ?? "", /Sample note/);
});

test("M88 review: a native Ollama tool refusal keeps the tool capability diagnostic", async context => {
  const fake = startMeasuredOllama({ toolsUnsupported: true, initiallyLoaded: true });
  await new Promise<void>(resolve => fake.server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => fake.server.close(() => resolve())));
  const address = fake.server.address();
  assert(address && typeof address === "object");
  const req = request("http://127.0.0.1:" + address.port + "/v1", "ollama", "ollama", {
    prompt: "Read fixture.txt.",
    workspace: { version: 1, grantId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", tools: ["readFile"] },
  });
  await assert.rejects(run(req), error => nativeFailureDiagnostic(error).code === "provider-tools-unsupported");
  assert.deepEqual(fake.numCtxSeen, [16_384]);
  assert.ok(fake.paths.every(path => !path.includes("/chat/completions")));
});

test("M88 review: a cold Ollama model can take more than five seconds to reveal its larger window", async context => {
  const fake = startMeasuredOllama({ ollamaOwnContext: 32_768, loadDelayMs: 5_150 });
  await new Promise<void>(resolve => fake.server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => fake.server.close(() => resolve())));
  const address = fake.server.address();
  assert(address && typeof address === "object");
  const reply = await run(request("http://127.0.0.1:" + address.port + "/v1", "ollama", "ollama"));
  assert.equal(reply, "Done");
  assert.deepEqual(fake.numCtxSeen, [32_768]);
});

test("M88 review: a new runtime process reuses a still-confirmed clamp forwarded by the Mac", async context => {
  const fake = startMeasuredOllama({ activeContextCap: 12_288, initiallyLoaded: true });
  await new Promise<void>(resolve => fake.server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => fake.server.close(() => resolve())));
  const address = fake.server.address();
  assert(address && typeof address === "object");
  const req = request("http://127.0.0.1:" + address.port + "/v1", "ollama", "ollama");
  const first = await runResult(req);
  assert.deepEqual(first.ollamaContext, { requestedTokens: 16_384, activeTokens: 12_288 });
  const command = `
    import { generateNativeLocalResponse } from "./apps/macos/Runtime/mastra-engine.ts";
    const request = JSON.parse(process.argv[1]);
    const result = await generateNativeLocalResponse(request, AbortSignal.timeout(5000), async () => {});
    console.log("fixture result " + result.text);
  `;
  const next = { ...req, provider: { ...req.provider, ollamaPreviousContext: first.ollamaContext } };
  const { stdout } = await promisify(execFile)(process.execPath, [
    "--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", "--experimental-strip-types",
    "--import=./scripts/register-ts-test-loader.mjs", "--input-type=module", "-e", command, JSON.stringify(next),
  ], { timeout: 10_000 });
  assert.match(stdout, /fixture result Done/);
  assert.deepEqual(fake.numCtxSeen, [16_384, 12_288]);
});

test("M88 review: a smaller general default survives the Mac planning floor if the server reports nothing", async context => {
  const fake = startMeasuredOllama({ psUnavailable: true });
  await new Promise<void>(resolve => fake.server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => fake.server.close(() => resolve())));
  const address = fake.server.address();
  assert(address && typeof address === "object");
  const req = request("http://127.0.0.1:" + address.port + "/v1", "ollama", "ollama");
  const provider = { ...req.provider, ollamaGeneralDefaultTokens: 8_192 };
  assert.equal(await run({ ...req, provider }), "Done");
  assert.deepEqual(fake.numCtxSeen, [8_192]);
});
