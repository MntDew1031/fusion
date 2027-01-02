import assert from "node:assert/strict";
import test from "node:test";
import { NativeOllamaMemoryError, nativeOllamaChatRequest, nativeOllamaChatResponse } from "../../../../src/mastra/native-ollama-chat.ts";

import { NATIVE_WORKSPACE_TEXT_BYTES, nativeWorkspaceInputSchemas } from "../../../../src/mastra/tools/native-workspace-tool-schema.ts";

const encoder = new TextEncoder();

function nativeStream(frames: unknown[]): Response {
  const lines = frames.map(frame => JSON.stringify(frame) + "\n");
  return new Response(new ReadableStream<Uint8Array>({
    start(controller) { for (const line of lines) controller.enqueue(encoder.encode(line)); controller.close(); },
  }), { status: 200, headers: { "content-type": "application/x-ndjson" } });
}

async function events(response: Response): Promise<Record<string, any>[]> {
  const translated = await nativeOllamaChatResponse(response, true);
  assert.equal(translated.headers.get("content-type"), "text/event-stream");
  const data = await translated.text();
  assert.match(data, /data: \[DONE\]\n\n$/, "a completed native stream needs one terminal event");
  return data.split("\n\n").filter(line => line.startsWith("data: ") && line !== "data: [DONE]")
    .map(line => JSON.parse(line.slice(6)));
}

test("Ollama tool call in a nonterminal message frame survives an empty terminal frame", async () => {
  const call = { function: { name: "readFile", arguments: { path: "fixture.txt" } } };
  const translated = await events(nativeStream([
    { model: "fixture", message: { role: "assistant", tool_calls: [call] }, done: false },
    { model: "fixture", message: { role: "assistant", content: "" }, done: true, done_reason: "stop" },
  ]));
  const calls = translated.flatMap(frame => frame.choices?.[0]?.delta?.tool_calls ?? []);
  assert.equal(calls.length, 1);
  assert.equal(calls[0].function.name, "readFile");
  assert.deepEqual(JSON.parse(calls[0].function.arguments), { path: "fixture.txt" });
  assert.equal(translated.at(-1)?.choices?.[0]?.finish_reason, "tool_calls");
});

test("Ollama terminal frame content and thinking are delivered once", async () => {
  const translated = await events(nativeStream([
    { model: "fixture", message: { role: "assistant", content: "First ", thinking: "Check " }, done: false },
    { model: "fixture", message: { role: "assistant", content: "second.", thinking: "again." }, done: true, done_reason: "stop" },
  ]));
  assert.equal(translated.map(frame => frame.choices?.[0]?.delta?.content ?? "").join(""), "First second.");
  assert.equal(translated.map(frame => frame.choices?.[0]?.delta?.reasoning_content ?? "").join(""), "Check again.");
});

test("tool receipt maps its call ID to Ollama's tool_name", () => {
  const request = nativeOllamaChatRequest(JSON.stringify({
    model: "fixture", stream: true,
    messages: [
      { role: "assistant", content: "", tool_calls: [
        { id: "call-read-1", type: "function", function: { name: "readFile", arguments: '{"path":"fixture.txt"}' } },
      ] },
      { role: "tool", tool_call_id: "call-read-1", content: "Synthetic file content." },
    ],
  }), 16_384);
  const messages = JSON.parse(request).messages;
  assert.deepEqual(messages[0].tool_calls[0].function.arguments, { path: "fixture.txt" });
  assert.deepEqual(messages[1], { role: "tool", content: "Synthetic file content.", tool_name: "readFile" });
});

test("inline image base64 and adjacent text survive the native request conversion", () => {
  const request = nativeOllamaChatRequest(JSON.stringify({
    model: "fixture", stream: true,
    messages: [{ role: "user", content: [
      { type: "text", text: "Describe this." },
      { type: "image_url", image_url: { url: "data:image/png;base64,cG5nLWZpeHR1cmU=" } },
    ] }],
  }), 16_384);
  assert.deepEqual(JSON.parse(request).messages[0], {
    role: "user", content: "Describe this.", images: ["cG5nLWZpeHR1cmU="],
  });
});

test("a malformed native NDJSON frame cannot silently become a successful answer", async () => {
  const source = new Response(new ReadableStream<Uint8Array>({
    start(controller) {
      controller.enqueue(encoder.encode('{"message":{"content":"partial"},"done":false}\n'));
      controller.enqueue(encoder.encode('{malformed}\n'));
      controller.close();
    },
  }), { status: 200, headers: { "content-type": "application/x-ndjson" } });
  const translated = await nativeOllamaChatResponse(source, true);
  await assert.rejects(translated.text());
});

test("cancelling the converted stream closes the underlying Ollama response", async () => {
  let cancelled = false;
  const source = new Response(new ReadableStream<Uint8Array>({
    start(controller) {
      controller.enqueue(encoder.encode('{"message":{"content":"partial"},"done":false}\n'));
    },
    cancel() { cancelled = true; },
  }), { status: 200, headers: { "content-type": "application/x-ndjson" } });
  const translated = await nativeOllamaChatResponse(source, true);
  const reader = translated.body!.getReader();
  assert.equal((await reader.read()).done, false);
  await reader.cancel("Stop");
  assert.equal(cancelled, true);
});

test("Ollama streamed memory failure retains the requested size without exposing upstream text", async () => {
  const translated = await nativeOllamaChatResponse(nativeStream([
    { model: "fixture", done: false, error: "out of memory: fixture-only internal detail" },
  ]), true, 32_768);
  await assert.rejects(translated.text(), error => error instanceof NativeOllamaMemoryError
    && error.requestedNumCtx === 32_768 && error.suggestedLimit === 16_384
    && !error.message.includes("fixture-only internal detail"));
});

test("Ollama NDJSON admits a workspace edit at the existing UTF-8 file limit", async () => {
  // This is allowed by the workspace schema but six times larger once transported as JSON.
  const args = nativeWorkspaceInputSchemas.createFile.parse({ path: "fixture.txt", text: "\x01".repeat(NATIVE_WORKSPACE_TEXT_BYTES) });
  const translated = await events(nativeStream([
    { model: "fixture", message: { tool_calls: [{ function: { name: "createFile", arguments: args } }] }, done: false },
    { model: "fixture", message: { content: "" }, done: true },
  ]));
  assert.deepEqual(JSON.parse(translated[0].choices[0].delta.tool_calls[0].function.arguments), args);
});
