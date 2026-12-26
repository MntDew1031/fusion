import assert from "node:assert/strict";
import { createServer } from "node:http";
import { test } from "node:test";
import { generateNativeLocalResponse } from "../mastra-engine";
import type { GenerateRequest } from "../protocol";

for (const field of ["reasoning_content", "reasoning", "thinking"]) {
  test(`native reasoning ${field} streams separately from answer`, async context => {
    const server = createServer((request, response) => {
      request.resume(); request.on("end", () => {
        response.writeHead(200, { "content-type": "text/event-stream" });
        for (const [delta, finish_reason] of [[{ [field]: "Check carefully.", content: "Answer." }, null], [{}, "stop"]]) {
          response.write(`data: ${JSON.stringify({ id: "reasoning-fixture", object: "chat.completion.chunk", created: 1,
            model: "fixture", choices: [{ index: 0, delta, finish_reason }] })}\n\n`);
        }
        response.end("data: [DONE]\n\n");
      });
    });
    await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
    context.after(() => new Promise<void>(resolve => { server.closeAllConnections(); server.close(() => resolve()); }));
    const address = server.address(); assert(address && typeof address !== "string");
    const request: GenerateRequest = { type: "generate", requestId: "reasoning_fixture", prompt: "Fixture", history: [],
      provider: { kind: "ollama", providerId: "ollama", modelId: "fixture", baseUrl: `http://127.0.0.1:${address.port}/v1` },
      timeoutMs: 5000, maxOutputTokens: 128 };
    const deltas: { text: string; kind?: string }[] = [];
    const result = await generateNativeLocalResponse(request, new AbortController().signal,
      async (text, kind) => { deltas.push({ text, kind }); });
    assert.equal(result.text, "Answer.");
    assert.equal(deltas.filter(item => item.kind === "reasoning").map(item => item.text).join(""), "Check carefully.");
    assert.equal(deltas.filter(item => !item.kind).map(item => item.text).join(""), "Answer.");
  });
}

test("Qwen Home requests a separate reasoning channel and preserves unsignalled answer text", async context => {
  const thought = "The user asked for a short definition. ";
  const answer = "A cache keeps a reusable copy.";
  const literalAnswer = "Let me give a concise explanation: a cache keeps a reusable copy.";
  const requests: Array<Record<string, unknown>> = [];
  const server = createServer(async (request, response) => {
    const pieces: Buffer[] = [];
    for await (const piece of request) pieces.push(piece);
    const body = JSON.parse(Buffer.concat(pieces).toString("utf8"));
    requests.push(body);
    // Replay the two llama.cpp reasoning_format wire shapes with synthetic text.
    const deltas = requests.length === 2 ? [{ content: literalAnswer }]
      : body.reasoning_format === "deepseek" ? [{ reasoning_content: thought }, { content: answer }]
      : [{ content: thought }, { content: answer }];
    response.writeHead(200, { "content-type": "text/event-stream" });
    for (const frame of [...deltas.map(delta => ({ delta, finish_reason: null })), { delta: {}, finish_reason: "stop" }]) {
      response.write(`data: ${JSON.stringify({ id: "qwen-home-fixture", object: "chat.completion.chunk",
        created: 1, model: "example-legacy-qwen3.8:27b", choices: [{ index: 0, ...frame }] })}\n\n`);
    }
    response.end("data: [DONE]\n\n");
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => new Promise<void>(resolve => { server.closeAllConnections(); server.close(() => resolve()); }));
  const address = server.address(); assert(address && typeof address !== "string");
  const request: GenerateRequest = { type: "generate", requestId: "qwen_home", prompt: "Fixture", history: [],
    provider: { kind: "litellm", providerId: "local.litellm", modelId: "example-legacy-qwen3.8:27b",
      baseUrl: `http://127.0.0.1:${address.port}/v1` }, timeoutMs: 5000, maxOutputTokens: 128 };
  const run = async () => {
    let privateText = "", publicText = "";
    const result = await generateNativeLocalResponse(request, new AbortController().signal, async (text, kind) => {
      if (kind === "reasoning") privateText += text;
      else publicText += text;
    });
    return { final: result.text, publicText, privateText };
  };
  assert.deepEqual(await run(), { final: answer, publicText: answer, privateText: thought });
  assert.equal(requests[0].reasoning_format, "deepseek");
  assert.equal(requests[0].chat_template_kwargs, undefined);
  assert.deepEqual(await run(), { final: literalAnswer, publicText: literalAnswer, privateText: "" });
});

// The alias transform preserves split UTF-8, malformed events and cancellation
// rather than buffering a whole response or creating a second request.
import { nativeReasoningResponse } from "../../../../src/mastra/native-reasoning-response";

test("thinking alias transformation preserves split bytes, malformed lines and existing reasoning", async () => {
  const original = 'data: {"choices":[{"delta":{"thinking":"考える","reasoning":"Already"}}]}\r\n\r\n'
    + 'data: malformed\n\n'
    + 'data: {"choices":[{"delta":{"thinking":"考える"}}]}\n\n';
  const bytes = new TextEncoder().encode(original);
  let offset = 0;
  const response = nativeReasoningResponse(new Response(new ReadableStream<Uint8Array>({
    pull(controller) { if (offset === bytes.length) controller.close(); else controller.enqueue(bytes.slice(offset, ++offset)); },
  }), { headers: { "content-type": "text/event-stream" } }));
  const output = await response.text();
  assert(output.startsWith(original.slice(0, original.indexOf('data: {"choices":[{"delta":{"thinking":"考える"}}]}'))));
  assert(output.includes('"reasoning_content":"考える"'));
});

test("thinking alias transformation remains bounded and cancellation reaches source", async () => {
  const oversized = nativeReasoningResponse(new Response(new ReadableStream<Uint8Array>({
    start(controller) { controller.enqueue(new TextEncoder().encode("x".repeat(1_048_577))); controller.close(); },
  }), { headers: { "content-type": "text/event-stream" } }));
  await assert.rejects(oversized.text(), /line exceeds limit/);
  let cancelled = false;
  const response = nativeReasoningResponse(new Response(new ReadableStream<Uint8Array>({
    cancel() { cancelled = true; },
  }), { headers: { "content-type": "text/event-stream" } }));
  await response.body!.cancel();
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(cancelled, true);
});
