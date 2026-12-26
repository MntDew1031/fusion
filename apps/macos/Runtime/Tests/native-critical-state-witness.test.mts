import assert from "node:assert/strict";
import { createServer } from "node:http";
import { test } from "node:test";
import { generateNativeLocalResponse } from "../mastra-engine";
import type { GenerateRequest } from "../protocol";
import { createNativeProviderModel } from "../../../../src/mastra/native-model";
import { NativeCriticalStateWitness, NativeCriticalStateWitnessError } from "../../../../src/mastra/native-critical-state-witness";

import { NATIVE_WORKSPACE_MAX_CALLS } from "../../../../src/mastra/tools/native-workspace-tool-schema";
import { NATIVE_BROWSER_MAX_CALLS } from "../../../../src/mastra/tools/native-browser-tool-schema";

const critical = "Historical critical tool states (fusion.tool-state):\n14 exact synthetic receipts; cancelled outcome unknown.";
const config = { kind: "litellm" as const, providerId: "litellm", modelId: "example-legacy-qwen3.8:27b",
  baseUrl: "http://127.0.0.1:1/v1", apiKey: "fixture-key" };
const policy = { version: 1 as const, capacityTokens: 131_072, capacityProvenance: "manual" as const,
  outputReserveTokens: 128, accountingPolicy: "estimated-openai-compatible-body-v1" as const };
const sse = `data: ${JSON.stringify({ id: "fixture", object: "chat.completion.chunk", created: 1,
  model: config.modelId, choices: [{ index: 0, delta: { content: "Ready" }, finish_reason: null }] })}\n\n`
  + `data: ${JSON.stringify({ id: "fixture", object: "chat.completion.chunk", created: 1,
    model: config.modelId, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] })}\n\ndata: [DONE]\n\n`;

test("complete native generation witnesses the exact prepared assistant history after response headers", async context => {
  const outbound: Record<string, unknown>[] = [];
  const witness: unknown[] = [];
  const server = createServer(async (incoming, response) => {
    assert.equal(incoming.url, "/v1/chat/completions");
    let body = "";
    for await (const chunk of incoming) body += chunk;
    outbound.push(JSON.parse(body));
    response.writeHead(200, { "content-type": "text/event-stream" });
    response.end(sse);
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => server.close(() => resolve())));
  const address = server.address();
  assert(address && typeof address === "object");
  const request: GenerateRequest = { type: "generate", requestId: "witness_fixture", prompt: "Reply briefly.",
    history: [{ role: "assistant", content: critical }],
    provider: { ...config, baseUrl: `http://127.0.0.1:${address.port}/v1` }, timeoutMs: 5000,
    maxOutputTokens: 128, maxTurnOutputTokens: 1024, contextPolicy: policy,
    criticalStateExpectation: { version: 1, historyIndex: 0, receiptCount: 14 } };
  const result = await generateNativeLocalResponse(request, AbortSignal.timeout(5000), async () => {},
    undefined, undefined, undefined, async () => {}, async (invocation, receiptCount) => {
      witness.push({ type: "request-witness", requestId: request.requestId, version: 1,
        stage: "transport-responded", invocation, receiptCount, copies: 1 });
    });
  assert.equal(result.text, "Ready");
  assert.equal(outbound.length, 1);
  assert.equal((outbound[0].messages as { role: string; content: string }[]).filter(
    message => message.role === "assistant" && message.content.includes(critical)).length, 1);
  assert.deepEqual(witness, [{ type: "request-witness", requestId: "witness_fixture", version: 1,
    stage: "transport-responded", invocation: 1, receiptCount: 14, copies: 1 }]);
  assert.equal(JSON.stringify(witness).includes(critical), false);
  assert.equal(JSON.stringify(witness).includes(config.apiKey), false);
  await assert.rejects(generateNativeLocalResponse({ ...request, contextPolicy: undefined },
    AbortSignal.timeout(5000), async () => {}, undefined, undefined, undefined, undefined,
    async () => {}), NativeCriticalStateWitnessError);
  assert.equal(outbound.length, 1, "missing context policy stops before provider dispatch");
});

test("missing, altered and duplicate prepared history refuse provider dispatch", async () => {
  let calls = 0;
  const transport = async () => { calls += 1; throw new Error("Unexpected provider call."); };
  const original = [{ role: "assistant", content: critical }, { role: "user", content: "Continue." }];
  for (const messages of [
    [{ role: "user", content: "Continue." }],
    [{ role: "assistant", content: critical.replace("unknown", "known") }, original[1]],
    [original[0], original[0], original[1]],
    [original[0], { role: "user", content: critical }],
  ]) {
    const model = createNativeProviderModel(config, { transport, prepareMessages: async () => messages,
      criticalStateWitness: new NativeCriticalStateWitness(critical, 14, 109, async () => {}) });
    await assert.rejects(async () => model.doGenerate({ prompt: [
      { role: "assistant", content: [{ type: "text", text: critical }] },
      { role: "user", content: [{ type: "text", text: "Continue." }] },
    ], maxOutputTokens: 128 }), NativeCriticalStateWitnessError);
  }
  assert.equal(calls, 0);
});

test("combined assistant text is accepted, while timeout, abort and failed publication yield no proof", async () => {
  const combined = new NativeCriticalStateWitness(critical, 14, 109, async () => {});
  assert.equal(combined.verify(JSON.stringify({ messages: [{ role: "assistant", content: [
    { type: "text", text: critical.slice(0, 42) }, { type: "text", text: critical.slice(42) },
  ] }] })), 1);
  for (const content of [
    [{ type: "image_url", text: critical }],
    [{ type: "text", text: critical, hidden: critical }],
    null,
  ]) {
    const malformed = new NativeCriticalStateWitness(critical, 14, 109, async () => {});
    assert.throws(() => malformed.verify(JSON.stringify({ messages: [
      { role: "assistant", content: critical }, { role: "user", content },
    ] })), NativeCriticalStateWitnessError);
  }
  let published = 0;
  let cancelled = 0;
  for (const failure of ["timeout", "abort", "publication"] as const) {
    const controller = new AbortController();
    const model = createNativeProviderModel(config, {
      transport: async () => {
        if (failure === "abort") controller.abort();
        if (failure !== "publication") throw new Error("Synthetic transport ended.");
        return new Response(new ReadableStream({ cancel() { cancelled += 1; } }),
          { status: 200, headers: { "content-type": "text/event-stream" } });
      },
      criticalStateWitness: new NativeCriticalStateWitness(critical, 14, 109, async () => {
        if (failure === "publication") throw new Error("Synthetic output failed.");
        published += 1;
      }),
    });
    await assert.rejects(async () => model.doStream({ prompt: [
      { role: "assistant", content: [{ type: "text", text: critical }] },
      { role: "user", content: [{ type: "text", text: "Continue." }] },
    ], maxOutputTokens: 128, abortSignal: controller.signal }));
  }
  assert.equal(published, 0);
  assert.equal(cancelled, 1);
});

test("witness budget covers 96 workspace calls, 48 browser calls and the final response, then fails closed", async () => {
  const maximum = NATIVE_WORKSPACE_MAX_CALLS + NATIVE_BROWSER_MAX_CALLS + 1;
  assert.equal(maximum, 145);
  const body = JSON.stringify({ messages: [{ role: "assistant", content: critical }] });
  const published: number[] = [];
  const witness = new NativeCriticalStateWitness(critical, 512, maximum, async (invocation, count) => {
    assert.equal(count, 512);
    published.push(invocation);
  });
  for (let invocation = 1; invocation <= maximum; invocation += 1) {
    assert.equal(witness.verify(body), invocation);
    await witness.responded(invocation);
  }
  assert.equal(published.length, 145);
  assert.equal(published.at(-1), 145);
  assert.throws(() => witness.verify(body), NativeCriticalStateWitnessError);
  for (const invalid of [0, maximum + 1, 1.5, NaN, Infinity]) {
    assert.throws(() => new NativeCriticalStateWitness(critical, 1, invalid, async () => {}), NativeCriticalStateWitnessError);
  }
  assert.throws(() => new NativeCriticalStateWitness(critical, 513, maximum, async () => {}), NativeCriticalStateWitnessError);
  const bounded = new NativeCriticalStateWitness(critical, 1, 1, async () => {});
  assert.equal(bounded.verify(body), 1);
  assert.throws(() => bounded.verify(body), NativeCriticalStateWitnessError);
});
