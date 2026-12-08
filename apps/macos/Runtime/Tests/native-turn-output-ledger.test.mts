import assert from "node:assert/strict";
import { test } from "node:test";
import { NativeTurnOutputBudget, NativeTurnOutputBudgetError } from "../../../../src/mastra/native-turn-output-budget";
import { nativeFailureDiagnostic } from "../diagnostics";

const body = (max_tokens = 128) => JSON.stringify({ model: "fixture", messages: [{ role: "user", content: "synthetic" }], max_tokens });
const exhausted = (error: unknown) => error instanceof NativeTurnOutputBudgetError && error.code === "exhausted";

test("allowance validates boundaries and preserves non-output request fields", () => {
  for (const value of [0, 63, 65_537, NaN, Infinity, 100.5]) assert.throws(() => new NativeTurnOutputBudget(value));
  for (const value of [64, 65_536]) assert.doesNotThrow(() => new NativeTurnOutputBudget(value));
  const invocation = new NativeTurnOutputBudget(64).invocation();
  const input = { ...JSON.parse(body()), tools: [{ type: "function", function: { name: "readFile" } }], parallel_tool_calls: false };
  assert.deepEqual(JSON.parse(invocation.dispatch(JSON.stringify(input))), { ...input, max_tokens: 64 });
  assert.throws(() => invocation.dispatch(body()));
});

test("cancelled and failed invocations retain their own reservations despite late usage", () => {
  const budget = new NativeTurnOutputBudget(256);
  const first = budget.invocation();
  const second = budget.invocation();
  first.dispatch(body()); second.dispatch(body());
  first.close(); first.complete({ completion_tokens: 0 });
  second.complete({ completion_tokens: 64 });
  second.complete({ completion_tokens: 0 });
  assert.equal(JSON.parse(budget.invocation().dispatch(body())).max_tokens, 64);
  assert.throws(() => budget.invocation().dispatch(body()), exhausted);
});

test("normalized invented zero and missing raw usage never release a reservation", () => {
  for (const usage of [undefined, {}, { outputTokens: 0 }, { completion_tokens: -1 }, { completion_tokens: 1.5 }]) {
    const budget = new NativeTurnOutputBudget(128);
    const invocation = budget.invocation(); invocation.dispatch(body()); invocation.complete(usage);
    assert.throws(() => budget.invocation().dispatch(body()), exhausted);
  }
});

test("closing generation prevents late settlement from creating new admission", () => {
  const budget = new NativeTurnOutputBudget(128);
  const invocation = budget.invocation(); invocation.dispatch(body());
  budget.close(); invocation.complete({ completion_tokens: 0 });
  assert.throws(() => budget.invocation().dispatch(body()), /closed/);
});

test("provider overrun stays poisoned and emits only fixed diagnostics", () => {
  const budget = new NativeTurnOutputBudget(256);
  const invocation = budget.invocation(); invocation.dispatch(body());
  assert.throws(() => invocation.complete({ completion_tokens: 200, secret: "never report this" }), error =>
    nativeFailureDiagnostic(error).code === "provider-output-budget-overrun");
  invocation.complete({ completion_tokens: 0 });
  assert.throws(() => budget.invocation().dispatch(body()), error => {
    assert(!nativeFailureDiagnostic(error).message.includes("never report"));
    return nativeFailureDiagnostic(error).code === "provider-output-budget-overrun";
  });
});

test("rejected body/context admission spends nothing; clamp respects context policy", () => {
  const budget = new NativeTurnOutputBudget(128);
  const policy = { version: 1 as const, capacityTokens: 4096, capacityProvenance: "manual" as const,
    outputReserveTokens: 128, accountingPolicy: "estimated-openai-compatible-body-v1" as const };
  const rejected = budget.invocation();
  assert.throws(() => rejected.dispatch(JSON.stringify({ ...JSON.parse(body()), max_completion_tokens: 1 })));
  assert.throws(() => rejected.dispatch(JSON.stringify({ ...JSON.parse(body()), messages: [{ role: "user", content: "x".repeat(20_000) }] }), policy));
  const admitted = budget.invocation();
  assert.equal(JSON.parse(admitted.dispatch(body(256), policy)).max_tokens, 128);
  assert.equal(policy.outputReserveTokens, 128);
});
