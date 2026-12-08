import assert from "node:assert/strict";
import { randomBytes } from "node:crypto";
import { test } from "node:test";
import { generateNativeLocalResponse } from "../mastra-engine";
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
import { EnduranceMockServer, ENDURANCE_SECRETS } from "./support/endurance-mock-server";
import { EnduranceOracle, type EnduranceScenario, type LocalProviderKind } from "./support/endurance-oracle";
import { DeterministicPRNG } from "./support/endurance-prng";

const FIXED_SEED = 0x46555349; // "FUSI"
const TRACE_ARTIFACT_PATH = "/private/tmp/gemini-endurance-trace.json";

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
  const requestId = "endurance_auth";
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

async function waitFor<T>(read: () => T | undefined, timeoutMs = 3_500): Promise<T> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const value = read();
    if (value !== undefined) return value;
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
  throw new Error("Timed out waiting for runtime payload");
}

function makeEnduranceRequest(
  requestId: string,
  baseUrl: string,
  providerKind: LocalProviderKind,
  scenario: EnduranceScenario,
  timeoutMs = 5_000,
) {
  return {
    type: "generate",
    requestId,
    prompt: `Endurance step: scenario=${scenario} req=${requestId}`,
    history: [],
    provider: {
      kind: providerKind,
      providerId: `${providerKind}-endurance-host`,
      modelId: `${scenario}__${requestId}`,
      baseUrl,
      apiKey: ENDURANCE_SECRETS.API_KEY,
    },
    timeoutMs,
    maxOutputTokens: 256,
  };
}

const PROVIDERS: LocalProviderKind[] = ["litellm", "llamacpp", "ollama", "custom"];

type ScenarioPlanItem = {
  scenario: EnduranceScenario;
  isRecovery: boolean;
  precedingScenario?: EnduranceScenario;
};

function generateDeterministicPlan(cycles = 11): ScenarioPlanItem[] {
  const plan: ScenarioPlanItem[] = [];

  for (let c = 0; c < cycles; c++) {
    // 1. Standard successes
    plan.push({ scenario: "single_delta_streaming", isRecovery: false });
    plan.push({ scenario: "streaming_deltas", isRecovery: false });
    plan.push({ scenario: "long_response_stream", isRecovery: false });

    // 2. Failure & Recovery pairs
    const failureScenarios: EnduranceScenario[] = [
      "http_413_context_overflow",
      "http_400_structural_overflow",
      "http_422_structural_overflow",
      "http_400_generic_rejection",
      "cancel_before_first_response",
      "cancel_after_partial_stream",
      // Include 4 timeout scenarios across cycles, else connection_reset
      (c % 3 === 0) ? "timeout" : "connection_reset",
      "malformed_response_payload",
      "partial_deltas_then_failure",
    ];

    for (const failScen of failureScenarios) {
      plan.push({ scenario: failScen, isRecovery: false });
      plan.push({
        scenario: "recovery_success",
        isRecovery: true,
        precedingScenario: failScen,
      });
    }

    // 3. Reconnect / clean state
    plan.push({ scenario: "reconnect_clean", isRecovery: false });
  }

  return plan;
}

async function runEnduranceSession(seed: number, server: EnduranceMockServer): Promise<EnduranceOracle> {
  const prng = new DeterministicPRNG(seed);
  const oracle = new EnduranceOracle(seed);
  let harness = createHarness(generateNativeLocalResponse);
  const plan = generateDeterministicPlan(11); // 11 cycles * 22 = 242 requests

  let lastEmittedOutputIndex = 0;
  let lastTerminalState: ("result" | "cancelled" | "failure") | undefined;
  const sessionRequestCounts: number[] = [];
  let currentSessionRequests = 0;
  let closedSessionsCount = 0;

  for (let index = 0; index < plan.length; index++) {
    const item = plan[index];

    // Explicitly close old protocol session and zero session secrets on reconnect
    if (item.scenario === "reconnect_clean") {
      sessionRequestCounts.push(currentSessionRequests);
      currentSessionRequests = 0;
      harness.runtime.close();
      assert.equal(harness.runtime.isRejected, true, "Prior session must be rejected/closed on reconnect");
      closedSessionsCount += 1;
      harness = createHarness(generateNativeLocalResponse);
      lastEmittedOutputIndex = 0;
    }
    currentSessionRequests += 1;
    const requestNumber = index + 1;
    const providerKind = PROVIDERS[prng.nextInt(0, PROVIDERS.length - 1)];
    const requestId = `end_${requestNumber.toString().padStart(4, "0")}`;
    const startTime = Date.now();

    // Register scenario with mock server
    let resolveSocketClosed: (() => void) | undefined;
    const socketClosedPromise = new Promise<void>((resolve) => {
      resolveSocketClosed = resolve;
    });

    server.setNextScenario({
      scenario: item.scenario,
      requestId,
      onSocketClosed: resolveSocketClosed,
    });

    const timeoutMs = item.scenario === "timeout" ? 1_000 : 5_000;
    const reqPayload = makeEnduranceRequest(
      requestId,
      server.baseUrl,
      providerKind,
      item.scenario,
      timeoutMs,
    );

    send(harness, reqPayload);

    // Handle cancellation scenarios
    if (item.scenario === "cancel_before_first_response") {
      await server.waitForRequestArrival(requestId);
      send(harness, {
        type: "cancel",
        requestId: `cancel_cmd_${requestNumber}`,
        targetRequestId: requestId,
      });
    } else if (item.scenario === "cancel_after_partial_stream") {
      await waitForPayload(harness, (p) => p.type === "delta" && p.requestId === requestId);
      send(harness, {
        type: "cancel",
        requestId: `cancel_cmd_${requestNumber}`,
        targetRequestId: requestId,
      });
    }

    // Wait for terminal frame
    const terminalPayload = await waitFor(
      () => decodedPayloads(harness).find(
        (p) => (p.type === "result" || p.type === "failure") && p.requestId === requestId,
      ),
      item.scenario === "timeout" ? 3_000 : 2_500,
    );

    const durationMs = Date.now() - startTime;

    // Await socket closure for abortive scenarios with cleaned timer
    if (["cancel_before_first_response", "cancel_after_partial_stream", "timeout"].includes(item.scenario)) {
      let timer: NodeJS.Timeout;
      await Promise.race([
        socketClosedPromise,
        new Promise<void>((_, reject) => {
          timer = setTimeout(() => reject(new Error(`Socket failed to close for ${item.scenario}`)), 1_500);
        }),
      ]).finally(() => clearTimeout(timer!));
    }

    // Audit newly emitted outputs for secrets
    const newOutputs = harness.outputs.slice(lastEmittedOutputIndex);
    lastEmittedOutputIndex = harness.outputs.length;
    const serialized = JSON.stringify(newOutputs);

    let secretDetected = false;
    for (const [key, marker] of Object.entries(ENDURANCE_SECRETS)) {
      if (serialized.includes(marker)) {
        secretDetected = true;
        oracle.recordSecretLeak();
        assert.fail(`[req #${requestNumber} | scenario: ${item.scenario}] Secret leak detected: ${key}`);
      }
    }

    // Explicit terminal silence verification:
    // Settle for 35ms against deliberately late callbacks and prove zero additional payloads arrive
    const preSettleCount = decodedPayloads(harness).filter((p) => p.requestId === requestId).length;
    await new Promise((resolve) => setTimeout(resolve, 35));
    const matchingPayloads = decodedPayloads(harness).filter((p) => p.requestId === requestId);
    assert.equal(
      matchingPayloads.length,
      preSettleCount,
      `[req #${requestNumber} | scenario: ${item.scenario}] Terminal silence violated: late payload arrived after terminal state!`,
    );

    const deltas = matchingPayloads.filter((p) => p.type === "delta");
    const text = terminalPayload.type === "result" ? String(terminalPayload.text || "") : "";
    const finishReason = typeof terminalPayload.finishReason === "string" ? terminalPayload.finishReason : undefined;
    const httpAttempts = server.getAttemptsForRequest(requestId);

    const terminalState = terminalPayload.type === "result"
      ? "result"
      : terminalPayload.code === "cancelled"
      ? "cancelled"
      : "failure";

    oracle.recordEntry({
      requestIndex: requestNumber,
      requestId,
      providerKind,
      scenario: item.scenario,
      seed,
      terminalState,
      diagnosticCode: typeof terminalPayload.code === "string" ? terminalPayload.code : undefined,
      diagnosticMessage: typeof terminalPayload.message === "string" ? terminalPayload.message : undefined,
      deltasEmitted: deltas.length,
      textLength: text.length,
      text,
      finishReason,
      secretsAudited: !secretDetected,
      durationMs,
      isRecovery: item.isRecovery,
      precedingScenario: item.precedingScenario,
      precedingTerminalState: lastTerminalState,
      httpAttempts,
    });

    lastTerminalState = terminalState;
  }

  // Explicitly close the final protocol session
  sessionRequestCounts.push(currentSessionRequests);
  harness.runtime.close();
  assert.equal(harness.runtime.isRejected, true, "Final session must be rejected/closed");
  closedSessionsCount += 1;

  assert.equal(closedSessionsCount, 12, "Must create and close exactly 12 protocol sessions");
  assert.deepEqual(
    sessionRequestCounts,
    [21, 22, 22, 22, 22, 22, 22, 22, 22, 22, 22, 1],
    "Expected exact request distribution across the 12 protocol sessions",
  );

  return oracle;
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

test("Deterministic 242-request endurance and recovery harness across 12 protocol sessions", async (context) => {
  const server = new EnduranceMockServer();
  await server.start();
  context.after(async () => {
    try {
      await server.close();
    } catch {
      await server.forceCleanup();
    }
  });

  // Run 1: 242 requests across 11 protocol sessions
  const oracle1 = await runEnduranceSession(FIXED_SEED, server);
  const summary1 = oracle1.buildSummary();
  oracle1.saveArtifact(TRACE_ARTIFACT_PATH);

  // Assertions on the endurance session:
  assert.equal(summary1.totalRequests, 242, "Must execute exactly 242 requests");
  assert.equal(summary1.secretLeaksDetected, 0, "Zero secret leaks allowed");
  assert.equal(summary1.recoveryCount, 99, "Expected 99 recovery requests");

  // Real HTTP attempts verification: exactly 242 HTTP attempts reached mock server (0 retries)
  assert.equal(server.totalRequestsHandled, 242, "Must handle exactly 242 real HTTP attempts");

  // All 4 providers must be exercised
  for (const provider of PROVIDERS) {
    assert.equal(summary1.providerCounts[provider] > 0, true, `Provider ${provider} must be exercised`);
  }

  // Verify all required scenarios executed
  const requiredScenarios: EnduranceScenario[] = [
    "single_delta_streaming",
    "streaming_deltas",
    "long_response_stream",
    "http_413_context_overflow",
    "http_400_structural_overflow",
    "http_422_structural_overflow",
    "http_400_generic_rejection",
    "cancel_before_first_response",
    "cancel_after_partial_stream",
    "timeout",
    "connection_reset",
    "malformed_response_payload",
    "partial_deltas_then_failure",
    "recovery_success",
    "reconnect_clean",
  ];

  for (const scen of requiredScenarios) {
    assert.equal(summary1.scenarioCounts[scen] > 0, true, `Scenario ${scen} must be executed`);
  }

  // Verify provider Authorization headers verified: exactly 242 verified, 0 mismatches
  assert.deepEqual(server.authVerificationStats, {
    verified: 242,
    mismatches: 0,
  });

  // Natural socket settlement before fixture cleanup (observation-only, no forced destruction)
  const settlement1 = await server.waitForNaturalSocketSettlement(2_000);
  assert.equal(settlement1.activeSockets, 0, "Active sockets must settle to 0 naturally");
  assert.equal(settlement1.totalRequestsHandled, 242);

  // Run 2: Repeat with the exact same seed to verify deterministic schedule and outcomes
  server.reset();
  const oracle2 = await runEnduranceSession(FIXED_SEED, server);
  const summary2 = oracle2.buildSummary();

  // Verify provider Authorization headers in Run 2: exactly 242 verified, 0 mismatches
  assert.deepEqual(server.authVerificationStats, {
    verified: 242,
    mismatches: 0,
  });

  // Natural socket settlement before fixture cleanup in Run 2
  const settlement2 = await server.waitForNaturalSocketSettlement(2_000);
  assert.equal(settlement2.activeSockets, 0, "Active sockets must settle to 0 naturally in Run 2");
  assert.equal(settlement2.totalRequestsHandled, 242);

  assert.equal(
    summary1.deterministicScheduleFingerprint,
    summary2.deterministicScheduleFingerprint,
    "Deterministic schedule and outcome fingerprint must be 100% identical across repeated runs with the same seed",
  );
  assert.equal(summary1.totalRequests, summary2.totalRequests);
  assert.equal(summary1.successCount, summary2.successCount);
  assert.equal(summary1.cancelledCount, summary2.cancelledCount);
  assert.equal(summary1.failureCount, summary2.failureCount);
});

test("Endurance mock server discriminates invalid or missing Authorization header without leaking credentials", async (context) => {
  const server = new EnduranceMockServer();
  await server.start();
  context.after(async () => {
    try {
      await server.close();
    } catch {
      await server.forceCleanup();
    }
  });

  // 1. Send valid request with correct Authorization header
  server.setNextScenario({
    scenario: "single_delta_streaming",
    requestId: "auth_valid",
  });

  const validRes = await fetch(`${server.baseUrl}/v1/chat/completions`, {
    method: "POST",
    headers: {
      "content-type": "application/json",
      authorization: ENDURANCE_SECRETS.AUTH_HEADER,
    },
    body: JSON.stringify({ model: "single_delta_streaming__auth_valid", stream: true }),
  });
  await validRes.text();

  assert.deepEqual(server.authVerificationStats, {
    verified: 1,
    mismatches: 0,
  });

  // 2. Send invalid request with wrong Authorization header
  server.setNextScenario({
    scenario: "single_delta_streaming",
    requestId: "auth_invalid",
  });

  const invalidRes = await fetch(`${server.baseUrl}/v1/chat/completions`, {
    method: "POST",
    headers: {
      "content-type": "application/json",
      authorization: "Bearer INCORRECT_CREDENTIAL",
    },
    body: JSON.stringify({ model: "single_delta_streaming__auth_invalid", stream: true }),
  });
  await invalidRes.text();

  // Assert stats discriminated the mismatch
  assert.deepEqual(server.authVerificationStats, {
    verified: 1,
    mismatches: 1,
  });

  // 3. Prove that asserting zero mismatches throws an assertion error
  let caughtError: unknown;
  try {
    assert.deepEqual(server.authVerificationStats, {
      verified: 2,
      mismatches: 0,
    });
  } catch (err) {
    caughtError = err;
  }
  assert.ok(caughtError instanceof assert.AssertionError, "Must fail assertion when mismatches occur");

  // 4. Ensure credentials are never printed in error or diagnostics
  const errorString = String(caughtError);
  assert.equal(
    errorString.includes(ENDURANCE_SECRETS.API_KEY),
    false,
    "Assertion error must not reveal secret API key",
  );
});
