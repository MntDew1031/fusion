import assert from "node:assert/strict";
import { createServer } from "node:http";
import { test } from "node:test";
import { generateNativeLocalResponse } from "../mastra-engine";
import { nativeFailureDiagnostic } from "../diagnostics";
import type { GenerateRequest } from "../protocol";

const policy = {
  version: 1 as const,
  capacityTokens: 131_072,
  capacityProvenance: "manual" as const,
  outputReserveTokens: 8_192,
  accountingPolicy: "estimated-openai-compatible-body-v1" as const,
};

test("real Mastra keeps a structured HTTP 400 context rejection on Qwen ordinary text and workspace streams", async t => {
  const outbound: { maxTokens: unknown; bodyBytes: number; tools: boolean }[] = [];
  const server = createServer((incoming, response) => {
    let body = "";
    incoming.setEncoding("utf8");
    incoming.on("data", chunk => { body += chunk; });
    incoming.on("end", () => {
      const parsed = JSON.parse(body) as Record<string, unknown>;
      outbound.push({ maxTokens: parsed.max_tokens, bodyBytes: Buffer.byteLength(body, "utf8"),
        tools: Array.isArray(parsed.tools) && parsed.tools.length > 0 });
      response.writeHead(400, { "content-type": "application/json" });
      response.end(JSON.stringify({ error: {
        message: "synthetic private ContextWindowExceededError detail must stay local",
        type: "invalid_request_error", code: "context_length_exceeded",
      } }));
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  t.after(() => new Promise<void>((resolve, reject) => server.close(error => error ? reject(error) : resolve())));
  const address = server.address();
  assert(address && typeof address === "object");

  for (const workspace of [false, true]) {
    const request: GenerateRequest = {
      type: "generate", requestId: `near_400_${workspace ? "workspace" : "ordinary"}`,
      prompt: "a".repeat(512), history: [],
      provider: { kind: "litellm", providerId: "litellm", modelId: "example-legacy-qwen3.8:27b",
        baseUrl: `http://127.0.0.1:${address.port}/v1` },
      timeoutMs: 5_000, maxOutputTokens: 8_192, maxTurnOutputTokens: 32_768,
      contextPolicy: policy,
      ...(workspace ? { workspace: { version: 1 as const, grantId: "12345678-1234-1234-1234-123456789abc",
        tools: ["readFile" as const] } } : {}),
    };
    const before = outbound.length;
    await assert.rejects(generateNativeLocalResponse(request, AbortSignal.timeout(5_000), async () => {},
      async () => ({ success: true, output: "unreachable" })), error => {
      const diagnostic = nativeFailureDiagnostic(error);
      assert.equal(diagnostic.code, "provider-context-exceeded", workspace ? "workspace" : "ordinary");
      assert(!JSON.stringify(diagnostic).includes("synthetic private"));
      return true;
    });
    assert.equal(outbound.length, before + 1, "one provider invocation, no retry");
    assert.equal(outbound.at(-1)?.maxTokens, undefined, "ordinary chat leaves response length to the selected model");
    assert.equal(outbound.at(-1)?.tools, workspace);
    assert((outbound.at(-1)?.bodyBytes ?? 0) > 512);
  }
  console.log(`synthetic outbound counts: ${JSON.stringify(outbound)}`);
});

test("hypothesis: an HTTP 400 with a typed ContextWindowExceededError classifies as context exceeded", async t => {
  let requests = 0;
  const server = createServer((incoming, response) => {
    incoming.resume();
    incoming.on("end", () => {
      requests += 1;
      response.writeHead(400, { "content-type": "application/json" });
      response.end(JSON.stringify({ error: {
        message: "synthetic private context detail",
        type: "ContextWindowExceededError", code: 400,
      } }));
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  t.after(() => new Promise<void>((resolve, reject) => server.close(error => error ? reject(error) : resolve())));
  const address = server.address();
  assert(address && typeof address === "object");
  const request: GenerateRequest = {
    type: "generate", requestId: "typed_class_400", prompt: "a".repeat(512), history: [],
    provider: { kind: "litellm", providerId: "litellm", modelId: "example-legacy-qwen3.8:27b",
      baseUrl: `http://127.0.0.1:${address.port}/v1` },
    timeoutMs: 5_000, maxOutputTokens: 8_192, maxTurnOutputTokens: 32_768,
    contextPolicy: policy,
  };
  await assert.rejects(generateNativeLocalResponse(request, AbortSignal.timeout(5_000), async () => {}), error => {
    const diagnostic = nativeFailureDiagnostic(error);
    assert.equal(diagnostic.code, "provider-context-exceeded");
    assert(!JSON.stringify(diagnostic).includes("synthetic private"));
    return true;
  });
  assert.equal(requests, 1);
});

test("typed context class is recognized under HTTP 422", () => {
  assert.equal(nativeFailureDiagnostic({ statusCode: 422,
    data: { error: { type: "ContextWindowExceededError" } } }).code,
  "provider-context-exceeded");
});

test("typed context class leaves message-only and other HTTP status controls unchanged", () => {
  assert.equal(nativeFailureDiagnostic({ statusCode: 400,
    data: { error: { type: "BadRequestError", code: 400,
      message: "synthetic ContextWindowExceededError text only" } } }).code,
  "provider-request-rejected");
  for (const statusCode of [401, 429, 500]) {
    const expected = statusCode === 401 ? "provider-authentication"
      : statusCode === 429 ? "provider-rate-limited" : "provider-unavailable";
    assert.equal(nativeFailureDiagnostic({ statusCode,
      data: { error: { type: "ContextWindowExceededError" } } }).code, expected);
  }
});
