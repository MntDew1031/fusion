import { omitOllamaStatusRoute } from "./support/ollama-status-fixture.ts";
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { test } from "node:test";
import { generateNativeLocalResponse } from "../mastra-engine";
import { nativeFailureDiagnostic } from "../diagnostics";
import type { GenerateRequest } from "../protocol";
import { createNativeContextSummarizer } from "../../../../src/mastra/native-context-summary";
import { installLocalTestNetworkGuard } from "../../../../scripts/local-test-network.mjs";

// Every response is synthetic. The hosted adapters are redirected in this test
// process only, and the TCP guard refuses all destinations except this fixture.
test("native inference never replays a submitted POST across native entry points", { timeout: 120_000 }, async t => {
  const kinds = ["ollama", "llamacpp", "litellm", "custom", "openai", "openrouter"] as const;
  const failures = ["429", "503", "500", "plain-500", "reset", "retry-after"] as const;
  // prompt-check is ordinary generation, not Providers Test (catalog metadata)
  // or the separate Swift nonstreamed capacity probe.
  const modes = ["chat", "side-chat", "prompt-check", "archive-summary", "internal-summary"] as const;
  type Fixture = { id: string; kind: typeof kinds[number]; mode: typeof modes[number];
    failure: typeof failures[number]; posts: number };
  const fixtures: Fixture[] = kinds.flatMap(kind => modes
    .filter(mode => mode === "chat" || kind === "litellm" || kind === "custom")
    .flatMap(mode => failures.map(failure => ({ id: `fixture-${kind}-${mode}-${failure}`, kind, mode, failure, posts: 0 }))));
  const byId = new Map(fixtures.map(fixture => [fixture.id, fixture]));
  const marker = "SYNTHETIC_PRIVATE_ERROR_BODY";
  const server = createServer(async (request, response) => {
    if (omitOllamaStatusRoute(request, response)) return;
    assert.equal(request.method, "POST"); assert.ok(["/v1/chat/completions", "/api/chat"].includes(request.url ?? ""), String(request.url));
    const pieces: Buffer[] = [];
    for await (const piece of request) pieces.push(piece);
    const body = JSON.parse(Buffer.concat(pieces).toString("utf8"));
    const fixture = byId.get(body.model); assert(fixture); fixture.posts++;
    if (fixture.failure === "reset") {
      response.writeHead(200, { "content-type": "text/event-stream" });
      response.write(`data: ${JSON.stringify({ id: fixture.id, object: "chat.completion.chunk", created: 1,
        model: fixture.id, choices: [{ index: 0, delta: { content: "Synthetic partial" }, finish_reason: null }] })}\n\n`);
      setTimeout(() => response.destroy(), 25);
      return;
    }
    const status = fixture.failure === "retry-after" ? 429 : fixture.failure === "plain-500" ? 500 : Number(fixture.failure);
    response.writeHead(status, { "content-type": fixture.failure === "plain-500" ? "text/plain" : "application/json",
      ...(status === 429 ? { "retry-after": fixture.failure === "retry-after" ? "120" : "0" } : {}) });
    response.end(fixture.failure === "plain-500" ? marker : JSON.stringify({ error: {
      code: status === 429 ? "rate_limit_exceeded" : "internal_server_error", message: marker } }));
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  const address = server.address(); assert(address && typeof address === "object");
  const baseUrl = `http://127.0.0.1:${address.port}/v1`;
  const restoreNetwork = installLocalTestNetworkGuard([address.port]);
  const originalFetch = globalThis.fetch;
  globalThis.fetch = (input, init) => {
    const url = input instanceof Request ? input.url : String(input);
    assert(["https://api.openai.com/v1/chat/completions", "https://openrouter.ai/api/v1/chat/completions",
      `${baseUrl}/chat/completions`].includes(url));
    return originalFetch(`${baseUrl}/chat/completions`, init);
  };
  t.after(async () => {
    globalThis.fetch = originalFetch; restoreNetwork(); server.closeAllConnections();
    await new Promise<void>(resolve => server.close(() => resolve()));
  });
  const results: { id: string; before: number; after: number; elapsedMs: number; code: string;
    retryAfterSeconds?: number; errorBodyType?: string; observed: boolean }[] = [];
  // Bounded concurrency keeps the RED matrix practical without changing the
  // framework's real retry timers or replacing its execution path.
  let cursor = 0;
  await Promise.all(Array.from({ length: 12 }, async () => {
    for (;;) {
      const fixture = fixtures[cursor++]; if (!fixture) return;
      const before = fixture.posts, start = performance.now();
      const controller = new AbortController();
      const timer = setTimeout(() => controller.abort(), fixture.failure === "retry-after" ? 1500 : 12_000);
      const provider = { kind: fixture.kind, providerId: fixture.kind, modelId: fixture.id,
        baseUrl: fixture.kind === "openai" ? "https://api.openai.com/v1"
          : fixture.kind === "openrouter" ? "https://openrouter.ai/api/v1" : baseUrl,
        ...(["openai", "openrouter"].includes(fixture.kind) ? { apiKey: "synthetic-fixture-key" } : {}) };
      let caught: unknown; let observed = false;
      try {
        if (fixture.mode === "internal-summary") {
          await createNativeContextSummarizer(provider, { version: 1, capacityTokens: 8192, capacityProvenance: "manual",
            outputReserveTokens: 512, accountingPolicy: "estimated-openai-compatible-body-v1" })(
              "Summarize synthetic observations.", controller.signal, () => {});
        } else {
          const request: GenerateRequest = { type: "generate", requestId: fixture.id,
            prompt: fixture.mode === "prompt-check" ? "Reply with exactly: Ready" : "Synthetic fixture prompt.",
            history: fixture.mode === "side-chat" ? [{ role: "user", content: "Synthetic side conversation." }] : [],
            provider, maxOutputTokens: 128, timeoutMs: 12_000,
            ...(fixture.mode === "archive-summary" ? { inferenceProfile: "context-summary" } : {}) };
          await generateNativeLocalResponse(request, controller.signal, async () => { observed = true; });
        }
      } catch (error) { caught = error; }
      finally { clearTimeout(timer); }
      const diagnostic = nativeFailureDiagnostic(caught);
      assert.equal(JSON.stringify(diagnostic).includes(marker), false);
      results.push({ id: fixture.id, before, after: fixture.posts, elapsedMs: Math.round(performance.now() - start),
        code: caught === undefined ? "unexpected-success" : diagnostic.code,
        ...diagnostic.provider, observed });
    }
  }));
  results.sort((a, b) => a.id.localeCompare(b.id));
  for (const result of results) t.diagnostic(JSON.stringify(result));
  const violations = results.filter(result => result.before !== 0 || result.after !== 1
    || result.code === "unexpected-success"
    || (result.id.endsWith("retry-after") && (result.elapsedMs >= 1400 || result.retryAfterSeconds !== 120)));
  assert.deepEqual(violations, [], "One POST per invocation, including failures and Retry-After without an automatic wait");
  for (const result of results.filter(result => result.id.endsWith("plain-500"))) {
    assert.equal(result.code, "provider-unavailable"); assert.equal(result.errorBodyType, "text");
  }
});
