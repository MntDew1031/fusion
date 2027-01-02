import { omitOllamaStatusRoute } from "./support/ollama-status-fixture.ts";
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { test } from "node:test";
import { generateNativeLocalResponse } from "../mastra-engine";
import type { GenerateRequest } from "../protocol";
import { createNativeContextSummarizer, nativeContextSummaryModelProfile,
  qwenChatReasoningProviderOptions } from "../../../../src/mastra/native-context-summary";
import { NativeContextCoordinator, contextSummaryPolicy } from "../../../../src/mastra/native-context-coordinator";
import { accountSerializedProviderBody, type ContextBudgetPolicy } from "../../../../src/mastra/native-context-budget";

const modelId = "example-legacy-qwen4:35b";
const memory = "The synthetic manifest has 24 cartons. Keep the unresolved inspection outcome uncertain.";
const policy: ContextBudgetPolicy = { version: 1, capacityTokens: 8192, capacityProvenance: "manual",
  outputReserveTokens: 2048, accountingPolicy: "estimated-openai-compatible-body-v1" };

test("Qwen4 archive summary disables hidden thinking while the ordinary conversation keeps it", async t => {
  const bodies: Record<string, any>[] = [];
  let summary = true;
  const server = createServer(async (request, response) => {
    const pieces: Buffer[] = [];
    for await (const piece of request) pieces.push(piece);
    const body = JSON.parse(Buffer.concat(pieces).toString("utf8")); bodies.push(body);
    const thinking = body.chat_template_kwargs?.enable_thinking !== false;
    // Reproduce the reported failure: hidden reasoning spends the entire output
    // allowance and never produces memory text. No live provider is contacted.
    const frames = summary && thinking
      ? [[{ reasoning_content: "Synthetic hidden deliberation." }, null], [{}, "length"]]
      : [[{ ...(thinking ? { reasoning_content: "Synthetic ordinary thinking." } : {}),
        content: summary ? memory : "Continue with the manifest." }, null], [{}, "stop"]];
    response.writeHead(200, { "content-type": "text/event-stream" });
    for (const [delta, finish_reason] of frames) response.write(`data: ${JSON.stringify({
      id: "summary-fixture", object: "chat.completion.chunk", created: 1, model: modelId,
      choices: [{ index: 0, delta, finish_reason }],
    })}\n\n`);
    response.end("data: [DONE]\n\n");
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  t.after(() => new Promise<void>(resolve => { server.closeAllConnections(); server.close(() => resolve()); }));
  const address = server.address(); assert(address && typeof address === "object");
  const provider = { kind: "litellm" as const, providerId: "local.litellm", modelId,
    baseUrl: `http://127.0.0.1:${address.port}/v1` };
  const request: GenerateRequest = { type: "generate", requestId: "archive-summary", prompt: "Summarize the manifest.",
    history: [{ role: "user", content: "There are 24 cartons; inspection outcome is unknown." }],
    provider, inferenceProfile: "context-summary", maxOutputTokens: 4096, timeoutMs: 5000 };
  const result = await generateNativeLocalResponse(request, AbortSignal.timeout(5000), async () => {});
  assert.equal(bodies[0].model, modelId);
  assert.deepEqual(bodies[0].chat_template_kwargs, { enable_thinking: false });
  assert.equal(bodies[0].reasoning_format, "deepseek");
  assert.equal(bodies[0].max_tokens, 1536);
  assert.equal(bodies[0].tools, undefined);
  assert.equal(result.text, memory); assert.equal(result.finishReason, "stop");
  summary = false;
  const deltas: { text: string; kind?: string }[] = [];
  const ordinary = await generateNativeLocalResponse({ ...request, requestId: "ordinary-conversation",
    inferenceProfile: undefined }, AbortSignal.timeout(5000), async (text, kind) => { deltas.push({ text, kind }); });
  assert.equal(bodies.length, 2, "Neither summary nor primary is retried");
  assert.equal(bodies[1].model, modelId);
  assert.equal(bodies[1].chat_template_kwargs, undefined);
  assert.equal(Object.hasOwn(bodies[1], "max_tokens"), false);
  assert.equal(ordinary.text, "Continue with the manifest.");
  assert.equal(deltas.filter(value => value.kind === "reasoning").map(value => value.text).join(""),
    "Synthetic ordinary thinking.");
});

test("Qwen reasoning profiles follow the LiteLLM family and leave the ID intact", () => {
  const provider = { kind: "litellm" as const, providerId: "local.litellm",
    baseUrl: "http://127.0.0.1:8080/v1" };
  for (const modelId of ["example-legacy-qwen3.8:27b", "workbench/Fixture-Qwen3.8-27B", "qwen3.8:27b"]) {
    assert.deepEqual(qwenChatReasoningProviderOptions({ ...provider, modelId }),
      { local: { reasoning_format: "deepseek" } });
    assert.deepEqual(qwenChatReasoningProviderOptions({ ...provider, modelId }, true),
      { local: { reasoning_format: "deepseek", chat_template_kwargs: { enable_thinking: false } } });
  }
  for (const modelId of ["example-legacy-qwen4:35b", "example_Qwen4:35b", "qwen4"]) {
    assert.equal(qwenChatReasoningProviderOptions({ ...provider, modelId }), undefined);
    assert.deepEqual(qwenChatReasoningProviderOptions({ ...provider, modelId }, true),
      { local: { reasoning_format: "deepseek", chat_template_kwargs: { enable_thinking: false } } });
  }
  assert.equal(qwenChatReasoningProviderOptions({ ...provider, modelId: "local-gemma" }, true), undefined);
  assert.equal(qwenChatReasoningProviderOptions({ ...provider, kind: "custom", modelId: "qwen4" }, true), undefined);
});

test("real bounded context chunking uses Qwen4 tool-free summaries with thinking disabled", async t => {
  const modelId = "example_Qwen4:35b";
  const bodies: Record<string, any>[] = [];
  const server = createServer(async (request, response) => {
    const pieces: Buffer[] = [];
    for await (const piece of request) pieces.push(piece);
    const raw = Buffer.concat(pieces).toString("utf8"), body = JSON.parse(raw); bodies.push(body);
    assert(accountSerializedProviderBody(raw, contextSummaryPolicy(policy), 3).isAdmitted);
    const thinking = body.chat_template_kwargs?.enable_thinking !== false;
    response.writeHead(200, { "content-type": "application/json" });
    response.end(JSON.stringify({ id: "chunk-summary", object: "chat.completion", created: 1, model: modelId,
      choices: [{ index: 0, message: { role: "assistant", content: thinking ? "" : memory,
        ...(thinking ? { reasoning_content: "Synthetic hidden deliberation." } : {}) },
        finish_reason: thinking ? "length" : "stop" }],
      usage: { prompt_tokens: 100, completion_tokens: 30, total_tokens: 130 } }));
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  t.after(() => new Promise<void>(resolve => { server.closeAllConnections(); server.close(() => resolve()); }));
  const address = server.address(); assert(address && typeof address === "object");
  const provider = { kind: "litellm" as const, providerId: "local.litellm", modelId,
    baseUrl: `http://127.0.0.1:${address.port}/v1` };
  const signal = AbortSignal.timeout(10000);
  const coordinator = new NativeContextCoordinator({ policy, signal, bytesPerTokenEstimate: 3,
    summarize: createNativeContextSummarizer(provider, policy) });
  try {
    const cycles = Array.from({ length: 3 }, (_, index) => [
      { role: "assistant", content: "Inspect the synthetic manifest.", tool_calls: [{ id: `call-${index}`,
        type: "function", function: { name: "readFile", arguments: JSON.stringify({ path: `manifest-${index}` }) } }] },
      { role: "tool", tool_call_id: `call-${index}`, content: "Synthetic manifest observation. ".repeat(index < 2 ? 1000 : 2) },
    ]).flat();
    const original = [{ role: "system", content: "Use recorded evidence." }, { role: "user", content: "Review the manifest." }, ...cycles];
    const projected = await coordinator.prepare(JSON.stringify({ model: modelId, max_tokens: policy.outputReserveTokens,
      messages: original }), signal);
    assert(bodies.length > 1, "Oversized earlier observations use the real scalar chunking path");
    assert.equal(coordinator.coverage?.cycleCount, 2);
    assert.deepEqual(projected.slice(-2), original.slice(-2), "The newest raw tool cycle is preserved");
    for (const body of bodies) {
      assert.equal(body.model, modelId);
      assert.deepEqual(body.chat_template_kwargs, { enable_thinking: false });
      assert.equal(body.max_tokens, contextSummaryPolicy(policy).outputReserveTokens);
      assert.equal(body.tools, undefined);
      assert.equal(body.stream, undefined);
    }
  } finally { await coordinator.close(); }
});

test("summary reasoning policy preserves ordinary and hosted options", () => {
  const provider = { kind: "litellm" as const, providerId: "local.litellm", modelId,
    baseUrl: "http://127.0.0.1:1/v1" };
  assert.equal(qwenChatReasoningProviderOptions(provider), undefined);
  assert.deepEqual(nativeContextSummaryModelProfile(provider, 300).providerOptions,
    { local: { reasoning_format: "deepseek", chat_template_kwargs: { enable_thinking: false } } });
  assert.equal(nativeContextSummaryModelProfile(provider, 300).modelSettings.maxOutputTokens, 300);
  for (const other of [{ ...provider, kind: "openai" as const }, { ...provider, kind: "openrouter" as const }]) {
    assert.equal(nativeContextSummaryModelProfile(other, 4096).providerOptions, undefined);
    assert.equal(nativeContextSummaryModelProfile(other, 4096).modelSettings.maxOutputTokens, 4096);
  }
  assert.deepEqual(qwenChatReasoningProviderOptions({ ...provider, modelId: "example-legacy-qwen3.8:27b" }),
    { local: { reasoning_format: "deepseek" } });
});

for (const kind of ["llamacpp", "ollama", "litellm", "custom"] as const) {
  test(`${kind} aliases use summary-only reasoning control in archived and nested compaction`, async t => {
    const bodies: Record<string, any>[] = [];
    let ordinary = false;
    const server = createServer(async (request, response) => {
      if (omitOllamaStatusRoute(request, response)) return;
      const pieces: Buffer[] = [];
      for await (const piece of request) pieces.push(piece);
      const body = JSON.parse(Buffer.concat(pieces).toString("utf8")); bodies.push(body);
      const thinking = kind === "llamacpp" ? body.chat_template_kwargs?.enable_thinking !== false
        : body.reasoning_effort !== "none";
      const content = ordinary ? "Ordinary answer." : thinking ? "" : memory;
      const reasoning = thinking ? "Synthetic route reasoning." : undefined;
      const finish = ordinary || !thinking ? "stop" : "length";
      if (body.stream === true) {
        response.writeHead(200, { "content-type": "text/event-stream" });
        for (const [delta, finish_reason] of [[{ content, reasoning_content: reasoning }, null], [{}, finish]]) {
          response.write(`data: ${JSON.stringify({ id: "route-summary", object: "chat.completion.chunk", created: 1,
            model: "synthetic-local-alias", choices: [{ index: 0, delta, finish_reason }] })}\n\n`);
        }
        response.end("data: [DONE]\n\n");
      } else {
        response.writeHead(200, { "content-type": "application/json" });
        response.end(JSON.stringify({ id: "route-summary", object: "chat.completion", created: 1,
          model: "synthetic-local-alias", choices: [{ index: 0, message: { role: "assistant", content,
            reasoning_content: reasoning }, finish_reason: finish }],
          usage: { prompt_tokens: 40, completion_tokens: 20, total_tokens: 60 } }));
      }
    });
    await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
    t.after(() => new Promise<void>(resolve => { server.closeAllConnections(); server.close(() => resolve()); }));
    const address = server.address(); assert(address && typeof address === "object");
    const provider = { kind, providerId: `local.${kind}`, modelId: "synthetic-local-alias",
      baseUrl: `http://127.0.0.1:${address.port}/v1` };
    const request: GenerateRequest = { type: "generate", requestId: "route-summary", prompt: "Summarize the synthetic record.",
      history: [], provider, inferenceProfile: "context-summary", maxOutputTokens: 4096, timeoutMs: 5000 };
    const archive = await generateNativeLocalResponse(request, AbortSignal.timeout(5000), async () => {});
    assert.equal(archive.text, memory); assert.equal(archive.finishReason, "stop");
    const nested = await createNativeContextSummarizer(provider, policy)("Synthetic observations", AbortSignal.timeout(5000), () => {});
    assert.equal(nested.text, memory); assert.equal(nested.finishReason, "stop");
    assert.equal(bodies[0].max_tokens, 1536);
    assert.equal(bodies[1].max_tokens, contextSummaryPolicy(policy).outputReserveTokens);
    for (const body of bodies) {
      assert.equal(body.tools, undefined);
      if (kind === "llamacpp") assert.deepEqual(body.chat_template_kwargs, { enable_thinking: false });
      else assert.equal(body.reasoning_effort, "none");
    }
    ordinary = true;
    let ordinaryReasoning = "";
    const answer = await generateNativeLocalResponse({ ...request, inferenceProfile: undefined, requestId: "ordinary-route" },
      AbortSignal.timeout(5000), async (text, channel) => { if (channel === "reasoning") ordinaryReasoning += text; });
    assert.equal(answer.text, "Ordinary answer.");
    assert.equal(ordinaryReasoning, "Synthetic route reasoning.");
    assert.equal(bodies.length, 3, "Every summary chunk and primary has exactly one HTTP request");
    assert.equal(Object.hasOwn(bodies[2], "max_tokens"), false);
    assert.equal(bodies[2].chat_template_kwargs, undefined);
    assert.equal(bodies[2].reasoning_effort, undefined);
  });
}

test("a custom route that ignores summary reasoning controls fails once without publishing false memory", async t => {
  const bodies: Record<string, any>[] = [];
  const server = createServer(async (request, response) => {
    const pieces: Buffer[] = [];
    for await (const piece of request) pieces.push(piece);
    bodies.push(JSON.parse(Buffer.concat(pieces).toString("utf8")));
    response.writeHead(200, { "content-type": "text/event-stream" });
    for (const [delta, finish_reason] of [[{ reasoning_content: "Synthetic mandatory reasoning." }, null], [{}, "length"]]) {
      response.write(`data: ${JSON.stringify({ id: "unsupported-summary", object: "chat.completion.chunk", created: 1,
        model: "unknown-model", choices: [{ index: 0, delta, finish_reason }] })}\n\n`);
    }
    response.end("data: [DONE]\n\n");
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  t.after(() => new Promise<void>(resolve => { server.closeAllConnections(); server.close(() => resolve()); }));
  const address = server.address(); assert(address && typeof address === "object");
  const request: GenerateRequest = { type: "generate", requestId: "unsupported-summary", prompt: "Summarize the synthetic record.",
    history: [], provider: { kind: "custom", providerId: "custom", modelId: "unknown-model", baseUrl: `http://127.0.0.1:${address.port}/v1` },
    inferenceProfile: "context-summary", maxOutputTokens: 4096, timeoutMs: 5000 };
  await assert.rejects(generateNativeLocalResponse(request, AbortSignal.timeout(5000), async () => {}),
    (error: unknown) => error instanceof Error && "code" in error && error.code === "provider-output-incomplete");
  assert.equal(bodies.length, 1, "A response with accepted inference is never blindly replayed");
  assert.equal(bodies[0].max_tokens, 1536);
  assert.equal(bodies[0].reasoning_effort, "none");
  assert.equal(bodies[0].chat_template_kwargs, undefined);
});
