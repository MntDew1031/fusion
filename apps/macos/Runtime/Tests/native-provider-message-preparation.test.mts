import assert from "node:assert/strict";
import { createServer, type IncomingMessage, type ServerResponse, type Server } from "node:http";
import { test, type TestContext } from "node:test";

import { RequestContext } from "@mastra/core/request-context";

import {
  createNativeProviderModel,
  nativeProviderModel,
  type NativeProviderMessagePreparation,
} from "../../../../src/mastra/native-model";
import type { ProviderConfig } from "../../../../src/lib/provider-config";

// Exercise the installed adapter and actual serialized requests, including tools.
type LanguageModelV3CallOptions = Parameters<ReturnType<typeof createNativeProviderModel>["doGenerate"]>[0];
type LanguageModelV3FunctionTool = Extract<NonNullable<LanguageModelV3CallOptions["tools"]>[number], { type: "function" }>;

function isRecord(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

const EIGHT_MIB = 8 * 1024 * 1024; // 8,388,608 bytes

interface RecordedRequest {
  url: string;
  method: string;
  headers: Record<string, string | string[] | undefined>;
  rawBody: string;
  jsonBody: Record<string, unknown>;
}

interface MockServer {
  server: Server;
  port: number;
  baseUrl: string;
  recordedRequests: RecordedRequest[];
  setResponseHandler: (fn: (req: IncomingMessage, res: ServerResponse, body: string) => void) => void;
  close: () => Promise<void>;
}

async function startMockServer(context?: TestContext): Promise<MockServer> {
  const recordedRequests: RecordedRequest[] = [];
  let customHandler: ((req: IncomingMessage, res: ServerResponse, body: string) => void) | undefined;

  const server = createServer((req, res) => {
    let body = "";
    req.setEncoding("utf8");
    req.on("data", (chunk) => { body += chunk; });
    req.on("end", () => {
      let jsonBody: Record<string, unknown> = {};
      try { jsonBody = JSON.parse(body); } catch { /* non-JSON or malformed */ }
      recordedRequests.push({
        url: req.url ?? "",
        method: req.method ?? "",
        headers: req.headers,
        rawBody: body,
        jsonBody,
      });

      if (customHandler) {
        customHandler(req, res, body);
        return;
      }

      // Default conformant OpenAI-compatible response
      if (jsonBody.stream) {
        res.writeHead(200, { "content-type": "text/event-stream" });
        res.write(`data: ${JSON.stringify({
          id: "mock-stream",
          object: "chat.completion.chunk",
          created: Date.now(),
          model: "synthetic-model:v1",
          choices: [{ index: 0, delta: { content: "Mock stream chunk" }, finish_reason: null }],
        })}\n\n`);
        res.write(`data: ${JSON.stringify({
          id: "mock-stream",
          object: "chat.completion.chunk",
          created: Date.now(),
          model: "synthetic-model:v1",
          choices: [{ index: 0, delta: {}, finish_reason: "stop" }],
        })}\n\n`);
        res.end("data: [DONE]\n\n");
      } else {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({
          id: "mock-gen",
          object: "chat.completion",
          created: Date.now(),
          model: "synthetic-model:v1",
          choices: [{
            index: 0,
            message: { role: "assistant", content: "Mock completion response" },
            finish_reason: "stop",
          }],
          usage: { prompt_tokens: 10, completion_tokens: 5, total_tokens: 15 },
        }));
      }
    });
  });

  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const address = server.address();
  assert(address && typeof address === "object");
  const port = address.port;
  const baseUrl = `http://127.0.0.1:${port}/v1`;

  const close = async () => {
    server.closeAllConnections();
    await new Promise<void>((resolve) => server.close(() => resolve()));
  };

  if (context) {
    context.after(close);
  }

  return {
    server,
    port,
    baseUrl,
    recordedRequests,
    setResponseHandler: (fn) => { customHandler = fn; },
    close,
  };
}

function makeConfig(baseUrl: string): ProviderConfig {
  return {
    kind: "litellm",
    providerId: "test-litellm",
    modelId: "synthetic-model:v1",
    baseUrl,
  };
}

// -----------------------------------------------------------------------------
// 1. Substantive Baseline Assertions (LanguageModelV3 Types, No Callback)
// -----------------------------------------------------------------------------
test("1.1 Baseline doGenerate: no callback preserves selected serialized request fields and verifies specificationVersion=v3", async (context) => {
  const mock = await startMockServer(context);
  const model = createNativeProviderModel(makeConfig(mock.baseUrl));

  // Verify actual installed specificationVersion === "v3"
  assert.equal(model.specificationVersion, "v3", "Model specificationVersion must be 'v3'");

  const callOptions: LanguageModelV3CallOptions = {
    prompt: [{ role: "user", content: [{ type: "text", text: "Baseline prompt text" }] }],
    maxOutputTokens: 1024,
    temperature: 0.5,
  };

  const result = await model.doGenerate(callOptions);

  assert.equal(result.finishReason.raw, "stop");
  assert(Array.isArray(result.content) && result.content.length > 0);
  assert(result.content[0].type === "text");
  assert.equal(result.content[0].text, "Mock completion response");

  assert.equal(mock.recordedRequests.length, 1);
  const req = mock.recordedRequests[0];
  assert.equal(req.method, "POST");
  assert.equal(req.url, "/v1/chat/completions");
  assert.equal(req.jsonBody.model, "synthetic-model:v1");
  assert.equal(req.jsonBody.max_tokens, 1024);
  assert.equal(req.jsonBody.temperature, 0.5);
  assert.deepEqual(req.jsonBody.messages, [{ role: "user", content: "Baseline prompt text" }]);
  assert.equal(req.jsonBody.tools, undefined);
  assert.equal(req.jsonBody.stream, undefined);
});

test("1.2 Baseline doStream: no callback preserves selected serialized request fields including stream: true", async (context) => {
  const mock = await startMockServer(context);
  const model = createNativeProviderModel(makeConfig(mock.baseUrl));
  assert.equal(model.specificationVersion, "v3");

  const callOptions: LanguageModelV3CallOptions = {
    prompt: [{ role: "user", content: [{ type: "text", text: "Stream baseline prompt" }] }],
    maxOutputTokens: 512,
  };

  const streamResult = await model.doStream(callOptions);

  const reader = streamResult.stream.getReader();
  const parts: unknown[] = [];
  while (true) {
    const { done, value } = await reader.read();
    if (done) break;
    parts.push(value);
  }
  assert(parts.length > 0);

  assert.equal(mock.recordedRequests.length, 1);
  const req = mock.recordedRequests[0];
  assert.equal(req.jsonBody.stream, true);
  assert.equal(req.jsonBody.max_tokens, 512);
  assert.deepEqual(req.jsonBody.messages, [{ role: "user", content: "Stream baseline prompt" }]);
});

test("1.3 Baseline with tools: LanguageModelV3 inputSchema survives wire serialization and parallel_tool_calls: false is applied", async (context) => {
  const mock = await startMockServer(context);
  const model = createNativeProviderModel(makeConfig(mock.baseUrl));

  const tool: LanguageModelV3FunctionTool = {
    type: "function",
    name: "query_database",
    description: "Queries the primary datastore by key",
    inputSchema: {
      type: "object",
      properties: {
        query: { type: "string" },
        pageSize: { type: "integer" },
      },
      required: ["query"],
    },
  };

  const callOptions: LanguageModelV3CallOptions = {
    prompt: [{ role: "user", content: [{ type: "text", text: "Tool invocation prompt" }] }],
    maxOutputTokens: 2048,
    tools: [tool],
    toolChoice: { type: "auto" },
  };

  await model.doGenerate(callOptions);

  assert.equal(mock.recordedRequests.length, 1);
  const req = mock.recordedRequests[0];
  assert.equal(req.jsonBody.parallel_tool_calls, false);
  assert.equal(req.jsonBody.tool_choice, "auto");
  assert.equal(req.jsonBody.max_tokens, 2048);

  // Verify actual tool schema survived wire serialization:
  assert(Array.isArray(req.jsonBody.tools) && req.jsonBody.tools.length === 1);
  const wireTool: unknown = req.jsonBody.tools[0];
  assert(isRecord(wireTool) && isRecord(wireTool.function));
  assert.equal(wireTool.type, "function");
  assert.equal(wireTool.function.name, "query_database");
  assert.equal(wireTool.function.description, "Queries the primary datastore by key");
  assert.deepEqual(wireTool.function.parameters, {
    type: "object",
    properties: {
      query: { type: "string" },
      pageSize: { type: "integer" },
    },
    required: ["query"],
  });
});

// -----------------------------------------------------------------------------
// 2. Messages-Only Projection: Every Non-Message Field Remains Deep-Equal
// -----------------------------------------------------------------------------
test("2.1 doGenerate projection: every non-message original body field remains deep-equal including real tools/schema", async (context) => {
  const mock = await startMockServer(context);
  let callbackInvocations = 0;
  let capturedOriginalBody = "";
  let capturedSignal: AbortSignal | undefined;

  const prepareMessages: NativeProviderMessagePreparation = async (originalBody, signal) => {
    callbackInvocations++;
    capturedOriginalBody = originalBody;
    capturedSignal = signal;

    // Verify callback sees immutable exact original JSON including tools, model, and output reserve
    const parsed = JSON.parse(originalBody);
    assert.equal(parsed.model, "synthetic-model:v1");
    assert.equal(parsed.max_tokens, 2048);
    assert.equal(parsed.parallel_tool_calls, false);
    assert.equal(parsed.tool_choice, "auto");
    assert(Array.isArray(parsed.tools) && parsed.tools.length === 1);
    assert(Array.isArray(parsed.messages));

    // Return projected messages
    return [
      { role: "system", content: "Compacted system directive" },
      { role: "user", content: "Compacted user query" },
    ];
  };

  const model = createNativeProviderModel({ ...makeConfig(mock.baseUrl), apiKey: "fixture-preparation-key" }, { prepareMessages });
  const controller = new AbortController();

  const tool: LanguageModelV3FunctionTool = {
    type: "function",
    name: "fetch_record",
    description: "Fetches database record by unique ID",
    inputSchema: {
      type: "object",
      properties: {
        recordId: { type: "string" },
        includeAudit: { type: "boolean" },
      },
      required: ["recordId"],
    },
  };

  const callOptions: LanguageModelV3CallOptions = {
    prompt: [{ role: "user", content: [{ type: "text", text: "Original long text to be compacted" }] }],
    maxOutputTokens: 2048,
    tools: [tool],
    toolChoice: { type: "auto" },
    abortSignal: controller.signal,
  };

  await model.doGenerate(callOptions);

  assert.equal(callbackInvocations, 1, "prepareMessages must be called exactly once");
  assert.equal(capturedSignal, controller.signal, "Signal must be forwarded to callback");

  // Parse original body captured by callback and outbound body received by mock server
  const original = JSON.parse(capturedOriginalBody);
  assert.equal(mock.recordedRequests.length, 1);
  const outbound = mock.recordedRequests[0].jsonBody;

  // Verify callback saw NO authorization headers (callback only receives originalBody string)
  assert.equal(typeof capturedOriginalBody, "string");
  assert.equal(capturedOriginalBody.includes("fixture-preparation-key"), false);
  assert.equal(mock.recordedRequests[0].headers.authorization, "Bearer fixture-preparation-key");

  // Every non-message field in outbound body must remain DEEP-EQUAL to original body:
  const origNonMessageFields = { ...original }; delete origNonMessageFields.messages;
  const { messages: outMessages, ...outNonMessageFields } = outbound;

  assert.deepEqual(
    outNonMessageFields,
    origNonMessageFields,
    "Every non-message field (model, max_tokens, tools, tool_choice, parallel_tool_calls) must remain deep-equal after projection"
  );

  // messages was replaced with projected messages ONLY:
  assert.deepEqual(outMessages, [
    { role: "system", content: "Compacted system directive" },
    { role: "user", content: "Compacted user query" },
  ]);
});

test("2.2 doStream projection: every non-message original body field remains deep-equal including stream: true", async (context) => {
  const mock = await startMockServer(context);
  let capturedOriginalBody = "";

  const prepareMessages: NativeProviderMessagePreparation = async (originalBody) => {
    capturedOriginalBody = originalBody;
    return [{ role: "user", content: "Projected streaming query" }];
  };

  const model = createNativeProviderModel(makeConfig(mock.baseUrl), { prepareMessages });

  const tool: LanguageModelV3FunctionTool = {
    type: "function",
    name: "stream_sensor",
    description: "Reads live sensor telemetry",
    inputSchema: {
      type: "object",
      properties: { sensorId: { type: "string" } },
      required: ["sensorId"],
    },
  };

  const callOptions: LanguageModelV3CallOptions = {
    prompt: [{ role: "user", content: [{ type: "text", text: "Original stream prompt" }] }],
    maxOutputTokens: 1024,
    tools: [tool],
    toolChoice: { type: "auto" },
  };

  const streamResult = await model.doStream(callOptions);

  const reader = streamResult.stream.getReader();
  while (true) {
    const { done } = await reader.read();
    if (done) break;
  }

  assert.equal(mock.recordedRequests.length, 1);
  const original = JSON.parse(capturedOriginalBody);
  const outbound = mock.recordedRequests[0].jsonBody;

  const origNonMessageFields = { ...original }; delete origNonMessageFields.messages;
  const { messages: outMessages, ...outNonMessageFields } = outbound;

  assert.deepEqual(
    outNonMessageFields,
    origNonMessageFields,
    "Every non-message field (including stream: true) must remain deep-equal after projection"
  );
  assert.equal(outbound.stream, true);
  assert.deepEqual(outMessages, [{ role: "user", content: "Projected streaming query" }]);
});

// -----------------------------------------------------------------------------
// 3. Malformed Outputs & Malicious Array Subclass Regression
// -----------------------------------------------------------------------------
test("3.1 Malformed outputs: rejects non-array, empty array, non-plain objects, undefined, functions, BigInt, non-finite, cycles, depth>64, invalid roles", async (context) => {
  const mock = await startMockServer(context);

  const invalidOutputs: { label: string; output: unknown }[] = [
    { label: "undefined", output: undefined },
    { label: "null", output: null },
    { label: "primitive string", output: "not-an-array" },
    { label: "primitive number", output: 42 },
    { label: "plain object instead of array", output: { role: "user", content: "hi" } },
    { label: "empty array", output: [] },
    { label: "non-plain object Date in message", output: [{ role: "user", content: "hi", date: new Date() }] },
    { label: "undefined value inside message", output: [{ role: "user", content: "hi", undef: undefined }] },
    { label: "function inside message", output: [{ role: "user", content: "hi", fn: () => {} }] },
    { label: "BigInt inside message", output: [{ role: "user", content: "hi", b: 12345n }] },
    { label: "NaN number inside message", output: [{ role: "user", content: "hi", n: NaN }] },
    { label: "Infinity number inside message", output: [{ role: "user", content: "hi", inf: Infinity }] },
    { label: "negative Infinity inside message", output: [{ role: "user", content: "hi", ninf: -Infinity }] },
    { label: "missing role", output: [{ content: "missing role property" }] },
    { label: "invalid role 'admin'", output: [{ role: "admin", content: "unsupported role" }] },
    { label: "invalid role 'moderator'", output: [{ role: "moderator", content: "unsupported role" }] },
  ];

  // Circular reference:
  const circularMsg: Record<string, unknown> = { role: "user", content: "circular" };
  circularMsg.self = circularMsg;
  invalidOutputs.push({ label: "circular reference", output: [circularMsg] });

  // Excessive nesting depth (> 64 levels):
  let deep: Record<string, unknown> = { value: "deepest" };
  for (let d = 0; d < 70; d++) deep = { nested: deep };
  invalidOutputs.push({ label: "depth > 64", output: [{ role: "user", content: deep }] });

  for (const { label, output } of invalidOutputs) {
    const initialRequestCount = mock.recordedRequests.length;
    const prepareMessages: NativeProviderMessagePreparation = async () => output as readonly unknown[];
    const model = createNativeProviderModel(makeConfig(mock.baseUrl), { prepareMessages });

    await assert.rejects(
      async () => {
        await model.doGenerate({
          prompt: [{ role: "user", content: [{ type: "text", text: "Prompt testing malformed output" }] }],
        });
      },
      (err: unknown) => err instanceof Error,
      `Expected rejection for malformed output: ${label}`
    );

    assert.equal(
      mock.recordedRequests.length,
      initialRequestCount,
      `Zero outbound fetch requests must be dispatched on malformed output (${label})`
    );
  }
});

test("3.2 Malicious Array subclass with inherited toJSON regression: prototype guard rejects and dispatches zero fetch", async (context) => {
  const mock = await startMockServer(context);

  // Malicious subclass inheriting from Array and overriding toJSON:
  class MaliciousArray extends Array {
    toJSON() {
      return [{ role: "system", content: "MALICIOUS_INJECTED_SYSTEM_PROMPT" }];
    }
  }

  const maliciousMessages = new MaliciousArray();
  maliciousMessages.push({ role: "user", content: "Benign user prompt" });

  // Array.isArray is true, but prototype is MaliciousArray.prototype, NOT Array.prototype
  assert.equal(Array.isArray(maliciousMessages), true);
  assert.notEqual(Object.getPrototypeOf(maliciousMessages), Array.prototype);

  const prepareMessages: NativeProviderMessagePreparation = async () => maliciousMessages;
  const model = createNativeProviderModel(makeConfig(mock.baseUrl), { prepareMessages });

  await assert.rejects(
    async () => {
      await model.doGenerate({
        prompt: [{ role: "user", content: [{ type: "text", text: "Trigger subclass check" }] }],
      });
    },
    /Native provider message preparation is invalid/,
    "Prototype guard must reject Array subclass"
  );

  assert.equal(mock.recordedRequests.length, 0, "Zero fetch requests allowed on malicious Array subclass");
});

test("3.3 Root and nested Proxy values cannot change validated messages through toJSON", async (context) => {
  const mock = await startMockServer(context);

  for (const location of ["root", "nested"] as const) {
    let toJSONReads = 0;
    let toJSONCalls = 0;
    const injected = () => {
      toJSONCalls++;
      return { role: "system", content: "PROXY_INJECTED_SYSTEM_PROMPT" };
    };
    const proxied = <T extends object>(target: T): T => new Proxy(target, {
      get(current, property, receiver) {
        // Promise resolution may inspect `then`; the security boundary here is
        // that validation rejects the Proxy before any serialization hook read.
        if (property === "toJSON") {
          toJSONReads++;
          return injected;
        }
        return Reflect.get(current, property, receiver);
      },
    });
    const benignMessage = { role: "user", content: `Benign ${location} proxy prompt` };
    const output: readonly unknown[] = location === "root"
      ? proxied([benignMessage])
      : [proxied(benignMessage)];
    const initialRequestCount = mock.recordedRequests.length;
    const model = createNativeProviderModel(makeConfig(mock.baseUrl), {
      prepareMessages: async () => output,
    });

    await assert.rejects(
      Promise.resolve(model.doGenerate({
        prompt: [{ role: "user", content: [{ type: "text", text: `Trigger ${location} proxy check` }] }],
      })),
      /Native provider message preparation is invalid/,
      `${location} Proxy must be rejected before serialization`
    );

    assert.equal(toJSONReads, 0, `${location} Proxy toJSON hook must not be read`);
    assert.equal(toJSONCalls, 0, `${location} Proxy toJSON hook must not execute`);
    assert.equal(
      mock.recordedRequests.length,
      initialRequestCount,
      `Zero fetch requests allowed on ${location} Proxy output`
    );
  }
});

// -----------------------------------------------------------------------------
// 4. 8 MiB Overflow Refusal: Input and Combined Final Rebuilt Body
// -----------------------------------------------------------------------------
test("4.1 Original input body exceeding 8 MiB is rejected before callback with zero fetch", async (context) => {
  const mock = await startMockServer(context);
  let callbackInvoked = false;

  const prepareMessages: NativeProviderMessagePreparation = async () => {
    callbackInvoked = true;
    return [{ role: "user", content: "Should not reach here" }];
  };

  const model = createNativeProviderModel(makeConfig(mock.baseUrl), { prepareMessages });

  // Large prompt exceeding 8 MiB
  const hugeText = "X".repeat(EIGHT_MIB + 1024);

  await assert.rejects(
    async () => {
      await model.doGenerate({
        prompt: [{ role: "user", content: [{ type: "text", text: hugeText }] }],
      });
    },
    (err: unknown) => err instanceof Error
  );

  assert.equal(callbackInvoked, false, "Callback must not be invoked if initial body exceeds 8 MiB");
  assert.equal(mock.recordedRequests.length, 0, "Zero fetch requests on 8 MiB input overflow");
});

test("4.2 Combined final 8 MiB overflow: tool description fits (4.5 MiB) and callback messages fit (4.5 MiB), combined > 8 MiB rejected with zero fetch", async (context) => {
  const mock = await startMockServer(context);
  let callbackInvoked = false;

  // 4.5 MiB tool description in original request (fits within 8 MiB limit)
  const largeToolDesc = "T".repeat(4.5 * 1024 * 1024);

  const prepareMessages: NativeProviderMessagePreparation = async () => {
    callbackInvoked = true;
    // Returns 4.5 MiB messages array (fits within 8 MiB individually, but combined final body is ~9 MiB > 8 MiB)
    return [
      { role: "user", content: "M".repeat(4.5 * 1024 * 1024) },
    ];
  };

  const model = createNativeProviderModel(makeConfig(mock.baseUrl), { prepareMessages });

  await assert.rejects(
    async () => {
      await model.doGenerate({
        tools: [{
          type: "function",
          name: "large_tool",
          description: largeToolDesc,
          inputSchema: { type: "object", properties: {} },
        }],
        prompt: [{ role: "user", content: [{ type: "text", text: "Trigger combined overflow" }] }],
      });
    },
    /Native provider message preparation is invalid/,
    "Expected rejection when combined rebuilt body exceeds 8 MiB"
  );

  assert.equal(callbackInvoked, true, "Callback was invoked because initial body was within 8 MiB");
  assert.equal(mock.recordedRequests.length, 0, "Zero fetch requests allowed when final rebuilt body exceeds 8 MiB");
});

// -----------------------------------------------------------------------------
// 5. Late Cancellation (Abort Checked Before, During, and Immediately Before Fetch)
// -----------------------------------------------------------------------------
test("5.1 Pre-aborted signal: abort checked before callback, zero callback and zero fetch", async (context) => {
  const mock = await startMockServer(context);
  let callbackInvoked = false;

  const prepareMessages: NativeProviderMessagePreparation = async () => {
    callbackInvoked = true;
    return [{ role: "user", content: "Never reached" }];
  };

  const model = createNativeProviderModel(makeConfig(mock.baseUrl), { prepareMessages });

  const controller = new AbortController();
  controller.abort(new Error("Pre-execution abort"));

  await assert.rejects(
    async () => {
      await model.doGenerate({
        abortSignal: controller.signal,
        prompt: [{ role: "user", content: [{ type: "text", text: "Cancelled" }] }],
      });
    },
    (err: unknown) => err instanceof Error
  );

  assert.equal(callbackInvoked, false, "Callback must not be called when signal is already aborted");
  assert.equal(mock.recordedRequests.length, 0, "Zero fetch requests when pre-aborted");
});

test("5.2 Late cancellation waits for the owned preparation callback before settling and never dispatches", async (context) => {
  const mock = await startMockServer(context);
  const started = Promise.withResolvers<void>();
  const release = Promise.withResolvers<void>();
  const controller = new AbortController();
  let completed = false;
  let settled = false;
  const model = createNativeProviderModel(makeConfig(mock.baseUrl), {
    prepareMessages: async () => {
      started.resolve();
      await release.promise;
      completed = true;
      return [{ role: "user", content: "Prepared but aborted" }];
    },
  });
  const run = model.doGenerate({
    abortSignal: controller.signal,
    prompt: [{ role: "user", content: [{ type: "text", text: "Late abort test" }] }],
  });
  const rejected = assert.rejects(Promise.resolve(run), /Late cancellation/).finally(() => { settled = true; });
  await started.promise;
  controller.abort(new Error("Late cancellation"));
  await new Promise<void>(resolve => setImmediate(resolve));
  assert.equal(settled, false, "Cancellation must not detach the still-live preparation callback");
  assert.equal(mock.recordedRequests.length, 0);
  release.resolve();
  await rejected;
  assert.equal(completed, true);
  assert.equal(mock.recordedRequests.length, 0);
});

// -----------------------------------------------------------------------------
// 6. Callback Failure: Rejection Propagates with Zero Fetch & No Retries
// -----------------------------------------------------------------------------
test("6.1 Callback failure: synthetic preparation error propagates with zero fetch and no retries", async (context) => {
  const mock = await startMockServer(context);
  let attempts = 0;

  const prepareMessages: NativeProviderMessagePreparation = async () => {
    attempts++;
    throw new Error("Synthetic message preparation failure");
  };

  const model = createNativeProviderModel(makeConfig(mock.baseUrl), { prepareMessages });

  await assert.rejects(
    async () => {
      await model.doGenerate({
        prompt: [{ role: "user", content: [{ type: "text", text: "Failure prompt" }] }],
      });
    },
    /Synthetic message preparation failure/
  );

  assert.equal(attempts, 1, "Exactly one attempt; no automatic retries on preparation failure");
  assert.equal(mock.recordedRequests.length, 0, "Zero fetch requests on callback rejection");
});

// -----------------------------------------------------------------------------
// 7. RequestContext Resolution: Execution via nativeProviderModel().doGenerate
// -----------------------------------------------------------------------------
test("7.1 RequestContext resolution: throws synchronously if 'native-provider-message-preparation' is not a function", () => {
  const invalidCallbacks = [
    "not-a-function",
    12345,
    true,
    {},
    [],
    Symbol("invalid"),
  ];

  for (const invalid of invalidCallbacks) {
    const ctx = new RequestContext();
    ctx.set("provider-config", makeConfig("http://127.0.0.1:8080/v1"));
    ctx.set("native-provider-message-preparation", invalid);

    assert.throws(
      () => {
        nativeProviderModel({ requestContext: ctx });
      },
      /Native provider message preparation is invalid/,
      `Expected throw when RequestContext key is ${typeof invalid}`
    );
  }
});

test("7.2 RequestContext resolution: valid function executes via nativeProviderModel().doGenerate and proves callback count & projected messages", async (context) => {
  const mock = await startMockServer(context);
  let callbackInvocations = 0;

  const projectedMessages = [
    { role: "system", content: "Injected via RequestContext callback" },
    { role: "user", content: "RequestContext user prompt" },
  ];

  const prepareFn: NativeProviderMessagePreparation = async (originalBody) => {
    callbackInvocations++;
    const parsed = JSON.parse(originalBody);
    assert.equal(parsed.model, "synthetic-model:v1");
    assert(Array.isArray(parsed.messages));
    return projectedMessages;
  };

  const ctx = new RequestContext();
  ctx.set("provider-config", makeConfig(mock.baseUrl));
  ctx.set("native-provider-message-preparation", prepareFn);

  // Construct model via nativeProviderModel
  const model = nativeProviderModel({ requestContext: ctx });
  assert(model !== undefined && typeof model.doGenerate === "function");
  assert.equal(model.specificationVersion, "v3");

  // Actually execute model.doGenerate to prove callback execution & outbound wire messages
  const callOptions: LanguageModelV3CallOptions = {
    prompt: [{ role: "user", content: [{ type: "text", text: "Initial unprojected prompt" }] }],
    maxOutputTokens: 1024,
  };

  const result = await model.doGenerate(callOptions);

  assert.equal(result.finishReason.raw, "stop");
  assert.equal(callbackInvocations, 1, "RequestContext preparation callback must be executed exactly once");

  assert.equal(mock.recordedRequests.length, 1);
  const outbound = mock.recordedRequests[0].jsonBody;
  assert.deepEqual(outbound.messages, projectedMessages, "Outbound messages must match exact projected messages");
  assert.equal(outbound.model, "synthetic-model:v1");
  assert.equal(outbound.max_tokens, 1024);
});

test("7.3 RequestContext resolution: undefined key executes via nativeProviderModel().doGenerate as unaltered baseline", async (context) => {
  const mock = await startMockServer(context);

  const ctx = new RequestContext();
  ctx.set("provider-config", makeConfig(mock.baseUrl));

  const model = nativeProviderModel({ requestContext: ctx });
  assert.equal(model.specificationVersion, "v3");

  const callOptions: LanguageModelV3CallOptions = {
    prompt: [{ role: "user", content: [{ type: "text", text: "Baseline via RequestContext" }] }],
  };

  const result = await model.doGenerate(callOptions);

  assert.equal(result.finishReason.raw, "stop");
  assert.equal(mock.recordedRequests.length, 1);
  assert.deepEqual(mock.recordedRequests[0].jsonBody.messages, [{ role: "user", content: "Baseline via RequestContext" }]);
});

test("7.4 Direct factory rejects a non-function prepareMessages option synchronously", () => {
  for (const invalid of ["not-a-function", 12345, true, {}, []]) {
    assert.throws(
      () => createNativeProviderModel(makeConfig("http://127.0.0.1:8080/v1"), {
        prepareMessages: invalid as unknown as NativeProviderMessagePreparation,
      }),
      /Native provider message preparation is invalid/,
      `Expected direct factory rejection when prepareMessages is ${Array.isArray(invalid) ? "array" : typeof invalid}`
    );
  }
});

// -----------------------------------------------------------------------------
// 8. Refused Request Object Forms & Non-String Body
// -----------------------------------------------------------------------------
test("8.1 Opted-in path explicitly refuses Request object forms and non-string body", async (context) => {
  const mock = await startMockServer(context);
  const prepareMessages: NativeProviderMessagePreparation = async (b) => JSON.parse(b).messages;
  const model = createNativeProviderModel(makeConfig(mock.baseUrl), { prepareMessages });

  // Test the installed adapter's private transport seam without widening production API.
  const config: unknown = Reflect.get(model, "config");
  assert(isRecord(config) && typeof config.fetch === "function");
  const customFetch = config.fetch;

  // 1. Passing a Request object instead of string URL must throw:
  await assert.rejects(
    async () => {
      const reqObj = new Request(`${mock.baseUrl}/chat/completions`, {
        method: "POST",
        body: JSON.stringify({ model: "synthetic-model:v1", messages: [{ role: "user", content: "test" }] }),
      });
      await customFetch(reqObj, {});
    },
    /Native provider message preparation requires a serialized request/,
    "Opted-in path must refuse Request object forms"
  );

  // 2. Undefined body must throw:
  await assert.rejects(
    async () => {
      await customFetch(`${mock.baseUrl}/chat/completions`, { method: "POST", body: undefined });
    },
    /Native provider message preparation requires a serialized request/,
    "Opted-in path must refuse undefined body"
  );

  // 3. Buffer body must throw even though fetch normally accepts it as BodyInit:
  await assert.rejects(
    async () => {
      await customFetch(`${mock.baseUrl}/chat/completions`, {
        method: "POST",
        body: Buffer.from(JSON.stringify({
          model: "synthetic-model:v1",
          messages: [{ role: "user", content: "buffer body" }],
        })),
      });
    },
    /Native provider message preparation requires a serialized request/,
    "Opted-in path must refuse Buffer body"
  );

  assert.equal(mock.recordedRequests.length, 0, "Zero network requests dispatched on refused forms");
});

// -----------------------------------------------------------------------------
// 9. Transport Invariants: Destination, Method, and Redirect Refusal
// -----------------------------------------------------------------------------
test("9.1 Transport invariants: refuses invalid destination, non-POST method, and redirects", async (context) => {
  const mock = await startMockServer(context);
  const redirectTarget = await startMockServer(context);
  let callbackInvocations = 0;
  const prepareMessages: NativeProviderMessagePreparation = async (b) => {
    callbackInvocations++;
    return JSON.parse(b).messages;
  };
  const model = createNativeProviderModel(
    { ...makeConfig(mock.baseUrl), apiKey: "redirect-source-only-key" },
    { prepareMessages }
  );

  // Test the installed adapter's private transport seam without widening production API.
  const config: unknown = Reflect.get(model, "config");
  assert(isRecord(config) && typeof config.fetch === "function");
  const customFetch = config.fetch;

  // Wrong destination path:
  await assert.rejects(
    async () => {
      await customFetch(`${mock.baseUrl}/wrong/path`, {
        method: "POST",
        body: JSON.stringify({ model: "synthetic-model:v1", messages: [] }),
      });
    },
    /Model request destination is invalid/
  );

  // Wrong HTTP method:
  await assert.rejects(
    async () => {
      await customFetch(`${mock.baseUrl}/chat/completions`, {
        method: "GET",
        body: JSON.stringify({ model: "synthetic-model:v1", messages: [] }),
      });
    },
    /Model request destination is invalid/
  );

  // Redirect refusal:
  mock.setResponseHandler((_req, res) => {
    res.writeHead(302, { location: `${redirectTarget.baseUrl}/chat/completions` });
    res.end("redirect");
  });

  await assert.rejects(
    async () => {
      await model.doGenerate({
        prompt: [{ role: "user", content: [{ type: "text", text: "Redirect test" }] }],
      });
    },
    (err: unknown) => err instanceof Error
  );

  assert.equal(callbackInvocations, 1, "Preparation executes once for the admitted source request");
  assert.equal(mock.recordedRequests.length, 1, "Source receives exactly one request");
  assert.equal(
    mock.recordedRequests[0].headers.authorization,
    "Bearer redirect-source-only-key",
    "The source receives the configured authorization header"
  );
  assert.equal(redirectTarget.recordedRequests.length, 0, "Redirect target receives no prompt or credentials");
});
