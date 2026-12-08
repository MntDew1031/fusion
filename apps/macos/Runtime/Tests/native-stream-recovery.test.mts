import assert from "node:assert/strict";
import { createServer } from "node:http";
import { test } from "node:test";
import { generateNativeLocalResponse } from "../mastra-engine";
import { nativeFailureDiagnostic } from "../diagnostics";

const id = "fixture-completion-74l";
const optedIn = { "content-type": "text/event-stream", "fusion-stream-recovery": "sse-v1", "fusion-run-id": id };
const chunk = (sequence: number, delta: object, reason: string | null = null) =>
  "id: " + sequence + "\ndata: " + JSON.stringify({ id, object: "chat.completion.chunk",
    created: 1, model: "fixture-model", choices: [{ index: 0, delta, finish_reason: reason }] }) + "\n\n";

for (const kind of ["llamacpp", "custom"] as const) {
  test(kind + " reattaches to the original response by cursor without resending", async () => {
    const requests: string[] = [];
    const initial = chunk(1, { role: "assistant", content: "First " });
    const server = createServer((req, res) => {
      requests.push([req.method, req.url, req.headers["last-event-id"] ?? ""].join(" "));
      if (req.method === "POST" && req.url === "/v1/chat/completions") {
        req.resume();
        req.on("end", () => {
          res.writeHead(200, optedIn);
          res.write(initial + "id: 2\ndata: {");
          setTimeout(() => res.socket?.destroy(), 30);
        });
      } else if (req.method === "GET" && req.url === "/v1/chat/completions/" + id + "/stream") {
        res.writeHead(200, optedIn);
        res.end(initial + chunk(2, { content: "second." }) + chunk(3, {}, "stop") + "id: 4\ndata: [DONE]\n\n");
      } else {
        res.writeHead(404).end();
      }
    });
    await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
    const address = server.address();
    assert(address && typeof address !== "string");
    const deltas: string[] = [];
    try {
      const result = await generateNativeLocalResponse({
        type: "generate", requestId: "stream_74l", prompt: "Synthetic QA", history: [],
        provider: { kind, providerId: kind, modelId: "fixture-model", baseUrl: "http://127.0.0.1:" + address.port + "/v1" },
        timeoutMs: 5000, maxOutputTokens: 128,
      }, AbortSignal.timeout(5000), async delta => { deltas.push(delta); });
      assert.equal(result.text, "First second.");
      assert.equal(deltas.join(""), result.text);
      assert.deepEqual(requests, ["POST /v1/chat/completions ", "GET /v1/chat/completions/" + id + "/stream 1"]);
    } finally {
      server.closeAllConnections();
      await new Promise<void>(resolve => server.close(() => resolve()));
    }
  });
}

test("an ordinary compatible endpoint reports lost connection without recovery or resending", async () => {
  const methods: Array<string | undefined> = [];
  const server = createServer((req, res) => {
    methods.push(req.method);
    req.resume();
    req.on("end", () => {
      res.writeHead(200, { "content-type": "text/event-stream" });
      res.end(chunk(1, { role: "assistant", content: "Partial." }));
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  const address = server.address();
  assert(address && typeof address !== "string");
  try {
    await assert.rejects(generateNativeLocalResponse({
      type: "generate", requestId: "no_recovery_74l", prompt: "Synthetic QA", history: [],
      provider: { kind: "custom", providerId: "custom", modelId: "fixture-model", baseUrl: "http://127.0.0.1:" + address.port + "/v1" },
      timeoutMs: 5000, maxOutputTokens: 128,
    }, AbortSignal.timeout(5000), async () => {}), error => nativeFailureDiagnostic(error).code === "provider-stream-disconnected");
    assert.deepEqual(methods, ["POST"]);
  } finally {
    server.closeAllConnections();
    await new Promise<void>(resolve => server.close(() => resolve()));
  }
});
