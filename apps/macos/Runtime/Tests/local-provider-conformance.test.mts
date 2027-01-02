import { omitOllamaStatusRoute } from "./support/ollama-status-fixture.ts";
import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { createServer, type ServerResponse } from "node:http";
import { test } from "node:test";
import { generateNativeLocalResponse } from "../mastra-engine";
import { createNativeProviderModel } from "../../../../src/mastra/native-model";
import {
  NATIVE_RUNTIME_PROTOCOL,
  NATIVE_RUNTIME_VERSION,
  NativeRuntimeProtocol,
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
  const requestId = "conformance_auth";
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
  throw new Error("Timed out waiting for conformance state");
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
  response.write("data: " + JSON.stringify({
    id: "conformance-chunk",
    object: "chat.completion.chunk",
    created: 1,
    model: "fixture-model",
    choices: [{ index: 0, delta: { content: text }, finish_reason: null }],
  }) + "\n\n");
}

function finishEventStream(response: ServerResponse) {
  response.write(`data: ${JSON.stringify({
    id: "conformance-chunk",
    object: "chat.completion.chunk",
    created: 1,
    model: "fixture-model",
    choices: [{ index: 0, delta: {}, finish_reason: "stop" }],
    usage: { prompt_tokens: 10, completion_tokens: 5, total_tokens: 15 },
  })}

`);
  response.end("data: [DONE]\n\n");
}

async function closeServer(server: ReturnType<typeof createServer>) {
  server.closeAllConnections();
  await new Promise<void>((resolve, reject) => {
    server.close((error) => error ? reject(error) : resolve());
  });
}

function makeRequest(
  requestId: string,
  baseUrl: string,
  providerKind: "litellm" | "llamacpp" | "ollama" | "openai" | "openrouter" | "custom" = "litellm",
  timeoutMs = 5_000,
) {
  return {
    type: "generate",
    requestId,
    prompt: "Respond for conformance validation.",
    history: [],
    provider: {
      kind: providerKind,
      providerId: `${providerKind}-provider`,
      modelId: "fixture-conformance-model",
      baseUrl,
      apiKey: "secret-fixture-key-12345",
    },
    timeoutMs,
    maxOutputTokens: 128,
  };
}

test("LiteLLM-compatible fixture: HTTP 413 maps safely to provider-context-exceeded", async (context) => {
  const SECRET_FIXTURE_MARKER = "FIXTURE_LEAK_SECRET_HTTP413_xyz987";
  const server = createServer((incoming, response) => {
    incoming.resume();
    incoming.once("end", () => {
      response.writeHead(413, { "content-type": "application/json" });
      response.end(JSON.stringify({
        error: {
          message: `Internal prompt too large: ${SECRET_FIXTURE_MARKER}`,
          type: "invalid_request_error",
        },
      }));
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  context.after(() => closeServer(server));
  const address = server.address();
  assert(address && typeof address === "object");
  const baseUrl = `http://127.0.0.1:${address.port}/v1`;

  const harness = createHarness(generateNativeLocalResponse);
  send(harness, makeRequest("conf_413_litellm", baseUrl, "litellm"));

  const failure = await waitForPayload(
    harness,
    (p) => p.type === "failure" && p.requestId === "conf_413_litellm",
  );
  assert.equal(failure.code, "provider-context-exceeded");
  assert.equal(
    failure.message,
    "The request exceeded this model's context window. Reduce the prompt or attached context, or increase the model's configured context limit.",
  );

  // Negative assertion: no secret marker in any output frame
  const serialized = JSON.stringify(harness.outputs);
  assert.equal(serialized.includes(SECRET_FIXTURE_MARKER), false, "Fixture secret must not leak in diagnostic frames");
});

test("all four compatible SSE errors keep a matching synthetic API key out of decoded failures", async context => {
  const cases = [
    { kind: "ollama", key: "server_error", code: "provider-unavailable" },
    { kind: "llamacpp", key: "model_not_found", code: "provider-model-unavailable" },
    { kind: "litellm", key: "rate_limit_exceeded", code: "provider-rate-limited" },
    { kind: "custom", key: "authentication_error", code: "provider-authentication" },
  ] as const;
  let requests = 0;
  const server = createServer((incoming, response) => {
    if (omitOllamaStatusRoute(incoming, response)) return;
    const fixture = cases[requests++];
    assert(fixture);
    assert.ok(["/v1/chat/completions", "/api/chat"].includes(incoming.url ?? ""), String(incoming.url));
    assert.equal(incoming.headers.authorization, `Bearer ${fixture.key}`);
    incoming.resume();
    incoming.once("end", () => {
      openEventStream(response);
      response.end(`data: ${JSON.stringify({ error: { code: fixture.key,
        message: `Private provider body and key: ${fixture.key}` } })}\n\n`);
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => closeServer(server));
  const address = server.address(); assert(address && typeof address === "object");
  const harness = createHarness(generateNativeLocalResponse);
  for (const fixture of cases) {
    const requestId = `sse_${fixture.kind}`;
    const request = makeRequest(requestId, `http://127.0.0.1:${address.port}/v1`, fixture.kind);
    send(harness, { ...request, provider: { ...request.provider, apiKey: fixture.key } });
    const failure = await waitForPayload(harness,
      payload => payload.type === "failure" && payload.requestId === requestId);
    assert.equal(failure.code, fixture.code);
    assert.equal(JSON.stringify(failure).includes(fixture.key), false,
      `${fixture.kind} decoded failure leaked its API key`);
  }
  assert.equal(requests, cases.length);
});

test("429 Retry-After reaches decoded failures only as bounded seconds", async context => {
  const cases = [
    { header: "120", expected: 120 },
    { header: new Date(Date.now() + 60_000).toUTCString(), expected: "date" },
    { header: "120 private-provider-key", expected: undefined },
    { header: "999999", expected: undefined },
  ] as const;
  let requests = 0;
  const server = createServer((incoming, response) => {
    const fixture = cases[requests++]; assert(fixture);
    incoming.resume(); incoming.once("end", () => {
      response.writeHead(429, { "content-type": "application/json", "retry-after": fixture.header });
      response.end(JSON.stringify({ error: { code: "rate_limit_exceeded", message: `Private: ${fixture.header}` } }));
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => closeServer(server));
  const address = server.address(); assert(address && typeof address === "object");
  const harness = createHarness(generateNativeLocalResponse);
  for (const [index, fixture] of cases.entries()) {
    const requestId = `retry_after_${index}`;
    send(harness, makeRequest(requestId, `http://127.0.0.1:${address.port}/v1`));
    const failure = await waitForPayload(harness,
      payload => payload.type === "failure" && payload.requestId === requestId);
    assert.equal(failure.code, "provider-rate-limited");
    assert.equal(failure.httpStatus, 429);
    if (fixture.expected === "date") assert(Number(failure.retryAfterSeconds) >= 58 && Number(failure.retryAfterSeconds) <= 60);
    else assert.equal(failure.retryAfterSeconds, fixture.expected);
    if (fixture.expected !== 120) assert.equal(JSON.stringify(failure).includes(fixture.header), false);
  }
  assert.equal(requests, cases.length);
});

test("serializer-derived LiteLLM HTTP 400 settles context before a fixed failure", async context => {
  const marker = "synthetic private gateway token counts";
  let posts = 0;
  const server = createServer((incoming, response) => {
    incoming.resume(); incoming.on("end", () => {
      posts += 1;
      response.writeHead(400, { "content-type": "application/json" });
      response.end(JSON.stringify({ error: { type: "invalid_request_error", param: "messages", code: "400",
        message: `litellm.ContextWindowExceededError: litellm.BadRequestError: Context length exceeded: the context guard cannot safely fit ${marker}` } }));
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(() => closeServer(server));
  const address = server.address(); assert(address && typeof address === "object");
  const events: string[] = [];
  const generate: NativeGenerate = (request, signal, onText, workspace, browser, progress, settled, witness) =>
    generateNativeLocalResponse(request, signal, onText, workspace, browser, progress,
      async (charges, cleanup) => { events.push("settled"); await settled(charges, cleanup); }, witness);
  let observedHarness: Harness | undefined = undefined;
  const harness = createHarness(generate, frame => {
    if (!observedHarness || frame.type !== "response") return;
    const payload = decodeAuthenticatedResponseFrame(observedHarness.sessionKey,
      observedHarness.sessionId, frame).payload;
    if (payload.type === "failure" && payload.requestId === "serializer_context_400") events.push("failure");
  });
  observedHarness = harness;
  send(harness, { ...makeRequest("serializer_context_400", `http://127.0.0.1:${address.port}/v1`),
    contextPolicy: { version: 1, capacityTokens: 131_072, capacityProvenance: "manual",
      outputReserveTokens: 128, accountingPolicy: "estimated-openai-compatible-body-v1" } });
  const failure = await waitForPayload(harness,
    payload => payload.type === "failure" && payload.requestId === "serializer_context_400");
  assert.equal(failure.code, "provider-context-exceeded");
  assert.equal(failure.message, "The request exceeded this model's context window. Reduce the prompt or attached context, or increase the model's configured context limit.");
  assert.deepEqual(events, ["settled", "failure"]);
  assert.equal(posts, 1);
  assert(!JSON.stringify(harness.outputs).includes(marker));
});

test("llama.cpp-compatible fixture: HTTP 400 with allowlisted structural code maps to provider-context-exceeded", async () => {
  const SECRET_CAUSE_MARKER = "FIXTURE_SECRET_LLAMACPP_CAUSE_abc";
  const harness = createHarness(async () => {
    const error = new Error(`llama.cpp internal context overflow: ${SECRET_CAUSE_MARKER}`);
    Object.defineProperty(error, "statusCode", { value: 400, enumerable: true, configurable: true });
    Object.defineProperty(error, "code", { value: "context_length_exceeded", enumerable: true, configurable: true });
    throw error;
  });

  send(harness, makeRequest("conf_400_llamacpp", "http://127.0.0.1:9999/v1", "llamacpp"));

  const failure = await waitForPayload(
    harness,
    (p) => p.type === "failure" && p.requestId === "conf_400_llamacpp",
  );
  assert.equal(failure.code, "provider-context-exceeded");
  assert.equal(
    failure.message,
    "The request exceeded this model's context window. Reduce the prompt or attached context, or increase the model's configured context limit.",
  );

  const serialized = JSON.stringify(harness.outputs);
  assert.equal(serialized.includes(SECRET_CAUSE_MARKER), false, "Cause secret must not leak");
});

test("Ollama OpenAI-compatible fixture: HTTP 422 with allowlisted structural type maps to provider-context-exceeded", async () => {
  const harness = createHarness(async () => {
    const error = new Error("prompt token length exceeds max allowable sequence length");
    Object.defineProperty(error, "statusCode", { value: 422, enumerable: true, configurable: true });
    Object.defineProperty(error, "type", { value: "prompt_too_long", enumerable: true, configurable: true });
    throw error;
  });

  send(harness, makeRequest("conf_422_ollama", "http://127.0.0.1:9999/v1", "ollama"));

  const failure = await waitForPayload(
    harness,
    (p) => p.type === "failure" && p.requestId === "conf_422_ollama",
  );
  assert.equal(failure.code, "provider-context-exceeded");
  assert.equal(
    failure.message,
    "The request exceeded this model's context window. Reduce the prompt or attached context, or increase the model's configured context limit.",
  );
});

test("generic OpenAI-compatible fixture: HTTP 400 without allowlisted structural code remains provider-request-rejected", async () => {
  const SECRET_REJECT_MARKER = "FIXTURE_SECRET_GENERIC_BAD_REQUEST_400";
  const harness = createHarness(async () => {
    const error = new Error(`Bad request: invalid schema or parameters ${SECRET_REJECT_MARKER}`);
    Object.defineProperty(error, "statusCode", { value: 400, enumerable: true, configurable: true });
    Object.defineProperty(error, "code", { value: "invalid_parameter", enumerable: true, configurable: true });
    throw error;
  });

  send(harness, makeRequest("conf_400_generic", "http://127.0.0.1:9999/v1", "custom"));

  const failure = await waitForPayload(
    harness,
    (p) => p.type === "failure" && p.requestId === "conf_400_generic",
  );
  assert.equal(failure.code, "provider-request-rejected");
  assert.equal(
    failure.message,
    "The model server rejected the request. Check the selected model and its support for the requested tools or images.",
  );

  const serialized = JSON.stringify(harness.outputs);
  assert.equal(serialized.includes(SECRET_REJECT_MARKER), false, "Reject marker must not leak");
});

test("Nested cause chain: structured code inside bounded cause chain is recognized", async () => {
  const harness = createHarness(async () => {
    const innerCause = { code: "max_context_length_exceeded" };
    const middleError = new Error("Middle proxy error");
    Object.defineProperty(middleError, "cause", { value: innerCause, enumerable: true, configurable: true });
    const outerError = new Error("Outer gateway error");
    Object.defineProperty(outerError, "statusCode", { value: 400, enumerable: true, configurable: true });
    Object.defineProperty(outerError, "cause", { value: middleError, enumerable: true, configurable: true });
    throw outerError;
  });

  send(harness, makeRequest("conf_nested_cause", "http://127.0.0.1:9999/v1"));

  const failure = await waitForPayload(
    harness,
    (p) => p.type === "failure" && p.requestId === "conf_nested_cause",
  );
  assert.equal(failure.code, "provider-context-exceeded");
  assert.equal(
    failure.message,
    "The request exceeded this model's context window. Reduce the prompt or attached context, or increase the model's configured context limit.",
  );
});

test("Partial text deltas followed by context overflow failure emits deltas and then fixed diagnostic", async (context) => {
  const SECRET_OVERFLOW_MARKER = "FIXTURE_SECRET_MIDSTREAM_OVERFLOW";
  const server = createServer((incoming, response) => {
    incoming.resume();
    incoming.once("end", () => {
      openEventStream(response);
      writeDelta(response, "Beginning of partial stream. ");
      // Simulate socket reset/error mid-stream after deltas
      setTimeout(() => {
        response.destroy(new Error(`Mid-stream connection reset: ${SECRET_OVERFLOW_MARKER}`));
      }, 50);
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  context.after(() => closeServer(server));
  const address = server.address();
  assert(address && typeof address === "object");
  const baseUrl = `http://127.0.0.1:${address.port}/v1`;

  const harness = createHarness(generateNativeLocalResponse);
  send(harness, makeRequest("conf_partial_stream", baseUrl));

  // Verify delta was received first
  const delta = await waitForPayload(
    harness,
    (p) => p.type === "delta" && p.requestId === "conf_partial_stream",
  );
  assert.equal(delta.text, "Beginning of partial stream. ");

  // Verify failure frame followed delta, with fixed safe code
  const failure = await waitForPayload(
    harness,
    (p) => p.type === "failure" && p.requestId === "conf_partial_stream",
  );
  assert.equal(typeof failure.code, "string");
  assert.notEqual(failure.code, "");
  assert.equal(typeof failure.message, "string");

  // No result frame emitted
  const results = decodedPayloads(harness).filter((p) => p.type === "result" && p.requestId === "conf_partial_stream");
  assert.equal(results.length, 0);

  // No secret leak
  const serialized = JSON.stringify(harness.outputs);
  assert.equal(serialized.includes(SECRET_OVERFLOW_MARKER), false, "Mid-stream error secret must not leak");
});

test("Cancellation closes each provider socket and only an explicit retry sends again", async context => {
  for (const kind of ["ollama", "llamacpp", "litellm", "custom"] as const) {
    let requests = 0;
    let resolveSocketClose!: () => void;
    const socketClose = new Promise<void>(resolve => { resolveSocketClose = resolve; });
    const server = createServer((incoming, response) => {
      if (omitOllamaStatusRoute(incoming, response)) return;
      incoming.resume(); incoming.once("end", () => {
        requests += 1;
        openEventStream(response);
        if (requests === 1) {
          response.once("close", resolveSocketClose);
          writeDelta(response, "Partial text before cancel");
        } else {
          writeDelta(response, "Explicit retry succeeded");
          finishEventStream(response);
        }
      });
    });
    await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
    context.after(() => closeServer(server));
    const address = server.address(); assert(address && typeof address === "object");
    const baseUrl = `http://127.0.0.1:${address.port}/v1`;
    const harness = createHarness(generateNativeLocalResponse);
    const requestId = `conf_cancel_${kind}`;
    send(harness, makeRequest(requestId, baseUrl, kind));
    await waitForPayload(harness, p => p.type === "delta" && p.requestId === requestId);
    send(harness, { type: "cancel", requestId: `cmd_cancel_${kind}`, targetRequestId: requestId });
    const failure = await waitForPayload(harness, p => p.code === "cancelled" && p.requestId === requestId);
    assert.equal(failure.code, "cancelled");
    await Promise.race([socketClose,
      new Promise((_, reject) => setTimeout(() => reject(new Error(`${kind} socket did not close upon cancel`)), 1_000))]);
    await new Promise(resolve => setTimeout(resolve, 100));
    assert.equal(requests, 1, `${kind} must not retry automatically after Stop`);
    const retryId = `conf_retry_${kind}`;
    send(harness, makeRequest(retryId, baseUrl, kind));
    const result = await waitForPayload(harness, p => p.type === "result" && p.requestId === retryId);
    assert.equal(result.text, "Explicit retry succeeded");
    assert.equal(requests, 2, `${kind} sends only after the explicit retry`);
  }
});

test("six native compatible routes stream, Stop, Retry, and report bounded capability failures through loopback", async context => {
  const rejected = [
    { status: 401, code: "authentication_error", expected: "provider-authentication" },
    { status: 403, code: "authentication_error", expected: "provider-authentication" },
    { status: 429, code: "rate_limit_exceeded", expected: "provider-rate-limited" },
    { status: 404, code: "model_not_found", expected: "provider-model-unavailable" },
    { status: 413, code: "context_length_exceeded", expected: "provider-context-exceeded" },
    { status: 400, code: "invalid_tool_schema", param: "tools", expected: "provider-tool-schema-rejected" },
    { status: 400, code: "unsupported_image", type: "unsupported_image", expected: "provider-request-rejected" },
  ] as const;
  const cases = [
    { kind: "ollama", endpoint: undefined }, { kind: "llamacpp", endpoint: undefined },
    { kind: "litellm", endpoint: undefined }, { kind: "custom", endpoint: undefined },
    { kind: "openai", endpoint: "https://api.openai.com/v1" },
    { kind: "openrouter", endpoint: "https://openrouter.ai/api/v1" },
  ] as const;
  for (const { kind, endpoint } of cases) {
    let posts = 0;
    let closeFirst!: () => void;
    const firstClosed = new Promise<void>(resolve => { closeFirst = resolve; });
    const server = createServer((incoming, response) => {
      assert.ok(["/v1/chat/completions", "/api/chat"].includes(incoming.url ?? ""), String(incoming.url));
      assert.equal(incoming.headers.authorization, "Bearer secret-fixture-key-12345");
      assert.equal(incoming.socket.remoteAddress, "127.0.0.1");
      incoming.resume(); incoming.once("end", () => {
        posts++;
        const failure = rejected[posts - 3];
        if (failure) {
          response.writeHead(failure.status, { "content-type": "application/json",
            ...(failure.status === 429 ? { "retry-after": "120" } : {}) });
          response.end(JSON.stringify({ error: { code: failure.code,
            ...( "param" in failure ? { param: failure.param } : {}),
            ...( "type" in failure ? { type: failure.type } : {}),
            message: "PRIVATE_SIX_ROUTE_FIXTURE_BODY_325" } }));
          return;
        }
        if (posts === 10) {
          openEventStream(response);
          writeDelta(response, "Partial before socket drop");
          setTimeout(() => response.destroy(), 20);
          return;
        }
        if (posts === 11) {
          openEventStream(response);
          response.end("data: {malformed chunk}\n\n");
          return;
        }
        openEventStream(response);
        writeDelta(response, posts === 1 ? "Partial before Stop" : "Explicit Retry succeeded");
        if (posts === 1) response.once("close", closeFirst);
        else finishEventStream(response);
      });
    });
    await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
    context.after(() => closeServer(server));
    const address = server.address(); assert(address && typeof address === "object");
    const loopback = `http://127.0.0.1:${address.port}/v1`;
    const baseUrl = endpoint ?? loopback;
    const generate: NativeGenerate = async (request, signal, onText) => {
      const path = kind === "ollama" ? "/api/chat" : "/v1/chat/completions";
      const expectedTarget = kind === "ollama" ? baseUrl.replace(/\/v1$/, "") + path : `${baseUrl}/chat/completions`;
      const transport: typeof fetch = (input, init) => {
        assert.equal(String(input), expectedTarget);
        assert.equal(init?.redirect, "error");
        return fetch(`${loopback.replace(/\/v1$/, "")}${path}`, init);
      };
      const model = createNativeProviderModel(request.provider, { transport });
      const result = await model.doStream({ prompt: [{ role: "user", content: [{ type: "text", text: request.prompt }] }],
        abortSignal: signal, maxOutputTokens: request.maxOutputTokens });
      const reader = result.stream.getReader();
      let text = "";
      let finishReason = "";
      try {
        for (;;) {
          const next = await reader.read();
          if (next.done) break;
          if (next.value.type === "text-delta") { text += next.value.delta; await onText(next.value.delta); }
          if (next.value.type === "error") throw next.value.error;
          if (next.value.type === "finish") finishReason = next.value.finishReason.unified;
        }
      } finally { reader.releaseLock(); }
      return { text, finishReason };
    };
    const harness = createHarness(generate);
    const stopId = `six_stop_${kind}`;
    send(harness, makeRequest(stopId, baseUrl, kind));
    assert.equal((await waitForPayload(harness, value => value.type === "delta" && value.requestId === stopId)).text,
      "Partial before Stop");
    send(harness, { type: "cancel", requestId: `six_stop_cmd_${kind}`, targetRequestId: stopId });
    assert.equal((await waitForPayload(harness, value => value.type === "failure" && value.requestId === stopId)).code,
      "cancelled");
    await Promise.race([firstClosed,
      new Promise((_, reject) => setTimeout(() => reject(new Error(`${kind} Stop did not close loopback socket`)), 1_000))]);
    assert.equal(posts, 1, `${kind} did not retry after Stop`);
    const retryId = `six_retry_${kind}`;
    send(harness, makeRequest(retryId, baseUrl, kind));
    assert.equal((await waitForPayload(harness, value => value.type === "result" && value.requestId === retryId)).text,
      "Explicit Retry succeeded");
    assert.equal(posts, 2);
    for (const [index, expected] of rejected.entries()) {
      const failureId = `six_failure_${kind}_${index}`;
      send(harness, makeRequest(failureId, baseUrl, kind));
      const failure = await waitForPayload(harness, value => value.type === "failure" && value.requestId === failureId);
      assert.equal(failure.code, expected.expected, `${kind} ${expected.status} diagnostic`);
      assert.equal(failure.httpStatus, expected.status);
      assert.equal(failure.providerCode, index < 5 ? expected.code : undefined);
      assert.equal(failure.retryAfterSeconds, expected.status === 429 ? 120 : undefined);
      assert.equal(posts, 3 + index, `${kind} did not retry the failure automatically`);
      assert.equal(decodedPayloads(harness).some(value => ["tool-call", "browser-tool-call", "memory-tool-call"].includes(String(value.type))), false);
      assert.equal(JSON.stringify(harness.outputs).includes("PRIVATE_SIX_ROUTE_FIXTURE_BODY_325"), false);
      assert.equal(JSON.stringify(harness.outputs).includes("secret-fixture-key-12345"), false);
    }
    const dropId = `six_drop_${kind}`;
    send(harness, makeRequest(dropId, baseUrl, kind));
    assert.equal((await waitForPayload(harness, value => value.type === "delta" && value.requestId === dropId)).text,
      "Partial before socket drop");
    const dropped = await waitForPayload(harness, value => value.type === "failure" && value.requestId === dropId);
    assert.equal(dropped.code, "provider-unreachable");
    assert.equal(posts, 10);
    const malformedId = `six_malformed_${kind}`;
    send(harness, makeRequest(malformedId, baseUrl, kind));
    const malformed = await waitForPayload(harness, value => value.type === "failure" && value.requestId === malformedId);
    assert.equal(malformed.code, "provider-response-invalid");
    assert.equal(posts, 11);
    harness.runtime.close();
  }
});

test("Timeout closes the provider socket", async (context) => {
  let resolveSocketClose!: () => void;
  const socketClose = new Promise<void>((resolve) => { resolveSocketClose = resolve; });

  const server = createServer((incoming, response) => {
    incoming.resume();
    incoming.once("end", () => {
      response.once("close", resolveSocketClose);
      openEventStream(response);
      writeDelta(response, "Waiting chunk");
      // Do not close or write further, forcing timeout
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  context.after(() => closeServer(server));
  const address = server.address();
  assert(address && typeof address === "object");
  const baseUrl = `http://127.0.0.1:${address.port}/v1`;

  const harness = createHarness(generateNativeLocalResponse);
  send(harness, makeRequest("conf_timeout", baseUrl, "litellm", 1_000));

  await waitForPayload(harness, (p) => p.type === "delta" && p.requestId === "conf_timeout");

  const failure = await waitForPayload(harness, (p) => p.code === "timeout" && p.requestId === "conf_timeout", 2_500);
  assert.equal(failure.code, "timeout");

  await Promise.race([
    socketClose,
    new Promise((_, reject) => setTimeout(() => reject(new Error("Socket did not close upon timeout")), 1_000)),
  ]);
});

test("Subsequent request succeeds after provider failure", async (context) => {
  for (const kind of ["ollama", "llamacpp", "litellm", "custom"] as const) {
    let requests = 0;
    const server = createServer((incoming, response) => {
    if (omitOllamaStatusRoute(incoming, response)) return;
      incoming.resume(); incoming.once("end", () => {
        requests += 1;
        if (requests === 1) {
          response.writeHead(413, { "content-type": "application/json" });
          response.end(JSON.stringify({ error: { message: "Over context limit" } }));
        } else {
          openEventStream(response);
          writeDelta(response, "Subsequent recovery successful");
          finishEventStream(response);
        }
      });
    });
    await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
    context.after(() => closeServer(server));
    const address = server.address(); assert(address && typeof address === "object");
    const baseUrl = `http://127.0.0.1:${address.port}/v1`;
    const harness = createHarness(generateNativeLocalResponse);
    const firstId = `req_fail_${kind}`;
    send(harness, makeRequest(firstId, baseUrl, kind));
    const failure = await waitForPayload(harness, p => p.type === "failure" && p.requestId === firstId);
    assert.equal(failure.code, "provider-context-exceeded");
    assert.equal(requests, 1, `${kind} must not retry a rejected request automatically`);
    const nextId = `req_recover_${kind}`;
    send(harness, makeRequest(nextId, baseUrl, kind));
    const result = await waitForPayload(harness, p => p.type === "result" && p.requestId === nextId);
    assert.equal(result.text, "Subsequent recovery successful");
    assert.equal(requests, 2, `${kind} sends only after the explicit next request`);
  }
});

test("Workspace tool execution is never retried automatically on model rejection", async () => {
  let executeCallCount = 0;
  let generateCallCount = 0;

  const harness = createHarness(async (request, _signal, _delta, execute) => {
    generateCallCount += 1;
    if (request.requestId === "req_workspace_failure") {
      // 1. Invoke native workspace callback through production protocol path
      executeCallCount += 1;
      const toolResult = await execute({
        callId: "provider-call-1",
        grantId: request.workspace!.grantId,
        toolName: "listDirectory",
        arguments: { path: "." },
      });
      assert.equal(toolResult.success, true);

      // 2. Model rejection after tool execution (e.g. 413 context exceeded)
      const error = new Error("Model refused context size after tool execution");
      Object.defineProperty(error, "statusCode", { value: 413, enumerable: true, configurable: true });
      throw error;
    }

    if (request.requestId === "req_workspace_recovery") {
      const text = "Recovery response without re-executing tool";
      await _delta(text);
      return { text, finishReason: "stop" };
    }

    throw new Error(`Unexpected request ${request.requestId}`);
  });

  const requestPayload = {
    ...makeRequest("req_workspace_failure", "http://127.0.0.1:9999/v1"),
    workspace: {
      version: 1 as const,
      grantId: "12345678-1234-1234-1234-123456789abc",
      tools: ["listDirectory" as const],
    },
  };

  // Dispatch initial request
  send(harness, requestPayload);

  // Observable verification 1: Tool-call frame received from protocol
  const call = await waitForPayload(
    harness,
    (p) => p.type === "tool-call" && p.requestId === "req_workspace_failure",
  );
  assert.equal(call.toolName, "listDirectory");
  assert.equal(call.grantId, requestPayload.workspace.grantId);

  // Client responds with valid tool-result frame through production wire protocol
  send(harness, {
    type: "tool-result",
    requestId: call.requestId,
    callId: call.callId,
    grantId: call.grantId,
    success: true,
    output: JSON.stringify({ entries: [{ name: "project.swift", type: "file" }] }),
  });

  // Observable verification 2: Model rejection arrives as context-exceeded failure
  const failure = await waitForPayload(
    harness,
    (p) => p.type === "failure" && p.requestId === "req_workspace_failure",
  );
  assert.equal(failure.code, "provider-context-exceeded");

  // Observable verification 3: Exact counts immediately after failure
  // Tool executed exactly once; failed model request was not automatically retried
  assert.equal(executeCallCount, 1);
  assert.equal(generateCallCount, 1);

  // Observable verification 4: Independent next request succeeds without replaying tool execution
  const recoveryPayload = {
    ...makeRequest("req_workspace_recovery", "http://127.0.0.1:9999/v1"),
    workspace: requestPayload.workspace,
  };
  send(harness, recoveryPayload);

  const recoveryResult = await waitForPayload(
    harness,
    (p) => p.type === "result" && p.requestId === "req_workspace_recovery",
  );
  assert.equal(recoveryResult.text, "Recovery response without re-executing tool");

  // Observable verification 5: Verify exact counts after independent next request
  assert.equal(generateCallCount, 2);
  assert.equal(executeCallCount, 1);

  // Observable verification 6: Attempting to replay the failed request is rejected by protocol
  send(harness, requestPayload);
  const replayFailure = await waitFor(
    () => decodedPayloads(harness).filter(
      (p) => p.type === "failure" && p.requestId === "req_workspace_failure",
    )[1],
  );
  assert.equal(replayFailure.code, "replayed-request");
  assert.equal(generateCallCount, 2);
  assert.equal(executeCallCount, 1);
});

test("protocol suppresses late delta and result callbacks after cancellation", async () => {
  let generateAttemptedLateDelta = false;
  let generateAttemptedLateResult = false;
  let resolveAbortObserved: (() => void) | undefined;
  const abortObserved = new Promise<void>((resolve) => {
    resolveAbortObserved = resolve;
  });

  const harness = createHarness(async (request, signal, onTextDelta) => {
    // 1. Emit an initial valid delta before cancellation
    await onTextDelta("Initial delta before abort");

    // 2. Wait until client cancels the request
    await new Promise<void>((resolve) => {
      if (signal.aborted) {
        resolve();
        return;
      }
      signal.addEventListener("abort", () => resolve(), { once: true });
    });

    resolveAbortObserved?.();

    // 3. Deliberately attempt late delta and result calls after abort
    generateAttemptedLateDelta = true;
    await onTextDelta("LATE_DELTA_AFTER_ABORT");

    generateAttemptedLateResult = true;
    return {
      text: "LATE_RESULT_AFTER_ABORT",
      finishReason: "stop",
      usage: { promptTokens: 10, completionTokens: 5, totalTokens: 15 },
    };
  });

  const requestId = "req_late_delta_test";
  send(harness, makeRequest(requestId, "http://127.0.0.1:9999/v1"));

  // Wait for initial delta
  await waitForPayload(
    harness,
    (p) => p.type === "delta" && p.requestId === requestId,
  );

  // Send cancellation
  send(harness, {
    type: "cancel",
    requestId: "cancel_req_late_delta",
    targetRequestId: requestId,
  });

  // Verify protocol emits failure with code cancelled
  const failure = await waitForPayload(
    harness,
    (p) => p.type === "failure" && p.requestId === requestId,
  );
  assert.equal(failure.code, "cancelled");

  // Wait for generator to actually attempt its late delta and late result
  await abortObserved;
  // Bounded settling pause
  await new Promise((r) => setTimeout(r, 40));

  assert.equal(generateAttemptedLateDelta, true, "Generator must have attempted late delta");
  assert.equal(generateAttemptedLateResult, true, "Generator must have attempted late result");

  // Inspect all captured output frames for requestId
  const outputs = decodedPayloads(harness).filter((p) => p.requestId === requestId);

  // Exactly 1 delta ("Initial delta before abort") and 1 failure ("cancelled")
  const deltas = outputs.filter((p) => p.type === "delta");
  assert.equal(deltas.length, 1, "Must not emit any late deltas after cancellation");
  assert.equal(deltas[0].text, "Initial delta before abort");

  const results = outputs.filter((p) => p.type === "result");
  assert.equal(results.length, 0, "Must not emit result frame after cancellation");

  // Close harness
  harness.runtime.close();
  assert.equal(harness.runtime.isRejected, true);
});
