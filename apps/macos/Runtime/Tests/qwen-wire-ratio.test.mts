import assert from "node:assert/strict";
import { createServer } from "node:http";
import { test } from "node:test";
import { generateText } from "ai";
import { accountSerializedProviderBody, nativeWireEstimateRatio } from "../../../../src/mastra/native-context-budget";
import { NativeContextCoordinator } from "../../../../src/mastra/native-context-coordinator";
import { NativeContextError } from "../../../../src/mastra/native-context-cycles";
import { createNativeContextSummarizer } from "../../../../src/mastra/native-context-summary";
import { NativeTurnOutputBudget } from "../../../../src/mastra/native-turn-output-budget";
import { createNativeProviderModel } from "../../../../src/mastra/native-model";
import { generateNativeLocalResponse } from "../mastra-engine";
import type { GenerateRequest } from "../protocol";

const smallPolicy = { version: 1 as const, capacityTokens: 1_000,
  capacityProvenance: "manual" as const, outputReserveTokens: 64,
  accountingPolicy: "estimated-openai-compatible-body-v1" as const };
const largePolicy = { ...smallPolicy, capacityTokens: 131_072, outputReserveTokens: 8_192 };
const summaryPolicy = { ...smallPolicy, capacityTokens: 4_096, outputReserveTokens: 512 };

test("recognized LiteLLM Qwen aliases use full serialized UTF-8 /3 while ordinary /4 and ceil boundaries remain", () => {
  for (const modelId of ["example-legacy-qwen3.8:27b", "workbench/Fixture-Qwen3.8-27B", "qwen3.8:27b",
    "example-legacy-qwen4:35b", "example_Qwen4:35b", "qwen4"]) {
    assert.equal(nativeWireEstimateRatio({ kind: "litellm", modelId }), 3, modelId);
  }
  for (const provider of [
    { kind: "custom", modelId: "example-legacy-qwen3.8:27b" },
    { kind: "litellm", modelId: "local-gemma" },
    { kind: "litellm", modelId: "opaqueqwen4" },
    { kind: "litellm", modelId: "qwen3.80:27b" },
    { kind: "litellm", modelId: "qwen4:35b-copy" },
    { kind: "ollama", modelId: "example-legacy-qwen3.8:27b" },
  ]) assert.equal(nativeWireEstimateRatio(provider), 4);
  const body = JSON.stringify({ model: "synthetic", max_tokens: 64,
    messages: [{ role: "system", content: "System" }, { role: "user", content: "ok" }],
    tools: [{ type: "function", function: { name: "readFile", description: "z".repeat(2_800) } }] });
  const bytes = Buffer.byteLength(body, "utf8");
  assert.equal(accountSerializedProviderBody(body, smallPolicy).isAdmitted, true);
  const strict = accountSerializedProviderBody(body, smallPolicy, 3);
  assert.equal(strict.estimatedInputTokens, Math.ceil(bytes / 3));
  assert.equal(strict.isAdmitted, false, "full tool schema and instructions must count before fetch");
  assert.match(strict.estimateExplanation, /\/ 3/);

  const remainders = new Set<number>();
  for (const content of ["é".repeat(3), "😀".repeat(2), "\\\"".repeat(5),
    ...Array.from({ length: 5 }, (_, i) => "x".repeat(i))]) {
    const raw = JSON.stringify({ model: "synthetic", max_tokens: 64,
      messages: [{ role: "user", content }] });
    remainders.add(Buffer.byteLength(raw, "utf8") % 3);
    assert.equal(accountSerializedProviderBody(raw, smallPolicy, 3).estimatedInputTokens,
      Math.ceil(Buffer.byteLength(raw, "utf8") / 3));
  }
  assert.deepEqual([...remainders].sort(), [0, 1, 2]);
});

test("final output-clamped dispatch still rejects a /4-only body and does not spend its lease", () => {
  const body = JSON.stringify({ model: "synthetic", max_tokens: 256,
    messages: [{ role: "user", content: "x".repeat(2_800) }] });
  const budget = new NativeTurnOutputBudget(64);
  assert.throws(() => budget.invocation().dispatch(body, smallPolicy, 3),
    error => error instanceof NativeContextError && error.code === "context-exceeded");
  assert.equal(JSON.parse(budget.invocation().dispatch(JSON.stringify({ model: "synthetic", max_tokens: 64,
    messages: [{ role: "user", content: "ok" }] }), smallPolicy, 3)).max_tokens, 64);
});

test("context policy without a turn lease still checks the final prepared body", async t => {
  let posts = 0;
  const server = createServer((incoming, response) => {
    incoming.resume(); incoming.on("end", () => {
      posts += 1;
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify({ id: "fixture", object: "chat.completion", created: 1,
        model: "fixture", choices: [{ index: 0, message: { role: "assistant", content: "ok" }, finish_reason: "stop" }] }));
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  t.after(() => new Promise<void>((resolve, reject) => server.close(error => error ? reject(error) : resolve())));
  const address = server.address(); assert(address && typeof address === "object");
  const model = createNativeProviderModel({ kind: "litellm", providerId: "litellm", modelId: "example-legacy-qwen3.8:27b",
    baseUrl: `http://127.0.0.1:${address.port}/v1` }, {
    contextPolicy: smallPolicy,
    prepareMessages: async () => [{ role: "user", content: "x".repeat(2_800) }],
  });
  await assert.rejects(generateText({ model, prompt: "short", maxOutputTokens: 64, maxRetries: 0 }),
    error => error instanceof NativeContextError && error.code === "context-exceeded");
  assert.equal(posts, 0);
});

test("Qwen coordinator fragments summaries under /3 while preserving protected latest receipt", async () => {
  const group = (id: string) => [{ role: "assistant", content: "read " + id,
    tool_calls: [{ id, type: "function", function: { name: "readFile", arguments: `{"path":"${id}.txt"}` } }] },
  { role: "tool", tool_call_id: id, content: JSON.stringify({ success: true, output: id.repeat(5_000) }) }];
  const originals = [{ role: "system", content: "system" }, { role: "user", content: "inspect" },
    ...group("a"), ...group("b"), ...group("c")];
  const body = JSON.stringify({ model: "synthetic", max_tokens: 512, messages: originals });
  async function run(ratio: 3 | 4) {
    const inputs: string[] = [];
    const coordinator = new NativeContextCoordinator({ policy: summaryPolicy,
      signal: new AbortController().signal, bytesPerTokenEstimate: ratio,
      summarize: async input => { inputs.push(input); return { text: "First two reads summarized.", finishReason: "stop" }; } });
    try {
      const projected = await coordinator.prepare(body, undefined);
      assert.deepEqual(projected.slice(-2), originals.slice(-2));
      assert.equal(coordinator.coverage?.cycleCount, 2);
      assert(accountSerializedProviderBody(JSON.stringify({ ...JSON.parse(body), messages: projected }), summaryPolicy, ratio).isAdmitted);
      return { inputs, charges: coordinator.charges };
    } finally { await coordinator.close(); }
  }
  const ordinary = await run(4);
  const strict = await run(3);
  assert(strict.inputs.length > ordinary.inputs.length, "fragment byte budget must scale with selected ratio");
  assert(strict.charges.every(charge => charge.reservedInputTokens === summaryPolicy.capacityTokens));
});

test("exact Qwen full-body admission refuses a near request before POST; other model retains /4", async t => {
  let posts = 0;
  const server = createServer((incoming, response) => {
    incoming.resume(); incoming.on("end", () => {
      posts += 1;
      response.writeHead(200, { "content-type": "text/event-stream" });
      response.write(`data: ${JSON.stringify({ id: "fixture", object: "chat.completion.chunk", created: 1,
        model: "fixture", choices: [{ index: 0, delta: { role: "assistant", content: "ok" }, finish_reason: null }] })}\n\n`);
      response.write(`data: ${JSON.stringify({ id: "fixture", object: "chat.completion.chunk", created: 1,
        model: "fixture", choices: [{ index: 0, delta: {}, finish_reason: "stop" }] })}\n\n`);
      response.end("data: [DONE]\n\n");
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  t.after(() => new Promise<void>((resolve, reject) => server.close(error => error ? reject(error) : resolve())));
  const address = server.address(); assert(address && typeof address === "object");
  const base: GenerateRequest = { type: "generate", requestId: "near_full_body",
    prompt: "a".repeat(362_396), history: [],
    provider: { kind: "litellm", providerId: "litellm", modelId: "example-legacy-qwen3.8:27b",
      baseUrl: `http://127.0.0.1:${address.port}/v1` },
    timeoutMs: 5_000, maxOutputTokens: 8_192, maxTurnOutputTokens: 32_768, contextPolicy: largePolicy };
  let settled = 0;
  await assert.rejects(generateNativeLocalResponse(base, AbortSignal.timeout(5_000), async () => {},
    undefined, undefined, undefined, async () => { settled += 1; }),
  error => error instanceof Error && (error as { code?: string }).code === "provider-newest-input-too-large");
  assert.equal(posts, 0);
  assert.equal(settled, 1);
  const ordinary = await generateNativeLocalResponse({ ...base, requestId: "near_other_model",
    provider: { ...base.provider, modelId: "other-model" } }, AbortSignal.timeout(5_000), async () => {});
  assert.equal(ordinary.text, "ok");
  assert.equal(posts, 1);
  const custom = await generateNativeLocalResponse({ ...base, requestId: "near_custom_kind",
    provider: { ...base.provider, kind: "custom" } }, AbortSignal.timeout(5_000), async () => {});
  assert.equal(custom.text, "ok");
  assert.equal(posts, 2);
});

test("internal Qwen summary preparation applies the same /3 limit before fetch", async t => {
  let posts = 0;
  const server = createServer((incoming, response) => {
    incoming.resume(); incoming.on("end", () => {
      posts += 1;
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify({ id: "summary", object: "chat.completion", created: 1,
        model: "fixture", choices: [{ index: 0, message: { role: "assistant", content: "ok" }, finish_reason: "stop" }] }));
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  t.after(() => new Promise<void>((resolve, reject) => server.close(error => error ? reject(error) : resolve())));
  const address = server.address(); assert(address && typeof address === "object");
  const config = { kind: "litellm" as const, providerId: "litellm", modelId: "example-legacy-qwen3.8:27b",
    baseUrl: `http://127.0.0.1:${address.port}/v1` };
  const input = "z".repeat(8_000);
  await assert.rejects(createNativeContextSummarizer(config, summaryPolicy)(input,
    AbortSignal.timeout(5_000), () => {}),
  error => error instanceof NativeContextError && error.code === "context-exceeded");
  assert.equal(posts, 0);
});
