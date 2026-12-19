import assert from "node:assert/strict";
import test from "node:test";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { createNativeProviderModel } from "../src/mastra/native-model.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { validateNativeModelBaseUrl } from "../src/mastra/native-model-endpoint.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { generateNativeLocalResponse } from "../apps/macos/Runtime/mastra-engine.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { providerConfigSchema } from "../src/lib/provider-config.ts";

const config = { kind: "anthropic" as const, providerId: "anthropic", modelId: "fixture-model",
  baseUrl: "https://api.anthropic.com/v1", apiKey: "synthetic-key" };

function fixtureStream() {
  const chunks = [
    'data: {"id":"fixture","object":"chat.completion.chunk","created":1,"model":"fixture-model","choices":[{"index":0,"delta":{"role":"assistant"},"finish_reason":null}]}\n\n',
    'data: {"id":"fixture","object":"chat.completion.chunk","created":1,"model":"fixture-model","choices":[{"index":0,"delta":{"content":"Fixture reply"},"finish_reason":null}]}\n\n',
    'data: {"id":"fixture","object":"chat.completion.chunk","created":1,"model":"fixture-model","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}\n\n',
    'data: [DONE]\n\n',
  ];
  return new Response(chunks.join(""), { status: 200, headers: { "content-type": "text/event-stream" } });
}

test("Anthropic BYO route is pinned, requires a key, and cannot take an away route", () => {
  assert.equal(providerConfigSchema.safeParse(config).success, false);
  assert.equal(validateNativeModelBaseUrl(config.baseUrl, "anthropic"), config.baseUrl);
  for (const endpoint of ["http://api.anthropic.com/v1", "https://api.anthropic.com/v1/extra",
    "https://api.anthropic.com.evil.example/v1", "http://127.0.0.1:8000/v1"]) {
    assert.throws(() => validateNativeModelBaseUrl(endpoint, "anthropic"));
  }
  assert.throws(() => validateNativeModelBaseUrl(config.baseUrl, "anthropic", "tailscale"));
  assert.throws(() => createNativeProviderModel({ ...config, apiKey: undefined }));
  assert.throws(() => createNativeProviderModel(config, { networkRoute: { path: "tailscale" } }));
});

test("Anthropic compatibility text request uses the guarded hosted route", async () => {
  let calls = 0;
  const model = createNativeProviderModel(config, { transport: async (input, init) => {
    calls++;
    assert.equal(String(input), "https://api.anthropic.com/v1/chat/completions");
    assert.equal(init?.method, "POST");
    assert.equal(init?.redirect, "error");
    assert.equal(new Headers(init?.headers).get("authorization"), "Bearer synthetic-key");
    const body = JSON.parse(String(init?.body));
    assert.equal(body.model, "fixture-model");
    assert.equal(body.messages[0].content, "Fixture prompt");
    return new Response(JSON.stringify({ id: "fixture", object: "chat.completion", created: 1,
      model: "fixture-model", choices: [{ index: 0, message: { role: "assistant", content: "Fixture reply" }, finish_reason: "stop" }],
      usage: { prompt_tokens: 2, completion_tokens: 2, total_tokens: 4 } }),
    { status: 200, headers: { "content-type": "application/json" } });
  } });
  const response = await model.doGenerate({ prompt: [{ role: "user", content: [{ type: "text", text: "Fixture prompt" }] }],
    maxOutputTokens: 32 } as never);
  assert.equal(response.content[0]?.type, "text");
  assert.equal(calls, 1);
});

test("Anthropic compatibility streaming and tool request retain serial guard", async () => {
  let calls = 0;
  const model = createNativeProviderModel(config, { transport: async (input, init) => {
    calls++;
    assert.equal(String(input), "https://api.anthropic.com/v1/chat/completions");
    assert.equal(init?.redirect, "error");
    const body = JSON.parse(String(init?.body));
    assert.equal(body.stream, true);
    assert.equal(body.parallel_tool_calls, false);
    assert.equal(body.tools[0].function.name, "fixture_tool");
    return fixtureStream();
  } });
  const result = await model.doStream({ prompt: [{ role: "user", content: [{ type: "text", text: "Fixture prompt" }] }],
    maxOutputTokens: 32, tools: [{ type: "function", name: "fixture_tool", description: "Synthetic tool",
      inputSchema: { type: "object", properties: {}, additionalProperties: false } }] } as never);
  const reader = result.stream.getReader();
  let observedText = false;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    if (value.type === "text-delta") observedText = true;
  }
  assert(observedText);
  assert.equal(calls, 1);
});

test("Anthropic streams through the native runtime chat and context summary agents", async context => {
  const interceptedFetch = context.mock.method(globalThis, "fetch", async (input: RequestInfo | URL, init?: RequestInit) => {
    assert.equal(String(input), "https://api.anthropic.com/v1/chat/completions");
    assert.equal(init?.redirect, "error");
    assert.equal(new Headers(init?.headers).get("authorization"), "Bearer synthetic-key");
    return fixtureStream();
  });
  const request = {
    type: "generate" as const,
    requestId: "anthropic-fixture",
    prompt: "Fixture prompt",
    history: [],
    provider: config,
    timeoutMs: 5_000,
    maxOutputTokens: 128,
  };
  for (const inferenceProfile of [undefined, "context-summary"] as const) {
    const deltas: string[] = [];
    const result = await generateNativeLocalResponse({ ...request, inferenceProfile }, AbortSignal.timeout(5_000),
      async delta => { deltas.push(delta); });
    assert.equal(result.text, "Fixture reply");
    assert.equal(deltas.join(""), result.text);
  }
  assert.equal(interceptedFetch.mock.callCount(), 2);
});

test("Anthropic serial-hint rejection retries only once on the same pinned credential route", async () => {
  let calls = 0;
  const model = createNativeProviderModel(config, { transport: async (input, init) => {
    calls++;
    assert.equal(input instanceof Request ? input.url : String(input), "https://api.anthropic.com/v1/chat/completions");
    assert.equal(init?.method, "POST");
    assert.equal(init?.redirect, "error");
    assert.equal(new Headers(init?.headers).get("authorization"), "Bearer synthetic-key");
    const body = JSON.parse(String(init?.body));
    assert.equal(body.tools[0].function.name, "fixture_tool");
    if (calls === 1) {
      assert.equal(body.parallel_tool_calls, false);
      return new Response(JSON.stringify({ error: { code: "unsupported_parameter", param: "parallel_tool_calls",
        message: "parallel_tool_calls is unsupported" } }),
      { status: 400, headers: { "content-type": "application/json" } });
    }
    assert.equal(body.parallel_tool_calls, undefined);
    return new Response(JSON.stringify({ id: "fixture", object: "chat.completion", created: 1,
      model: "fixture-model", choices: [{ index: 0, message: { role: "assistant", content: "Fixture reply" }, finish_reason: "stop" }],
      usage: { prompt_tokens: 2, completion_tokens: 2, total_tokens: 4 } }),
    { status: 200, headers: { "content-type": "application/json" } });
  } });
  const response = await model.doGenerate({ prompt: [{ role: "user", content: [{ type: "text", text: "Fixture prompt" }] }],
    maxOutputTokens: 32, tools: [{ type: "function", name: "fixture_tool", description: "Synthetic tool",
      inputSchema: { type: "object", properties: {}, additionalProperties: false } }] } as never);
  assert.equal(response.content[0]?.type, "text");
  assert.equal(calls, 2);
});
