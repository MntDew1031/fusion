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
  RUNTIME_LIMITS,
  type GenerateRequest,
  type RuntimeOutput,
} from "../protocol";

const validPolicy = Object.freeze({
  version: 1,
  capacityTokens: 32_768,
  capacityProvenance: "advertised",
  outputReserveTokens: 256,
  accountingPolicy: "estimated-openai-compatible-body-v1",
});

function request(overrides: Record<string, unknown> = {}) {
  return {
    type: "generate",
    requestId: "context_policy_1",
    prompt: "Continue the local coding task.",
    history: [],
    provider: {
      kind: "ollama",
      providerId: "ollama",
      modelId: "fixture-model",
      baseUrl: "http://127.0.0.1:11434/v1",
    },
    timeoutMs: 60_000,
    maxOutputTokens: 256,
    ...overrides,
  };
}

function createHarness(generate: (request: GenerateRequest) => Promise<void> | void) {
  const bootstrapSecret = randomBytes(32);
  const outputs: RuntimeOutput[] = [];
  const runtime = new NativeRuntimeProtocol(
    bootstrapSecret,
    async (received, _signal, _delta, _workspace, _browser, _progress, settled) => {
      await generate(received);
      if (received.contextPolicy) await settled([]);
      return { text: "" };
    },
    output => { outputs.push(output); },
  );
  runtime.start();
  const challenge = outputs[0]!;
  const childNonce = String(challenge.childNonce);
  const clientNonce = randomBytes(32).toString("base64url");
  const requestId = "auth_context_policy";
  runtime.receive(JSON.stringify({
    protocol: NATIVE_RUNTIME_PROTOCOL,
    version: NATIVE_RUNTIME_VERSION,
    type: "authenticate",
    requestId,
    clientNonce,
    proof: createAuthenticationProof(bootstrapSecret, requestId, childNonce, clientNonce),
  }));
  const ready = outputs[1]!;
  const sessionKey = deriveSessionKey(bootstrapSecret, childNonce, clientNonce);
  const sessionId = String(ready.sessionId);
  assert.equal(decodeAuthenticatedResponseFrame(sessionKey, sessionId, ready).payload.type, "ready");
  return { runtime, outputs, sessionKey, sessionId };
}

function send(harness: ReturnType<typeof createHarness>, payload: Record<string, unknown>) {
  harness.runtime.receive(JSON.stringify(createAuthenticatedRequestFrame(
    harness.sessionKey,
    harness.sessionId,
    1,
    payload,
  )));
}

async function flush() {
  await new Promise<void>(resolve => setTimeout(resolve, 0));
}

function payloads(harness: ReturnType<typeof createHarness>) {
  return harness.outputs.slice(1).map(output =>
    decodeAuthenticatedResponseFrame(harness.sessionKey, harness.sessionId, output).payload,
  );
}

test("authenticated ready advertises the exact context policy contract", () => {
  const harness = createHarness(() => {});
  const ready = payloads(harness)[0];
  const limits = ready?.limits as Record<string, unknown>;
  assert.deepEqual(limits.contextPolicy, {
    version: 1,
    accountingPolicy: "estimated-openai-compatible-body-v1",
  });
  assert.equal("contextPolicy" in (ready?.capabilities as Record<string, unknown>), false);
  harness.runtime.close();
});

test("generate snapshots the exact local context policy and preserves legacy omission", async () => {
  const received: GenerateRequest[] = [];
  const harness = createHarness(request => { received.push(request); });
  send(harness, request({ contextPolicy: validPolicy }));
  await flush();
  assert.equal(received.length, 1);
  assert.deepEqual(received[0]!.contextPolicy, validPolicy);
  assert.notEqual(received[0]!.contextPolicy, validPolicy);
  assert.equal(Object.isFrozen(received[0]!.contextPolicy), true);
  assert.equal(payloads(harness).at(-1)?.type, "result");
  harness.runtime.close();

  const legacyReceived: GenerateRequest[] = [];
  const legacy = createHarness(request => { legacyReceived.push(request); });
  send(legacy, request());
  await flush();
  assert.equal(legacyReceived.length, 1);
  assert.equal(legacyReceived[0]!.contextPolicy, undefined);
  assert.equal(payloads(legacy).at(-1)?.type, "result");
  legacy.runtime.close();
});

test("context-policy requests admit the 131K-route wire envelope while unpinned requests stay bounded", async () => {
  assert.equal(RUNTIME_LIMITS.maxPromptCharacters, 32_768);
  assert.equal(RUNTIME_LIMITS.maxConversationCharacters, 65_536);
  assert.equal(RUNTIME_LIMITS.maxContextPromptCharacters, 524_288);
  assert.equal(RUNTIME_LIMITS.maxContextConversationCharacters, 524_288);

  const maximumPrompt = "x".repeat(RUNTIME_LIMITS.maxContextPromptCharacters);
  let receivedPromptLength = 0;
  const admitted = createHarness(received => { receivedPromptLength = received.prompt.length; });
  send(admitted, request({ prompt: maximumPrompt, contextPolicy: validPolicy }));
  await flush();
  assert.equal(receivedPromptLength, RUNTIME_LIMITS.maxContextPromptCharacters);
  assert.equal(payloads(admitted).at(-1)?.type, "result");
  admitted.runtime.close();

  for (const [name, overrides] of [
    ["unpinned", { prompt: "x".repeat(RUNTIME_LIMITS.maxPromptCharacters + 1) }],
    ["policy-prompt-overflow", {
      prompt: "x".repeat(RUNTIME_LIMITS.maxContextPromptCharacters + 1),
      contextPolicy: validPolicy,
    }],
    ["policy-conversation-overflow", {
      prompt: "x".repeat(262_145),
      history: [{ role: "user", content: "y".repeat(262_144) }],
      contextPolicy: validPolicy,
    }],
    ["context-summary", {
      prompt: "x".repeat(RUNTIME_LIMITS.maxPromptCharacters + 1),
      inferenceProfile: "context-summary",
    }],
  ] as const) {
    let calls = 0;
    const rejected = createHarness(() => { calls += 1; });
    send(rejected, request({ requestId: `context_limit_${name}`, ...overrides }));
    await flush();
    assert.equal(calls, 0, name);
    assert.equal(payloads(rejected).at(-1)?.type, "failure", name);
    rejected.runtime.close();
  }
});

test("generate rejects malformed, mismatched, and subscription context-policy payloads before provider dispatch", async () => {
  const inheritedPolicy = Object.create(validPolicy) as Record<string, unknown>;
  const invalidPolicies: unknown[] = [
    null,
    { ...validPolicy, capacityTokens: 999 },
    { ...validPolicy, capacityTokens: 32_768.5 },
    { ...validPolicy, capacityProvenance: "inherited" },
    { ...validPolicy, accountingPolicy: "other" },
    { ...validPolicy, unexpected: true },
    { version: 1, capacityTokens: 32_768, capacityProvenance: "manual", outputReserveTokens: 256 },
    inheritedPolicy,
  ];
  for (const contextPolicy of invalidPolicies) {
    let calls = 0;
    const harness = createHarness(() => { calls += 1; });
    send(harness, request({ contextPolicy }));
    await flush();
    assert.equal(calls, 0);
    assert.equal(payloads(harness).at(-1)?.type, "failure");
    harness.runtime.close();
  }

  for (const payload of [
    request({ contextPolicy: { ...validPolicy, outputReserveTokens: 128 } }),
    request({
      provider: { kind: "codex", providerId: "codex", modelId: "subscription", baseUrl: "" },
      contextPolicy: validPolicy,
    }),
  ]) {
    let calls = 0;
    const harness = createHarness(() => { calls += 1; });
    send(harness, payload);
    await flush();
    assert.equal(calls, 0);
    assert.equal(payloads(harness).at(-1)?.type, "failure");
    harness.runtime.close();
  }
});
