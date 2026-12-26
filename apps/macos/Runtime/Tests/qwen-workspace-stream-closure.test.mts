import assert from "node:assert/strict";
import { createServer } from "node:http";
import { test } from "node:test";
import { generateNativeLocalResponse } from "../mastra-engine";
import { nativeFailureDiagnostic } from "../diagnostics";
import type { GenerateRequest } from "../protocol";

const fixtureChunk = (delta: unknown, finishReason: string | null) =>
  `data: ${JSON.stringify({
    id: "chunk-closure",
    object: "chat.completion.chunk",
    created: 1,
    model: "example-legacy-qwen3.8:27b",
    choices: [{ index: 0, delta, finish_reason: finishReason }],
  })}\n\n`;

const workspaceGrant = {
  version: 1 as const,
  grantId: "11111111-2222-3333-4444-555555555555",
  tools: ["readFile", "editFile"] as ("readFile" | "editFile")[],
};

type CapturedBody = {
  model: string;
  chat_template_kwargs?: { enable_thinking: boolean };
  tools: Array<{ function?: { name?: string }; name?: string }>;
  messages: Array<{ role: string; content: unknown }>;
};

test("example-legacy-qwen3.8:27b workspace request sends workspace tools without suppressing reasoning, and abrupt connection closure yields provider-unreachable without host tool execution", async (context) => {
  const captured: { body: CapturedBody | null } = { body: null };
  const server = createServer((req, res) => {
    let raw = "";
    req.setEncoding("utf8");
    req.on("data", chunk => { raw += chunk; });
    req.on("end", () => {
      captured.body = JSON.parse(raw);
      res.writeHead(200, { "content-type": "text/event-stream" });
      // Simulate socket / connection drop before emitting tool calls
      res.destroy();
    });
  });

  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>((resolve, reject) => server.close(err => err ? reject(err) : resolve())));
  const addr = server.address();
  assert(addr && typeof addr === "object");

  const hostToolCalls: unknown[] = [];
  const request: GenerateRequest = {
    type: "generate",
    requestId: "qwen-closure-abrupt",
    prompt: "Read README.md and propose minimal edit.",
    history: [],
    provider: {
      kind: "litellm",
      providerId: "litellm",
      modelId: "example-legacy-qwen3.8:27b",
      baseUrl: `http://127.0.0.1:${addr.port}/v1`,
    },
    timeoutMs: 5_000,
    maxOutputTokens: 2_048,
    workspace: workspaceGrant,
  };

  let caughtError: unknown = null;
  try {
    await generateNativeLocalResponse(
      request,
      AbortSignal.timeout(5_000),
      async () => {},
      async call => {
        hostToolCalls.push(call);
        return { success: true, output: "unexpected host execution" };
      }
    );
  } catch (error) {
    caughtError = error;
  }

  // 1. Never invoked host tool
  assert.equal(hostToolCalls.length, 0, "No host tool call should be invoked when provider connection drops");

  // 2. Outgoing body carries exact model, default reasoning settings, and workspace tools
  assert.ok(captured.body !== null, "Outgoing request body should have been received by mock server");
  assert.equal(captured.body.model, "example-legacy-qwen3.8:27b");
  assert.equal(captured.body.chat_template_kwargs, undefined);
  assert.ok(Array.isArray(captured.body.tools) && captured.body.tools.length === 2);
  const toolNames = captured.body.tools.map(tool => {
    const name = tool.function?.name ?? tool.name;
    assert.ok(typeof name === "string");
    return name;
  });
  assert.ok(toolNames.includes("readFile"));
  assert.ok(toolNames.includes("editFile"));
  assert.equal(toolNames.some(name => name.startsWith("browser_")), false);

  // 3. Outgoing messages contain prompt and workspace instructions
  assert.ok(Array.isArray(captured.body.messages));
  const userMessages = captured.body.messages.filter(message => message.role === "user");
  assert.ok(userMessages.some(message => typeof message.content === "string" && message.content.includes("Read README.md")));

  // 4. Surfaced diagnostic distinguishes provider connection loss
  assert.ok(caughtError !== null, "generateNativeLocalResponse must throw on connection drop");
  const diagnostic = nativeFailureDiagnostic(caughtError);
  assert.equal(
    diagnostic.code,
    "provider-unreachable",
    "Stream closure with socket drop must yield provider-unreachable diagnostic code"
  );
});

test("example-legacy-qwen3.8:27b workspace request empty stream closure yields provider-response-invalid without host tool execution", async (context) => {
  const captured: { body: CapturedBody | null } = { body: null };
  const server = createServer((req, res) => {
    let raw = "";
    req.setEncoding("utf8");
    req.on("data", chunk => { raw += chunk; });
    req.on("end", () => {
      captured.body = JSON.parse(raw);
      res.writeHead(200, { "content-type": "text/event-stream" });
      // Stream terminates cleanly without emitting any assistant output or tool call
      res.end("data: [DONE]\n\n");
    });
  });

  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>((resolve, reject) => server.close(err => err ? reject(err) : resolve())));
  const addr = server.address();
  assert(addr && typeof addr === "object");

  const hostToolCalls: unknown[] = [];
  const request: GenerateRequest = {
    type: "generate",
    requestId: "qwen-closure-empty",
    prompt: "Read README.md and propose minimal edit.",
    history: [],
    provider: {
      kind: "litellm",
      providerId: "litellm",
      modelId: "example-legacy-qwen3.8:27b",
      baseUrl: `http://127.0.0.1:${addr.port}/v1`,
    },
    timeoutMs: 5_000,
    maxOutputTokens: 2_048,
    workspace: workspaceGrant,
  };

  let caughtError: unknown = null;
  try {
    await generateNativeLocalResponse(
      request,
      AbortSignal.timeout(5_000),
      async () => {},
      async call => {
        hostToolCalls.push(call);
        return { success: true, output: "unexpected host execution" };
      }
    );
  } catch (error) {
    caughtError = error;
  }

  // 1. Never invoked host tool
  assert.equal(hostToolCalls.length, 0, "No host tool call should be invoked when stream is empty");

  // 2. Outgoing body carries exact model, default reasoning settings, and workspace tools
  assert.ok(captured.body !== null);
  assert.equal(captured.body.model, "example-legacy-qwen3.8:27b");
  assert.equal(captured.body.chat_template_kwargs, undefined);

  // 3. Surfaced diagnostic distinguishes empty / invalid response
  assert.ok(caughtError !== null, "generateNativeLocalResponse must throw on empty stream");
  const diagnostic = nativeFailureDiagnostic(caughtError);
  assert.equal(
    diagnostic.code,
    "provider-response-invalid",
    "Empty stream without tool calls must yield provider-response-invalid diagnostic code"
  );
});

test("example-legacy-qwen3.8:27b workspace request mid-stream closure after partial text yields provider-stream-disconnected without host tool execution", async (context) => {
  const captured: { body: CapturedBody | null } = { body: null };
  const server = createServer((req, res) => {
    let raw = "";
    req.setEncoding("utf8");
    req.on("data", chunk => { raw += chunk; });
    req.on("end", () => {
      captured.body = JSON.parse(raw);
      res.writeHead(200, { "content-type": "text/event-stream" });
      res.write(fixtureChunk({ role: "assistant", content: "Analyzing workspace..." }, null));
      setTimeout(() => res.destroy(), 30);
    });
  });

  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>((resolve, reject) => server.close(err => err ? reject(err) : resolve())));
  const addr = server.address();
  assert(addr && typeof addr === "object");

  const hostToolCalls: unknown[] = [];
  const textDeltas: string[] = [];
  const request: GenerateRequest = {
    type: "generate",
    requestId: "qwen-closure-partial",
    prompt: "Read README.md and propose minimal edit.",
    history: [],
    provider: {
      kind: "litellm",
      providerId: "litellm",
      modelId: "example-legacy-qwen3.8:27b",
      baseUrl: `http://127.0.0.1:${addr.port}/v1`,
    },
    timeoutMs: 5_000,
    maxOutputTokens: 2_048,
    workspace: workspaceGrant,
  };

  let caughtError: unknown = null;
  try {
    await generateNativeLocalResponse(
      request,
      AbortSignal.timeout(5_000),
      async delta => { textDeltas.push(delta); },
      async call => {
        hostToolCalls.push(call);
        return { success: true, output: "unexpected host execution" };
      }
    );
  } catch (error) {
    caughtError = error;
  }

  // 1. Never invoked host tool
  assert.equal(hostToolCalls.length, 0, "No host tool call should be invoked when stream drops mid-flight");

  // 2. Text delta before closure was received
  assert.deepEqual(textDeltas, ["Analyzing workspace..."]);

  // 3. Outgoing body verified
  assert.ok(captured.body !== null);
  assert.equal(captured.body.chat_template_kwargs, undefined);

  // 4. Surfaced diagnostic distinguishes provider connection loss
  assert.ok(caughtError !== null);
  const diagnostic = nativeFailureDiagnostic(caughtError);
  assert.equal(
    diagnostic.code,
    "provider-stream-disconnected",
    "Mid-stream connection drop must identify the interrupted stream"
  );
});

test("example-legacy-qwen3.8:27b plain text request preserves partial delta and transport failure after socket reset", async (context) => {
  const captured: { body: Record<string, unknown> | null } = { body: null };
  const server = createServer((req, res) => {
    let raw = "";
    req.setEncoding("utf8");
    req.on("data", chunk => { raw += chunk; });
    req.on("end", () => {
      captured.body = JSON.parse(raw) as Record<string, unknown>;
      res.writeHead(200, { "content-type": "text/event-stream" });
      res.write(fixtureChunk({ role: "assistant", content: "Observed partial answer." }, null));
      setTimeout(() => res.destroy(), 30);
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>((resolve, reject) => server.close(err => err ? reject(err) : resolve())));
  const address = server.address();
  assert(address && typeof address === "object");

  const deltas: string[] = [];
  const hostToolCalls: unknown[] = [];
  const request: GenerateRequest = {
    type: "generate",
    requestId: "qwen-plain-closure-partial",
    prompt: "Continue without tools.",
    history: [],
    provider: {
      kind: "litellm",
      providerId: "litellm",
      modelId: "example-legacy-qwen3.8:27b",
      baseUrl: `http://127.0.0.1:${address.port}/v1`,
    },
    timeoutMs: 5_000,
    maxOutputTokens: 2_048,
  };

  let caughtError: unknown = null;
  try {
    await generateNativeLocalResponse(
      request,
      AbortSignal.timeout(5_000),
      async delta => { deltas.push(delta); },
      async call => {
        hostToolCalls.push(call);
        return { success: true, output: "unexpected host execution" };
      }
    );
  } catch (error) {
    caughtError = error;
  }

  assert.deepEqual(deltas, ["Observed partial answer."]);
  assert.equal(hostToolCalls.length, 0);
  assert.ok(captured.body !== null);
  assert.equal(captured.body.model, "example-legacy-qwen3.8:27b");
  assert.equal(captured.body.tools, undefined);
  assert.ok(caughtError !== null);
  assert.equal(nativeFailureDiagnostic(caughtError).code, "provider-stream-disconnected");
});
