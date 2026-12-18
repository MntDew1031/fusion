import assert from "node:assert/strict";
import { createServer } from "node:http";
import { test } from "node:test";
import { generateNativeLocalResponse } from "../mastra-engine";
import { nativeFailureDiagnostic } from "../diagnostics";
import type { GenerateRequest } from "../protocol";

const frame = (delta: unknown, finish: string | null, choices?: unknown[]) => `data: ${JSON.stringify({
  id: "shape", object: "chat.completion.chunk", created: 1, model: "fixture",
  choices: choices ?? [{ index: 0, delta, finish_reason: finish }],
})}\n\n`;

type Shape = "empty-choices" | "tool-deltas" | "error-body" | "cut-tool" | "reasoning-only";
async function runShape(shape: Shape, context: import("node:test").TestContext) {
  let requests = 0;
  const calls: unknown[] = [];
  const server = createServer((req, res) => {
    req.resume();
    req.on("end", () => {
      requests++;
      if (shape === "tool-deltas" && requests > 1) {
        res.writeHead(200, { "content-type": "text/event-stream" });
        res.write(frame({ content: "Read complete." }, null));
        res.write(frame({}, "stop"));
        res.end("data: [DONE]\n\n");
        return;
      }
      if (shape === "error-body") {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: { type: "server_error", code: "server_error", message: "private fixture detail" } }));
        return;
      }
      res.writeHead(200, { "content-type": "text/event-stream" });
      if (shape === "empty-choices") res.write(frame({}, null, []));
      if (shape === "tool-deltas" || shape === "cut-tool") res.write(frame({ tool_calls: [{ index: 0, id: "call-1", type: "function", function: { name: "readFile", arguments: shape === "cut-tool" ? "{\"path\":" : "{\"path\":\"fixture.txt\"}" } }] }, null));
      if (shape === "reasoning-only") res.write(frame({ reasoning_content: "thinking" }, null));
      if (shape === "cut-tool") { setTimeout(() => res.destroy(), 20); return; }
      res.write(frame({}, shape === "tool-deltas" ? "tool_calls" : "stop"));
      res.end("data: [DONE]\n\n");
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => { server.closeAllConnections(); server.close(); });
  const addr = server.address(); assert(addr && typeof addr === "object");
  const request: GenerateRequest = {
    type: "generate", requestId: `shape-${shape}`, prompt: "Reply using the fixture.", history: [],
    provider: { kind: "litellm", providerId: "fixture", modelId: "fixture", baseUrl: `http://127.0.0.1:${addr.port}/v1` },
    timeoutMs: 3000, maxOutputTokens: 128,
    workspace: { version: 1, grantId: "12345678-1234-1234-1234-123456789abc", tools: ["readFile"] },
  };
  let result: Awaited<ReturnType<typeof generateNativeLocalResponse>> | undefined;
  let error: unknown;
  try {
    result = await generateNativeLocalResponse(request, AbortSignal.timeout(3000), async () => {}, async call => {
      calls.push(call);
      return { success: true, output: JSON.stringify({ path: call.arguments.path, text: "fixture", byteCount: 7, sha256: "a".repeat(64) }) };
    });
  } catch (caught) { error = caught; }
  return { result, error, diagnostic: error === undefined ? undefined : nativeFailureDiagnostic(error), requests, calls };
}

for (const shape of ["empty-choices", "tool-deltas", "error-body", "cut-tool", "reasoning-only"] as const) {
  test(`78X loopback ${shape}`, async context => {
    const result = await runShape(shape, context);
    assert.equal(result.calls.length, shape === "tool-deltas" ? 1 : 0);
    assert.equal(result.requests, shape === "tool-deltas" ? 2 : 1);
    if (shape === "tool-deltas") {
      assert.equal(result.error, undefined);
      assert.equal(result.result?.text, "Read complete.");
    } else {
      const expected = { "empty-choices": "provider-empty-reply", "error-body": "provider-error-envelope",
        "cut-tool": "provider-stream-disconnected", "reasoning-only": "provider-reasoning-only" }[shape];
      assert.equal(result.diagnostic?.code, expected);
      assert.equal(result.result, undefined);
      assert.equal(result.diagnostic?.message.includes("private fixture detail"), false);
    }
  });
}
