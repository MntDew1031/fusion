import assert from "node:assert/strict";
import { createServer } from "node:http";
import { test } from "node:test";
import { nativeAnthropicMessagesResponse } from "../../../../src/mastra/native-anthropic-messages";
import { createNativeProviderModel } from "../../../../src/mastra/native-model";
import { validateNativeModelBaseUrl } from "../../../../src/mastra/native-model-endpoint";
import { nativeProviderConfigSchema } from "../../../../src/mastra/native-provider-config";
import { nativeReasoningResponse } from "../../../../src/mastra/native-reasoning-response";

const endpoint = "http://127.0.0.1:31442/candidate/v1";
const first = "0cf53ecd-7002-4ef8-a37a-4a388d4c8b32";
const second = "0cf53ecd-7002-4ef8-a37a-4a388d4c8b33";
const prompt = [
  { role: "system" as const, content: "Example system message." },
  { role: "user" as const, content: [{ type: "text" as const, text: "Example prompt." }] },
];
const defaults = { maxOutputTokens: 128, prompt };

test("named adapter kinds and exact endpoints stay fenced separately from legacy", () => {
  const named = { kind: "anthropic", providerId: first, modelId: "fixture", baseUrl: endpoint,
    namedAdapter: "anthropic-compatible" };
  assert.equal(nativeProviderConfigSchema.safeParse(named).success, true);
  assert.equal(nativeProviderConfigSchema.safeParse({ ...named, kind: "custom" }).success, false);
  assert.equal(nativeProviderConfigSchema.safeParse({ ...named, providerId: "anthropic" }).success, false);
  assert.equal(validateNativeModelBaseUrl(endpoint, "anthropic", undefined, "anthropic-compatible"), endpoint);
  assert.equal(validateNativeModelBaseUrl("https://models.example.test/proxy", "custom", undefined, "openai-compatible"),
    "https://models.example.test/proxy/v1");
  for (const url of ["http://models.example.test/v1", "https://127.1/v1", "https://model.example.test/v1?credential=no",
    "https://localhost/v1/../gate", "https://unknown.ts.net/v1", "https://model.example.test/%76%31"]) {
    assert.throws(() => validateNativeModelBaseUrl(url, "custom", undefined, "openai-compatible"));
  }
  assert.throws(() => validateNativeModelBaseUrl(endpoint, "anthropic"));
  assert.equal(validateNativeModelBaseUrl("https://api.anthropic.com/v1", "anthropic"), "https://api.anthropic.com/v1");
  assert.throws(() => createNativeProviderModel({ kind: "anthropic", providerId: "anthropic", modelId: "fixture",
    baseUrl: "https://api.anthropic.com/v1" }), /requires|required/);
  assert.throws(() => createNativeProviderModel({ ...named, kind: "anthropic", namedAdapter: "anthropic-compatible" }, {
    networkRoute: { path: "home", gatewayMAC: "00:11:22:33:44:55", fallbackBaseURL: "http://100.64.1.9/v1" },
  }), /one exact endpoint/);
});

test("same endpoint and model retain their separate captured keys, including no key", async () => {
  const requests: { endpoint: string; bearer: string | null }[] = [];
  const transport: typeof fetch = async (url, init) => {
    requests.push({ endpoint: String(url), bearer: new Headers(init?.headers).get("authorization") });
    return Response.json({ id: "fixture", object: "chat.completion",
      choices: [{ index: 0, message: { role: "assistant", content: "Fixture answer." }, finish_reason: "stop" }] });
  };
  const same = { kind: "custom" as const, namedAdapter: "openai-compatible" as const, modelId: "fixture", baseUrl: endpoint };
  await createNativeProviderModel({ ...same, providerId: first, apiKey: "fixture-first-key" }, { transport }).doGenerate(defaults);
  await createNativeProviderModel({ ...same, providerId: second, apiKey: "fixture-second-key" }, { transport }).doGenerate(defaults);
  await createNativeProviderModel({ ...same, providerId: second }, { transport }).doGenerate(defaults);
  assert.deepEqual(requests, [
    { endpoint: endpoint + "/chat/completions", bearer: "Bearer fixture-first-key" },
    { endpoint: endpoint + "/chat/completions", bearer: "Bearer fixture-second-key" },
    { endpoint: endpoint + "/chat/completions", bearer: null },
  ]);
});

test("named Anthropic uses Messages with optional exact-address x-api-key", async () => {
  for (const key of [undefined, "fixture-anthropic-key"]) {
    const transport: typeof fetch = async (url, init) => {
      assert.equal(String(url), endpoint + "/messages");
      assert.equal(init?.redirect, "error");
      const headers = new Headers(init?.headers);
      assert.equal(headers.get("authorization"), null);
      assert.equal(headers.get("x-api-key"), key ?? null);
      assert.equal(headers.get("anthropic-version"), "2023-06-01");
      const body = JSON.parse(String(init?.body));
      assert.deepEqual(body, { model: "fixture", max_tokens: 128,
        system: [{ type: "text", text: "Example system message." }],
        messages: [{ role: "user", content: [{ type: "text", text: "Example prompt." }] }] });
      return Response.json({ type: "message", content: [{ type: "text", text: "Fixture answer." }],
        stop_reason: "end_turn", usage: { input_tokens: 14, output_tokens: 3 } });
    };
    const model = createNativeProviderModel({ kind: "anthropic", namedAdapter: "anthropic-compatible",
      providerId: first, modelId: "fixture", baseUrl: endpoint, ...(key ? { apiKey: key } : {}) }, { transport });
    const reply = await model.doGenerate(defaults);
    assert.deepEqual(reply.content, [{ type: "text", text: "Fixture answer." }]);
    assert.equal(reply.finishReason.unified, "stop");
    assert.equal(reply.usage.inputTokens.total, 14);
    assert.equal(reply.usage.outputTokens.total, 3);
  }
});

test("Anthropic Messages streaming keeps one-tool admission and explicit usage", async () => {
  const transport: typeof fetch = async (url, init) => {
    assert.equal(String(url), endpoint + "/messages");
    const body = JSON.parse(String(init?.body));
    assert.deepEqual(body.tool_choice, { type: "auto", disable_parallel_tool_use: true });
    assert.deepEqual(body.tools, [{ name: "fixture_tool", input_schema: { type: "object" } }]);
    assert.equal(body.stream, true);
    const events = [
      { type: "message_start", message: { usage: { input_tokens: 17 } } },
      { type: "content_block_start", index: 0, content_block: { type: "tool_use", id: "fixture-use",
        name: "fixture_tool", input: {} } },
      { type: "content_block_delta", index: 0, delta: { type: "input_json_delta", partial_json: "{\"ok\":" } },
      { type: "content_block_delta", index: 0, delta: { type: "input_json_delta", partial_json: "true}" } },
      { type: "content_block_stop", index: 0 },
      { type: "message_delta", delta: { stop_reason: "tool_use" }, usage: { output_tokens: 4 } },
      { type: "message_stop" },
    ];
    return new Response(events.map(event => "event: " + event.type + "\ndata: " + JSON.stringify(event) + "\n\n").join(""),
      { headers: { "content-type": "text/event-stream" } });
  };
  const model = createNativeProviderModel({ kind: "anthropic", namedAdapter: "anthropic-compatible",
    providerId: first, modelId: "fixture", baseUrl: endpoint }, { transport });
  const { stream } = await model.doStream({ ...defaults, toolChoice: { type: "auto" },
    tools: [{ type: "function", name: "fixture_tool", inputSchema: { type: "object" } }] });
  const events = await Array.fromAsync(stream);
  assert.deepEqual(events.filter(event => event.type === "tool-call"),
    [{ type: "tool-call", toolCallId: "fixture-use", toolName: "fixture_tool", input: '{"ok":true}' }]);
  const terminal = events.find(event => event.type === "finish");
  assert.equal(terminal?.finishReason.unified, "tool-calls");
  assert.equal(terminal?.usage.inputTokens.total, 17);
  assert.equal(terminal?.usage.outputTokens.total, 4);
});

test("named Messages does not follow a redirect or repeat the captured key", async () => {
  let contacts = 0;
  const transport: typeof fetch = async (url, init) => {
    contacts++;
    assert.equal(String(url), endpoint + "/messages");
    assert.equal(init?.redirect, "error");
    return new Response("fixture-key-echo", { status: 307, headers: { location: "http://127.0.0.1:31443/v1/messages" } });
  };
  const model = createNativeProviderModel({ kind: "anthropic", namedAdapter: "anthropic-compatible",
    providerId: first, modelId: "fixture", baseUrl: endpoint, apiKey: "fixture-key-echo" }, { transport });
  await assert.rejects(model.doGenerate(defaults), (error: unknown) => error instanceof Error &&
    !error.message.includes("fixture-key-echo"));
  assert.equal(contacts, 1);
});

test("named Messages uses the existing private socket policy on literal loopback", async t => {
  const requests: { path: string | undefined; bearer: string | undefined; key: string | string[] | undefined }[] = [];
  const server = createServer(async (request, response) => {
    requests.push({ path: request.url, bearer: request.headers.authorization, key: request.headers["x-api-key"] });
    const body: Buffer[] = [];
    for await (const chunk of request) body.push(Buffer.from(chunk));
    const content = JSON.parse(Buffer.concat(body).toString());
    assert.equal(content.model, "fixture");
    response.writeHead(200, { "content-type": "application/json" });
    response.end(JSON.stringify({ type: "message", content: [{ type: "text", text: "Loopback fixture." }],
      stop_reason: "end_turn" }));
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  t.after(async () => {
    server.closeAllConnections();
    await new Promise<void>(resolve => server.close(() => resolve()));
  });
  const address = server.address();
  assert(address && typeof address === "object");
  const model = createNativeProviderModel({ kind: "anthropic", namedAdapter: "anthropic-compatible", providerId: first,
    modelId: "fixture", apiKey: "fixture-loopback-key", baseUrl: "http://127.0.0.1:" + address.port + "/v1" });
  const reply = await model.doGenerate(defaults);
  assert.deepEqual(reply.content, [{ type: "text", text: "Loopback fixture." }]);
  assert.deepEqual(requests, [{ path: "/v1/messages", bearer: undefined, key: "fixture-loopback-key" }]);
});

test("an Anthropic stream that closes before its terminal cannot report delivery", async () => {
  const source = [
    { type: "message_start", message: {} },
    { type: "content_block_start", content_block: { type: "text", text: "Partial text." } },
  ].map(event => "data: " + JSON.stringify(event) + "\n\n").join("");
  const reply = await nativeAnthropicMessagesResponse(
    new Response(source, { headers: { "content-type": "text/event-stream" } }), true);
  await assert.rejects(reply.text(), { message: "The Anthropic-compatible endpoint returned or required an unsupported message." });
});

test("named HTTP and stream refusals exclude provider-echoed credentials", async () => {
  const key = "fixture-echoed-key";
  const model = createNativeProviderModel({ kind: "custom", namedAdapter: "openai-compatible",
    providerId: first, modelId: "fixture", baseUrl: endpoint, apiKey: key }, {
    transport: async () => Response.json({ error: { message: key } }, { status: 401 }),
  });
  await assert.rejects(model.doGenerate(defaults), (error: unknown) => error instanceof Error &&
    error.message === "The selected model server rejected the request." && !JSON.stringify(error).includes(key));
  const error = { error: { message: key } };
  const raw = new Response("data: " + JSON.stringify(error) + "\n\n", { headers: { "content-type": "text/event-stream" } });
  const redacted = await nativeReasoningResponse(raw, true, true).text();
  assert(!redacted.includes(key));
  assert.match(redacted, /interrupted its response/);
});
