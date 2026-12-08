import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { test } from "node:test";
import {
  createAuthenticatedRequestFrame,
  createAuthenticationProof,
  decodeAuthenticatedResponseFrame,
  deriveSessionKey,
  NATIVE_RUNTIME_PROTOCOL,
  NATIVE_RUNTIME_VERSION,
  NativeRuntimeProtocol,
  type NativeContextCharge,
  type NativeGenerate,
  type RuntimeOutput,
} from "../protocol";

const contextPolicy = {
  version: 1,
  capacityTokens: 8192,
  capacityProvenance: "manual",
  outputReserveTokens: 256,
  accountingPolicy: "estimated-openai-compatible-body-v1",
} as const;
const charge: NativeContextCharge = { reservedInputTokens: 8192, reservedOutputTokens: 256 };

function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>(resolvePromise => { resolve = resolvePromise; });
  return { promise, resolve };
}

function request(requestId: string, overrides: Record<string, unknown> = {}) {
  return {
    type: "generate",
    requestId,
    prompt: "Continue the local coding task.",
    history: [],
    provider: { kind: "ollama", providerId: "ollama", modelId: "fixture-model", baseUrl: "http://127.0.0.1:11434/v1" },
    timeoutMs: 60_000,
    maxOutputTokens: 256,
    contextPolicy,
    ...overrides,
  };
}

type Harness = {
  runtime: NativeRuntimeProtocol;
  outputs: RuntimeOutput[];
  sessionKey: Buffer;
  sessionId: string;
  nextSequence: number;
};

function createHarness(generate: NativeGenerate, onEmit?: (output: RuntimeOutput) => void | Promise<void>): Harness {
  const bootstrapSecret = randomBytes(32);
  const outputs: RuntimeOutput[] = [];
  const runtime = new NativeRuntimeProtocol(bootstrapSecret, generate, output => {
    outputs.push(output);
    return onEmit?.(output);
  });
  runtime.start();
  const challenge = outputs[0]!;
  const childNonce = String(challenge.childNonce);
  const clientNonce = randomBytes(32).toString("base64url");
  const authRequestId = "auth_context_telemetry";
  runtime.receive(JSON.stringify({
    protocol: NATIVE_RUNTIME_PROTOCOL,
    version: NATIVE_RUNTIME_VERSION,
    type: "authenticate",
    requestId: authRequestId,
    clientNonce,
    proof: createAuthenticationProof(bootstrapSecret, authRequestId, childNonce, clientNonce),
  }));
  const sessionKey = deriveSessionKey(bootstrapSecret, childNonce, clientNonce);
  const ready = outputs[1]!;
  const sessionId = String(ready.sessionId);
  assert.equal(decodeAuthenticatedResponseFrame(sessionKey, sessionId, ready).payload.type, "ready");
  return { runtime, outputs, sessionKey, sessionId, nextSequence: 1 };
}

function send(harness: Harness, payload: Record<string, unknown>) {
  const frame = createAuthenticatedRequestFrame(harness.sessionKey, harness.sessionId, harness.nextSequence++, payload);
  harness.runtime.receive(JSON.stringify(frame));
}

function payloads(harness: Harness) {
  return harness.outputs.slice(1).map(output =>
    decodeAuthenticatedResponseFrame(harness.sessionKey, harness.sessionId, output).payload,
  );
}

function waitForPayload(harness: Harness, predicate: (payload: Record<string, unknown>) => boolean, timeoutMs = 2000) {
  return new Promise<Record<string, unknown>>((resolve, reject) => {
    const deadline = Date.now() + timeoutMs;
    const poll = () => {
      const match = payloads(harness).find(predicate);
      if (match) return resolve(match);
      if (Date.now() >= deadline) return reject(new Error("Timed out waiting for runtime output."));
      setTimeout(poll, 5);
    };
    poll();
  });
}

test("policy-enabled generations emit ordered progress, one settlement, then result", async () => {
  const harness = createHarness(async (_request, _signal, _delta, _workspace, _browser, progress, settled) => {
    await progress({ phase: "summarizing", coveredCycles: 2, summaryRequests: 1 });
    await progress({ phase: "ready", coveredCycles: 2, summaryRequests: 1 });
    await settled([{ ...charge, estimatedInputTokens: 147, reported: { inputTokens: 0, outputTokens: 0, totalTokens: 0 } }]);
    return { text: "" };
  });
  send(harness, request("telemetry_order"));
  await waitForPayload(harness, payload => payload.type === "result");
  const events = payloads(harness).filter(payload => ["context-progress", "context-settled", "result"].includes(String(payload.type)));
  assert.deepEqual(events.map(event => event.type), ["context-progress", "context-progress", "context-settled", "result"]);
  assert.deepEqual(events[0], { type: "context-progress", requestId: "telemetry_order", phase: "summarizing", coveredCycles: 2, summaryRequests: 1 });
  assert.deepEqual(events[1], { type: "context-progress", requestId: "telemetry_order", phase: "ready", coveredCycles: 2, summaryRequests: 1 });
  assert.deepEqual(events[2], { type: "context-settled", requestId: "telemetry_order", charges: [{ ...charge, estimatedInputTokens: 147, reported: { inputTokens: 0, outputTokens: 0, totalTokens: 0 } }], cleanupConfirmed: true });
  harness.runtime.close();
});

test("zero-charge settlement reaches result or is emitted from the generator finally before failure", async () => {
  const success = createHarness(async (_request, _signal, _delta, _workspace, _browser, _progress, settled) => {
    await settled([]);
    return { text: "" };
  });
  send(success, request("zero_charge_success"));
  await waitForPayload(success, payload => payload.type === "result");
  assert.deepEqual(payloads(success).filter(payload => payload.type === "context-settled").map(payload => ({ charges: payload.charges, cleanupConfirmed: payload.cleanupConfirmed })), [{ charges: [], cleanupConfirmed: true }]);
  success.runtime.close();

  const failure = createHarness(async (_request, _signal, _delta, _workspace, _browser, _progress, settled) => {
    try {
      throw new Error("synthetic summary failure");
    } finally {
      await settled([]);
    }
  });
  send(failure, request("zero_charge_failure"));
  await waitForPayload(failure, payload => payload.type === "failure");
  const order = payloads(failure).filter(payload => payload.type === "context-settled" || payload.type === "failure");
  assert.deepEqual(order.map(payload => payload.type), ["context-settled", "failure"]);
  assert.deepEqual(order[0], { type: "context-settled", requestId: "zero_charge_failure", charges: [], cleanupConfirmed: true });
  failure.runtime.close();
});

test("cancellation retains the active flight and its final known settlement before failure", async () => {
  const entered = deferred<void>();
  const release = deferred<void>();
  const harness = createHarness(async (_request, _signal, _delta, _workspace, _browser, progress, settled) => {
    await progress({ phase: "summarizing", coveredCycles: 1, summaryRequests: 1 });
    entered.resolve();
    try {
      await release.promise;
      throw new Error("cancelled summary finishes after its receipt");
    } finally {
      await settled([{ ...charge, reported: { inputTokens: 17 } }]);
    }
  });
  send(harness, request("cancelled_context"));
  await entered.promise;
  send(harness, { type: "cancel", requestId: "cancel_context", targetRequestId: "cancelled_context" });
  await waitForPayload(harness, payload => payload.type === "cancel-acknowledged");
  send(harness, request("must_remain_busy"));
  await waitForPayload(harness, payload => payload.type === "failure" && payload.requestId === "must_remain_busy" && payload.code === "busy");
  release.resolve();
  await waitForPayload(harness, payload => payload.type === "failure" && payload.requestId === "cancelled_context");
  const terminal = payloads(harness).filter(payload => payload.requestId === "cancelled_context"
    && (payload.type === "context-settled" || payload.type === "failure"));
  assert.deepEqual(terminal.map(payload => payload.type), ["context-settled", "failure"]);
  assert.deepEqual(terminal[0], { type: "context-settled", requestId: "cancelled_context", charges: [{ ...charge, reported: { inputTokens: 17 } }], cleanupConfirmed: true });
  harness.runtime.close();
});

test("cancellation before the held accepted emission settles an empty receipt without starting the engine", async () => {
  const accepted = deferred<void>();
  const release = deferred<void>();
  let generateCalls = 0;
  const harness = createHarness(async () => {
    generateCalls++;
    return { text: "" };
  }, output => {
    if (output.type !== "response") return;
    const payload = JSON.parse(Buffer.from(String(output.payload), "base64url").toString("utf8")) as Record<string, unknown>;
    if (payload.type === "accepted") {
      accepted.resolve();
      return release.promise;
    }
  });
  send(harness, request("cancel_before_engine"));
  await accepted.promise;
  send(harness, { type: "cancel", requestId: "cancel_before_engine_request", targetRequestId: "cancel_before_engine" });
  await waitForPayload(harness, payload => payload.type === "cancel-acknowledged");
  release.resolve();
  await waitForPayload(harness, payload => payload.type === "failure" && payload.requestId === "cancel_before_engine");
  assert.equal(generateCalls, 0);
  const terminal = payloads(harness).filter(payload => payload.requestId === "cancel_before_engine"
    && (payload.type === "context-settled" || payload.type === "failure"));
  assert.deepEqual(terminal, [
    { type: "context-settled", requestId: "cancel_before_engine", charges: [], cleanupConfirmed: true },
    { type: "failure", requestId: "cancel_before_engine", code: "cancelled", message: "Generation was cancelled." },
  ]);
  harness.runtime.close();
});

test("cleanup-unconfirmed settlements retain charges, fail explicitly, and quarantine the session", async () => {
  const harness = createHarness(async (_request, _signal, _delta, _workspace, _browser, _progress, settled) => {
    await settled([{ ...charge, reported: { inputTokens: 43 } }], false);
    return { text: "" };
  });
  send(harness, request("cleanup_unconfirmed"));
  await waitForPayload(harness, payload => payload.type === "failure" && payload.requestId === "cleanup_unconfirmed");
  const terminal = payloads(harness).filter(payload => payload.requestId === "cleanup_unconfirmed"
    && (payload.type === "context-settled" || payload.type === "failure"));
  assert.deepEqual(terminal, [
    { type: "context-settled", requestId: "cleanup_unconfirmed", charges: [{ ...charge, reported: { inputTokens: 43 } }], cleanupConfirmed: false },
    { type: "failure", requestId: "cleanup_unconfirmed", code: "context-cleanup-incomplete", message: "The previous context operation could not confirm cleanup. Start a new runtime session." },
  ]);
  assert.equal(harness.runtime.isRejected, true);
  const outputCount = harness.outputs.length;
  send(harness, request("no_successor_after_cleanup_failure"));
  await new Promise<void>(resolve => setTimeout(resolve, 10));
  assert.equal(harness.outputs.length, outputCount);
});

test("missing policy settlement emits an explicit unknown-usage failure and quarantines without fabricating charges", async () => {
  const harness = createHarness(async () => ({ text: "" }));
  send(harness, request("missing_settlement"));
  await waitForPayload(harness, payload => payload.type === "failure" && payload.requestId === "missing_settlement");
  const terminal = payloads(harness).filter(payload => payload.requestId === "missing_settlement"
    && (payload.type === "context-settled" || payload.type === "failure"));
  assert.deepEqual(terminal, [{
    type: "failure",
    requestId: "missing_settlement",
    code: "context-settlement-missing",
    message: "Context usage could not be reconciled. Its consumption is unknown.",
  }]);
  assert.equal(harness.runtime.isRejected, true);
  const outputCount = harness.outputs.length;
  send(harness, request("no_successor_after_missing_settlement"));
  await new Promise<void>(resolve => setTimeout(resolve, 10));
  assert.equal(harness.outputs.length, outputCount);
});

test("held context-settled output blocks release and no phantom generation starts after settlement", async () => {
  const emitted = deferred<void>();
  const release = deferred<void>();
  let generateCalls = 0;
  const harness = createHarness(async (_request, _signal, _delta, _workspace, _browser, _progress, settled) => {
    generateCalls++;
    if (generateCalls === 1) await settled([]);
    return { text: "" };
  }, output => {
    if (output.type !== "response") return;
    const payload = JSON.parse(Buffer.from(String(output.payload), "base64url").toString("utf8")) as Record<string, unknown>;
    if (payload.type === "context-settled") {
      emitted.resolve();
      return release.promise;
    }
  });
  send(harness, request("held_settlement"));
  await emitted.promise;
  send(harness, request("blocked_by_settlement"));
  await waitForPayload(harness, payload => payload.type === "failure" && payload.requestId === "blocked_by_settlement" && payload.code === "busy");
  assert.equal(generateCalls, 1);
  release.resolve();
  await waitForPayload(harness, payload => payload.type === "result" && payload.requestId === "held_settlement");
  await new Promise<void>(resolve => setTimeout(resolve, 10));
  assert.equal(generateCalls, 1);
  harness.runtime.close();
});

test("invalid progress state transitions and progress after settlement are refused", async () => {
  const invalid: ((progress: Parameters<NativeGenerate>[5], settled: Parameters<NativeGenerate>[6]) => Promise<void>)[] = [
    async (progress) => { await progress({ phase: "ready", coveredCycles: 1, summaryRequests: 1 }); },
    async (progress) => { await progress({ phase: "summarizing", coveredCycles: 1, summaryRequests: 2 }); },
    async (progress) => {
      await progress({ phase: "summarizing", coveredCycles: 2, summaryRequests: 1 });
      await progress({ phase: "summarizing", coveredCycles: 1, summaryRequests: 2 });
    },
    async (progress) => {
      await progress({ phase: "summarizing", coveredCycles: 1, summaryRequests: 1 });
      await progress({ phase: "summarizing", coveredCycles: 1, summaryRequests: 1 });
    },
    async (progress, settled) => {
      await settled([]);
      await progress({ phase: "summarizing", coveredCycles: 1, summaryRequests: 1 });
    },
  ];
  for (const [index, invoke] of invalid.entries()) {
    const harness = createHarness(async (_request, _signal, _delta, _workspace, _browser, progress, settled) => {
      await invoke(progress, settled);
      return { text: "" };
    });
    send(harness, request(`invalid_progress_${index}`));
    const failure = await waitForPayload(harness, payload => payload.type === "failure");
    assert.equal(failure.code, index < 4 ? "context-settlement-missing" : "provider-failure");
    if (index < 4) {
      assert.equal(harness.runtime.isRejected, true);
      assert.equal(payloads(harness).some(payload => payload.type === "context-settled"), false);
    }
    harness.runtime.close();
  }
});

test("nil-policy generations emit no telemetry and refuse both telemetry callbacks", async () => {
  let progressRejected = false;
  let settledRejected = false;
  const harness = createHarness(async (_request, _signal, _delta, _workspace, _browser, progress, settled) => {
    await assert.rejects(progress({ phase: "summarizing", coveredCycles: 1, summaryRequests: 1 }));
    progressRejected = true;
    await assert.rejects(settled([]));
    settledRejected = true;
    return { text: "" };
  });
  send(harness, request("legacy_no_policy", { contextPolicy: undefined }));
  await waitForPayload(harness, payload => payload.type === "result");
  assert.equal(progressRejected, true);
  assert.equal(settledRejected, true);
  assert.equal(payloads(harness).some(payload => payload.type === "context-progress" || payload.type === "context-settled"), false);
  harness.runtime.close();
});

test("unknown, invalid, re-reserved, and excessive settlement charges are refused", async () => {
  const candidates: readonly unknown[] = [
    [{ ...charge, unknown: true }],
    [{ ...charge, reservedInputTokens: 999 }],
    [{ ...charge, estimatedInputTokens: -1 }],
    [{ ...charge, reservedOutputTokens: 257 }],
    Array.from({ length: 17 }, () => charge),
  ];
  for (const [index, candidate] of candidates.entries()) {
    let refused = false;
    const harness = createHarness(async (_request, _signal, _delta, _workspace, _browser, _progress, settled) => {
      await assert.rejects(settled(candidate as never));
      refused = true;
      return { text: "" };
    });
    send(harness, request(`invalid_charges_${index}`));
    const failure = await waitForPayload(harness, payload => payload.type === "failure");
    assert.equal(refused, true);
    assert.equal(failure.code, "context-settlement-missing");
    assert.equal(harness.runtime.isRejected, true);
    assert.equal(payloads(harness).some(payload => payload.type === "context-settled"), false);
    harness.runtime.close();
  }
});
