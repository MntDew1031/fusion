import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { createServer, type ServerResponse } from "node:http";
import { Writable } from "node:stream";
import { test } from "node:test";
import { BoundedSerializedJsonLineWriter } from "../json-line-writer";
import { generateNativeLocalResponse } from "../mastra-engine";
import {
  NATIVE_RUNTIME_PROTOCOL,
  NATIVE_RUNTIME_VERSION,
  NativeRuntimeProtocol,
  RUNTIME_LIMITS,
  createAuthenticatedRequestFrame,
  createAuthenticationProof,
  decodeAuthenticatedResponseFrame,
  deriveSessionKey,
  type NativeGenerate,
  type RuntimeOutput,
} from "../protocol";

type Harness = {
  runtime: NativeRuntimeProtocol;
  outputs: RuntimeOutput[];
  sessionKey: Buffer;
  sessionId: string;
  nextSequence: number;
};

function createHarness(
  generate: NativeGenerate,
  emit?: (output: RuntimeOutput) => void | Promise<void>,
): Harness {
  const bootstrapSecret = randomBytes(32);
  const outputs: RuntimeOutput[] = [];
  const runtime = new NativeRuntimeProtocol(bootstrapSecret, generate, (output) => {
    outputs.push(output);
    return emit?.(output);
  });
  runtime.start();
  const challenge = outputs[0];
  assert.equal(challenge?.type, "challenge");
  const childNonce = String(challenge?.childNonce);
  const clientNonce = randomBytes(32).toString("base64url");
  const requestId = "integration_auth";
  runtime.receive(JSON.stringify({
    protocol: NATIVE_RUNTIME_PROTOCOL,
    version: NATIVE_RUNTIME_VERSION,
    type: "authenticate",
    requestId,
    clientNonce,
    proof: createAuthenticationProof(bootstrapSecret, requestId, childNonce, clientNonce),
  }));
  const sessionKey = deriveSessionKey(bootstrapSecret, childNonce, clientNonce);
  const readyFrame = outputs[1];
  assert.equal(readyFrame?.type, "response");
  const sessionId = String(readyFrame?.sessionId);
  assert.equal(
    decodeAuthenticatedResponseFrame(sessionKey, sessionId, readyFrame).payload.type,
    "ready",
  );
  return { runtime, outputs, sessionKey, sessionId, nextSequence: 1 };
}

function request(requestId: string, baseUrl: string, timeoutMs = 5_000) {
  return {
    type: "generate",
    requestId,
    prompt: "Reply from the fixture.",
    history: [],
    provider: {
      kind: "litellm",
      providerId: "litellm",
      modelId: "fixture-model",
      baseUrl,
      apiKey: "integration-secret",
    },
    timeoutMs,
    maxOutputTokens: 128,
  };
}

function send(harness: Harness, payload: Record<string, unknown>) {
  const frame = createAuthenticatedRequestFrame(
    harness.sessionKey,
    harness.sessionId,
    harness.nextSequence,
    payload,
  );
  harness.nextSequence += 1;
  harness.runtime.receive(JSON.stringify(frame));
}

function decodedPayloads(harness: Harness) {
  return harness.outputs
    .filter((output) => output.type === "response")
    .map((output) => decodeAuthenticatedResponseFrame(
      harness.sessionKey,
      harness.sessionId,
      output,
    ).payload);
}

async function waitFor<T>(read: () => T | undefined, timeoutMs = 2_000): Promise<T> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const value = read();
    if (value !== undefined) return value;
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
  throw new Error("Timed out waiting for integration state");
}

function waitForPayload(
  harness: Harness,
  predicate: (payload: Record<string, unknown>) => boolean,
  timeoutMs = 2_000,
) {
  return waitFor(
    () => decodedPayloads(harness).find((payload) => predicate(payload)),
    timeoutMs,
  );
}

function openEventStream(response: ServerResponse) {
  response.writeHead(200, {
    "content-type": "text/event-stream",
    "cache-control": "no-cache",
    connection: "keep-alive",
  });
}

function writeDelta(response: ServerResponse, text: string) {
  response.write(`data: ${JSON.stringify({
    id: "fixture-completion",
    object: "chat.completion.chunk",
    created: 1,
    model: "fixture-model",
    choices: [{ index: 0, delta: { content: text }, finish_reason: null }],
  })}\n\n`);
}

type ProviderUsage = {
  prompt_tokens?: number;
  completion_tokens?: number;
  total_tokens?: number;
};

function finishEventStream(
  response: ServerResponse,
  usage: ProviderUsage | null = { prompt_tokens: 4, completion_tokens: 2, total_tokens: 6 },
) {
  response.write(`data: ${JSON.stringify({
    id: "fixture-completion",
    object: "chat.completion.chunk",
    created: 1,
    model: "fixture-model",
    choices: [{ index: 0, delta: {}, finish_reason: "stop" }],
    ...(usage === null ? {} : { usage }),
  })}\n\n`);
  response.end("data: [DONE]\n\n");
}

async function closeServer(server: ReturnType<typeof createServer>) {
  server.closeAllConnections();
  await new Promise<void>((resolve, reject) => {
    server.close((error) => error ? reject(error) : resolve());
  });
}

test("authenticated real Mastra transport preserves reported usage presence without inference", async (context) => {
  const providerUsage: Array<ProviderUsage | null> = [
    null,
    { prompt_tokens: 0, completion_tokens: 0, total_tokens: 0 },
    { prompt_tokens: 12, completion_tokens: 7 },
    { prompt_tokens: 12, completion_tokens: 7, total_tokens: 42 },
    {},
    { prompt_tokens: 12 },
    { completion_tokens: 7 },
    { total_tokens: 42 },
  ];
  let providerRequests = 0;
  const server = createServer((incoming, response) => {
    incoming.resume();
    incoming.once("end", () => {
      const usage = providerUsage[providerRequests];
      providerRequests += 1;
      openEventStream(response);
      writeDelta(response, "reported usage response");
      finishEventStream(response, usage ?? null);
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  context.after(() => closeServer(server));
  const address = server.address();
  assert(address && typeof address === "object");
  const baseUrl = `http://127.0.0.1:${address.port}/v1`;
  const harness = createHarness(generateNativeLocalResponse);

  const cases: Array<[string, Record<string, number> | undefined]> = [
    ["usage_missing_real", undefined],
    ["usage_zero_real", { inputTokens: 0, outputTokens: 0, totalTokens: 0 }],
    ["usage_partial_real", { inputTokens: 12, outputTokens: 7 }],
    ["usage_independent_total_real", { inputTokens: 12, outputTokens: 7, totalTokens: 42 }],
    ["usage_empty_real", undefined],
    ["usage_input_only_real", { inputTokens: 12 }],
    ["usage_output_only_real", { outputTokens: 7 }],
    ["usage_total_only_real", { totalTokens: 42 }],
  ];
  for (const [requestId, expectedUsage] of cases) {
    send(harness, request(requestId, baseUrl));
    const result = await waitForPayload(
      harness,
      (payload) => payload.type === "result" && payload.requestId === requestId,
    );
    assert.equal("usage" in result, expectedUsage !== undefined, requestId);
    assert.deepEqual(result.usage, expectedUsage, requestId);
    await new Promise((resolve) => setImmediate(resolve));
  }
  assert.equal(providerRequests, cases.length);
});

test("real SSE cancellation closes the provider and frees the protocol slot for retry", async (context) => {
  let requestCount = 0;
  let resolveFirstClose!: () => void;
  const firstClose = new Promise<void>((resolve) => { resolveFirstClose = resolve; });
  const server = createServer((incoming, response) => {
    incoming.resume();
    incoming.once("end", () => {
      requestCount += 1;
      openEventStream(response);
      if (requestCount === 1) {
        response.once("close", resolveFirstClose);
        writeDelta(response, "partial cancellation text");
      } else {
        writeDelta(response, "retry succeeded");
        finishEventStream(response);
      }
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  context.after(() => closeServer(server));
  const address = server.address();
  assert(address && typeof address === "object");
  const baseUrl = `http://127.0.0.1:${address.port}/v1`;

  let firstGeneration: Promise<Awaited<ReturnType<typeof generateNativeLocalResponse>>> | undefined;
  const harness = createHarness((nativeRequest, signal, onTextDelta) => {
    const generation = generateNativeLocalResponse(nativeRequest, signal, onTextDelta);
    if (nativeRequest.requestId === "cancel_real") firstGeneration = generation;
    return generation;
  });
  send(harness, request("cancel_real", baseUrl));
  await waitForPayload(harness, (payload) => payload.type === "delta");
  await waitFor(() => firstGeneration ? true : undefined);

  const cancelStarted = Date.now();
  send(harness, {
    type: "cancel",
    requestId: "cancel_command",
    targetRequestId: "cancel_real",
  });
  const failure = await waitForPayload(harness, (payload) => payload.code === "cancelled");
  await Promise.race([
    firstClose,
    new Promise((_, reject) => setTimeout(() => reject(new Error("Provider socket did not close")), 1_000)),
  ]);
  assert(Date.now() - cancelStarted < 1_000);
  await assert.rejects(firstGeneration!);
  assert.equal(failure.requestId, "cancel_real");
  await new Promise((resolve) => setTimeout(resolve, 30));
  const firstPayloads = decodedPayloads(harness).filter((payload) => payload.requestId === "cancel_real");
  assert.equal(firstPayloads.filter((payload) => payload.type === "delta").length, 1);
  assert.equal(firstPayloads.some((payload) => payload.type === "result"), false);

  await new Promise((resolve) => setImmediate(resolve));
  send(harness, request("cancel_retry", baseUrl));
  const retry = await waitForPayload(harness, (payload) => payload.type === "result" && payload.requestId === "cancel_retry");
  assert.equal(retry.text, "retry succeeded");
  assert.deepEqual(retry.usage, { inputTokens: 4, outputTokens: 2, totalTokens: 6 });
  assert.equal(requestCount, 2);
});

test("timeout after a real SSE delta closes the provider and permits retry", async (context) => {
  let requestCount = 0;
  let resolveFirstClose!: () => void;
  const firstClose = new Promise<void>((resolve) => { resolveFirstClose = resolve; });
  const server = createServer((incoming, response) => {
    incoming.resume();
    incoming.once("end", () => {
      requestCount += 1;
      openEventStream(response);
      if (requestCount === 1) {
        response.once("close", resolveFirstClose);
        writeDelta(response, "partial timeout text");
      } else {
        writeDelta(response, "timeout retry succeeded");
        finishEventStream(response);
      }
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  context.after(() => closeServer(server));
  const address = server.address();
  assert(address && typeof address === "object");
  const baseUrl = `http://127.0.0.1:${address.port}/v1`;

  let firstGeneration: Promise<Awaited<ReturnType<typeof generateNativeLocalResponse>>> | undefined;
  const harness = createHarness((nativeRequest, signal, onTextDelta) => {
    const generation = generateNativeLocalResponse(nativeRequest, signal, onTextDelta);
    if (nativeRequest.requestId === "timeout_real") firstGeneration = generation;
    return generation;
  });
  send(harness, request("timeout_real", baseUrl, 1_000));
  await waitForPayload(harness, (payload) => payload.type === "delta");
  await waitFor(() => firstGeneration ? true : undefined);
  const failure = await waitForPayload(harness, (payload) => payload.code === "timeout", 1_500);
  await Promise.race([
    firstClose,
    new Promise((_, reject) => setTimeout(() => reject(new Error("Timed out provider socket stayed open")), 1_000)),
  ]);
  await assert.rejects(firstGeneration!);
  assert.equal(failure.requestId, "timeout_real");
  const firstPayloads = decodedPayloads(harness).filter((payload) => payload.requestId === "timeout_real");
  assert.equal(firstPayloads.filter((payload) => payload.type === "delta").length, 1);
  assert.equal(firstPayloads.some((payload) => payload.type === "result"), false);

  await new Promise((resolve) => setImmediate(resolve));
  send(harness, request("timeout_retry", baseUrl));
  const retry = await waitForPayload(harness, (payload) => payload.type === "result" && payload.requestId === "timeout_retry");
  assert.equal(retry.text, "timeout retry succeeded");
  assert.deepEqual(retry.usage, { inputTokens: 4, outputTokens: 2, totalTokens: 6 });
  assert.equal(requestCount, 2);
});

class GatedWritable extends Writable {
  readonly chunks: string[] = [];
  readonly callbacks: Array<() => void> = [];

  constructor() {
    super({ highWaterMark: 1 });
  }

  override _write(chunk: Buffer, _encoding: BufferEncoding, callback: (error?: Error | null) => void) {
    this.chunks.push(chunk.toString("utf8"));
    this.callbacks.push(callback);
  }

  release() {
    this.callbacks.shift()?.();
  }
}

test("protocol backpressures real provider consumption and preserves accepted-delta-result order", async (context) => {
  let providerRequests = 0;
  let finishProvider!: () => void;
  const server = createServer((incoming, response) => {
    incoming.resume();
    incoming.once("end", () => {
      providerRequests += 1;
      openEventStream(response);
      writeDelta(response, "first ");
      finishProvider = () => {
        writeDelta(response, "second");
        finishEventStream(response);
      };
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  context.after(() => closeServer(server));
  const address = server.address();
  assert(address && typeof address === "object");

  const destination = new GatedWritable();
  const writer = new BoundedSerializedJsonLineWriter(
    destination,
    RUNTIME_LIMITS.maxResponseFrameBytes + 1,
  );
  let gateOutput = false;
  const consumedDeltas: string[] = [];
  const harness = createHarness(
    (nativeRequest, signal, onTextDelta) => generateNativeLocalResponse(
      nativeRequest,
      signal,
      async (text) => {
        consumedDeltas.push(text);
        await onTextDelta(text);
      },
    ),
    (output) => gateOutput ? writer.write(output) : undefined,
  );
  gateOutput = true;
  send(harness, request("backpressure", `http://127.0.0.1:${address.port}/v1`));

  await waitFor(() => destination.callbacks.length === 1 ? true : undefined);
  assert.equal(providerRequests, 0, "provider must not start before accepted drains");
  destination.release();
  await waitFor(() => consumedDeltas.length === 1 && destination.callbacks.length === 1 ? true : undefined);
  assert.equal(providerRequests, 1);
  finishProvider();
  await new Promise((resolve) => setTimeout(resolve, 40));
  assert.deepEqual(consumedDeltas, ["first "]);
  assert.equal(decodedPayloads(harness).some((payload) => payload.type === "result"), false);

  destination.release();
  await waitFor(() => consumedDeltas.length === 2 && destination.callbacks.length === 1 ? true : undefined);
  destination.release();
  await waitFor(() => destination.callbacks.length === 1 ? true : undefined);
  destination.release();
  const result = await waitForPayload(harness, (payload) => payload.type === "result");
  assert.equal(result.text, "first second");
  assert.deepEqual(result.usage, { inputTokens: 4, outputTokens: 2, totalTokens: 6 });

  const deliveredPayloads = destination.chunks.map((line) => decodeAuthenticatedResponseFrame(
    harness.sessionKey,
    harness.sessionId,
    JSON.parse(line) as unknown,
  ).payload);
  assert.deepEqual(deliveredPayloads.map((payload) => payload.type), [
    "accepted",
    "delta",
    "delta",
    "result",
  ]);
});

test("closing a backpressured output aborts the real provider without a provider-failure result", async (context) => {
  let resolveProviderClose!: () => void;
  const providerClose = new Promise<void>((resolve) => { resolveProviderClose = resolve; });
  const server = createServer((incoming, response) => {
    incoming.resume();
    incoming.once("end", () => {
      openEventStream(response);
      response.once("close", resolveProviderClose);
      writeDelta(response, "blocked output");
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  context.after(() => closeServer(server));
  const address = server.address();
  assert(address && typeof address === "object");

  const destination = new GatedWritable();
  const writer = new BoundedSerializedJsonLineWriter(
    destination,
    RUNTIME_LIMITS.maxResponseFrameBytes + 1,
  );
  let gateOutput = false;
  let generation: Promise<Awaited<ReturnType<typeof generateNativeLocalResponse>>> | undefined;
  const harness = createHarness(
    (nativeRequest, signal, onTextDelta) => {
      generation = generateNativeLocalResponse(nativeRequest, signal, onTextDelta);
      return generation;
    },
    (output) => gateOutput ? writer.write(output) : undefined,
  );
  gateOutput = true;
  send(harness, request("closed_output", `http://127.0.0.1:${address.port}/v1`));
  await waitFor(() => destination.callbacks.length === 1 ? true : undefined);
  destination.release();
  await waitFor(() => generation && destination.callbacks.length === 1 ? true : undefined);

  destination.destroy(new Error("fixture output closed"));
  await Promise.race([
    assert.rejects(generation!),
    new Promise((_, reject) => setTimeout(() => reject(new Error("Blocked generation did not terminate")), 1_000)),
  ]);
  await Promise.race([
    providerClose,
    new Promise((_, reject) => setTimeout(() => reject(new Error("Provider stayed open after output failure")), 1_000)),
  ]);
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(harness.runtime.isRejected, true);
  const payloads = decodedPayloads(harness);
  assert.equal(payloads.some((payload) => payload.type === "result"), false);
  assert.equal(payloads.some((payload) => payload.code === "provider-failure"), false);
});
