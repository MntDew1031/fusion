import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { test } from "node:test";
import {
  NativeRuntimeProtocol, RUNTIME_LIMITS, NATIVE_RUNTIME_PROTOCOL, NATIVE_RUNTIME_VERSION,
  createAuthenticatedRequestFrame, createAuthenticationProof, decodeAuthenticatedResponseFrame,
  deriveSessionKey, type GenerateRequest, type NativeGenerate, type RuntimeOutput,
} from "../protocol";

const policy = {
  version: 1 as const, capacityTokens: 131_072, capacityProvenance: "manual" as const,
  outputReserveTokens: 8_192, accountingPolicy: "estimated-openai-compatible-body-v1" as const,
};

function harness(generate: NativeGenerate) {
  const secret = randomBytes(32);
  const outputs: RuntimeOutput[] = [];
  const runtime = new NativeRuntimeProtocol(secret, generate, output => { outputs.push(output); });
  runtime.start();
  const nonce = randomBytes(32).toString("base64url");
  const challenge = outputs[0];
  assert.equal(challenge?.type, "challenge");
  runtime.receive(JSON.stringify({ protocol: NATIVE_RUNTIME_PROTOCOL, version: NATIVE_RUNTIME_VERSION,
    type: "authenticate", requestId: "auth_1", clientNonce: nonce,
    proof: createAuthenticationProof(secret, "auth_1", String(challenge.childNonce), nonce) }));
  const key = deriveSessionKey(secret, String(challenge.childNonce), nonce);
  const ready = outputs[1];
  assert.equal(ready?.type, "response");
  const sessionId = String(ready.sessionId);
  assert.equal(decodeAuthenticatedResponseFrame(key, sessionId, ready).payload.type, "ready");
  let sequence = 0;
  return {
    runtime,
    send(payload: Record<string, unknown>) {
      const frame = createAuthenticatedRequestFrame(key, sessionId, ++sequence, payload);
      runtime.receive(JSON.stringify(frame));
      return Buffer.byteLength(JSON.stringify(frame), "utf8");
    },
    payloads() {
      return outputs.filter(output => output.type === "response")
        .map(output => decodeAuthenticatedResponseFrame(key, sessionId, output).payload);
    },
  };
}

function request(overrides: Partial<GenerateRequest> = {}): GenerateRequest {
  return { type: "generate", requestId: "large_1", prompt: "Synthetic capacity fixture", history: [],
    provider: { kind: "litellm", providerId: "litellm", modelId: "fixture-model",
      baseUrl: "http://127.0.0.1:11434/v1" }, timeoutMs: 600_000, maxOutputTokens: 8_192,
    contextPolicy: policy, ...overrides };
}

test("context-policy chat permits a finite ten-minute deadline and Stop still aborts", async t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  let aborted = false;
  const run = harness(async (_request, signal, _delta, _workspace, _browser, _progress, settled) => {
    await new Promise<void>(resolve => signal.addEventListener("abort", () => {
      aborted = true; resolve();
    }, { once: true }));
    await settled?.([], true);
    throw signal.reason;
  });
  try {
    run.send(request());
    await Promise.resolve();
    assert(run.payloads().some(payload => payload.type === "accepted"), "large chat must reach generation");
    t.mock.timers.tick(120_001);
    await new Promise<void>(resolve => setImmediate(resolve));
    assert.equal(aborted, false, "large prefill must survive the old 120-second ceiling");
    run.send({ type: "cancel", requestId: "stop_1", targetRequestId: "large_1" });
    await new Promise<void>(resolve => setImmediate(resolve));
    assert.equal(aborted, true);
    assert(run.payloads().some(payload => payload.type === "cancel-acknowledged" && payload.accepted === true));
    assert(run.payloads().some(payload => payload.type === "failure" && payload.code === "cancelled"));
  } finally { run.runtime.close(); }
});

test("context-policy deadline expires at ten minutes", async t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  let aborted = false;
  const run = harness(async (_request, signal, _delta, _workspace, _browser, _progress, settled) => {
    await new Promise<void>(resolve => signal.addEventListener("abort", () => {
      aborted = true; resolve();
    }, { once: true }));
    await settled?.([], true);
    throw signal.reason;
  });
  try {
    run.send(request());
    assert(run.payloads().some(payload => payload.type === "accepted"));
    t.mock.timers.tick(599_999);
    await new Promise<void>(resolve => setImmediate(resolve));
    assert.equal(aborted, false);
    t.mock.timers.tick(1);
    await new Promise<void>(resolve => setImmediate(resolve));
    assert.equal(aborted, true);
    assert(run.payloads().some(payload => payload.type === "failure" && payload.code === "timeout"));
  } finally { run.runtime.close(); }
});

test("ordinary chat retains the 120-second bound", async () => {
  let called = false;
  const run = harness(async () => { called = true; return { text: "" }; });
  try {
    run.send(request({ contextPolicy: undefined, timeoutMs: 120_001 }));
    assert.equal(called, false);
    assert(run.payloads().some(payload => payload.type === "failure" && payload.code === "invalid-request"));
  } finally { run.runtime.close(); }
});

test("context-policy timeout expansion requires a valid policy and remains capped", () => {
  for (const candidate of [
    request({ timeoutMs: 600_001 }),
    { ...request(), contextPolicy: { ...policy, unexpected: true } },
  ]) {
    let called = false;
    const run = harness(async () => { called = true; return { text: "" }; });
    try {
      run.send(candidate);
      assert.equal(called, false);
      assert(run.payloads().some(payload => payload.type === "failure" && payload.code === "invalid-request"));
    } finally { run.runtime.close(); }
  }
});

test("40k and near-budget context frames fit while 61 history messages still refuse", async () => {
  const history = Array.from({ length: 60 }, (_, index) => ({ role: (index % 2 ? "assistant" : "user") as "assistant" | "user", content: "x".repeat(6_200) }));
  for (const totalBytes of [160_000, 372_000]) {
    let called = false;
    const run = harness(async (actual, _signal, onTextDelta) => {
      called = true; assert.equal(actual.history.length, 60);
      await onTextDelta("ok");
      return { text: "ok", finishReason: "stop" };
    });
    try {
      const messages = history.map(message => ({ ...message, content: "x".repeat(Math.floor(totalBytes / 60)) }));
      const frameBytes = run.send(request({ history: messages, timeoutMs: 120_000 }));
      assert(frameBytes > RUNTIME_LIMITS.maxGeneralRequestFrameBytes);
      assert(frameBytes < RUNTIME_LIMITS.maxFrameBytes);
      await new Promise<void>(resolve => setImmediate(resolve));
      assert.equal(called, true, `${totalBytes} synthetic conversation bytes must reach generation`);
      assert(!run.payloads().some(payload => payload.type === "failure"
        && (payload.code === "frame-too-large" || payload.code === "invalid-request")));
    } finally { run.runtime.close(); }
  }
  let called = false;
  const run = harness(async () => { called = true; return { text: "unexpected" }; });
  try {
    run.send(request({ history: [...history, { role: "assistant", content: "extra" }], timeoutMs: 120_000 }));
    assert.equal(called, false);
    assert(run.payloads().some(payload => payload.type === "failure" && payload.code === "invalid-request"));
  } finally { run.runtime.close(); }
});
