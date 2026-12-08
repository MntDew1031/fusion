import assert from "node:assert/strict";
import { test } from "node:test";
import {
  NativeContextCoordinator,
  type ContextSummarize,
  type ContextSummaryResult,
} from "../../../../src/mastra/native-context-coordinator";
import { NativeContextError } from "../../../../src/mastra/native-context-cycles";
import { NativeProviderCleanupError } from "../../../../src/mastra/native-provider-response-scope";
import { combineContextUsage, reportedSummaryUsage } from "../../../../src/mastra/native-context-summary";
import { combineReportedTokenUsage } from "../../../../src/mastra/native-token-usage";
import type { ContextBudgetPolicy } from "../../../../src/mastra/native-context-budget";

const policy: ContextBudgetPolicy = {
  version: 1,
  capacityTokens: 4096,
  outputReserveTokens: 512,
  capacityProvenance: "manual",
  accountingPolicy: "estimated-openai-compatible-body-v1",
};
const result: ContextSummaryResult = {
  text: "Earlier original tool results were compacted without changing the protected recent work.",
  finishReason: "stop",
};

function group(id: string, size = 8000) {
  return [{
    role: "assistant",
    content: `Inspecting original ${id}`,
    tool_calls: [{ id, type: "function", function: { name: "readFile", arguments: JSON.stringify({ path: `${id}.txt` }) } }],
  }, {
    role: "tool",
    tool_call_id: id,
    content: JSON.stringify({ success: true, output: id.repeat(size) }),
  }];
}

function body() {
  return JSON.stringify({
    model: "synthetic",
    max_tokens: 512,
    messages: [
      { role: "system", content: "System instructions" },
      { role: "user", content: "Read the project" },
      ...group("0"), ...group("1"), ...group("2"),
    ],
  });
}

function deferred<T,>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>(resolvePromise => { resolve = resolvePromise; });
  return { promise, resolve };
}

function coordinator(summarize: ContextSummarize, signal = new AbortController().signal) {
  return new NativeContextCoordinator({ policy, signal, summarize });
}

test("reported zero usage survives a rejected summary", async () => {
  const subject = coordinator(async (_input, _signal, reportUsage) => {
    reportUsage({ inputTokens: 0, outputTokens: 0, totalTokens: 0 });
    throw new Error("summary transport failed after reporting usage");
  });
  try {
    await assert.rejects(subject.prepare(body(), undefined));
    assert.equal(subject.coverage, undefined);
    assert.deepEqual(subject.charges[0]?.reported, { inputTokens: 0, outputTokens: 0, totalTokens: 0 });
  } finally {
    await subject.close();
  }
});

test("identical callback and returned summary usage are retained once per summary charge", async () => {
  const reported = { inputTokens: 11, outputTokens: 7, totalTokens: 18 };
  const subject = coordinator(async (_input, _signal, reportUsage) => {
    reportUsage(reported);
    return { ...result, usage: reported };
  });
  try {
    await subject.prepare(body(), undefined);
    assert(subject.charges.length > 0);
    for (const charge of subject.charges) assert.deepEqual(charge.reported, reported);
    const total = combineContextUsage({ inputTokens: 100, outputTokens: 200, totalTokens: 300 }, subject.charges);
    assert.deepEqual(total, {
      inputTokens: 100 + 11 * subject.charges.length,
      outputTokens: 200 + 7 * subject.charges.length,
      totalTokens: 300 + 18 * subject.charges.length,
    });
  } finally {
    await subject.close();
  }
});

test("inconsistent reports reject while retaining the first known field and reservation", async () => {
  const subject = coordinator(async (_input, _signal, reportUsage) => {
    reportUsage({ inputTokens: 13 });
    reportUsage({ inputTokens: 14 });
    return result;
  });
  try {
    await assert.rejects(subject.prepare(body(), undefined), NativeContextError);
    const charge = subject.charges[0]!;
    assert.equal(charge.reservedInputTokens, subject.summaryPolicy.capacityTokens);
    assert.equal(charge.reservedOutputTokens, subject.summaryPolicy.outputReserveTokens);
    assert.deepEqual(charge.reported, { inputTokens: 13 });
    assert.equal(subject.coverage, undefined);
  } finally {
    await subject.close();
  }
});

test("failed summaries retain known usage subsets without inventing missing fields", async () => {
  const subject = coordinator(async (_input, _signal, reportUsage) => {
    reportUsage({ outputTokens: 23 });
    throw new Error("summary failed after a partial usage callback");
  });
  try {
    await assert.rejects(subject.prepare(body(), undefined));
    const charge = subject.charges[0]!;
    assert.equal(charge.reservedInputTokens, subject.summaryPolicy.capacityTokens);
    assert.equal(charge.reservedOutputTokens, subject.summaryPolicy.outputReserveTokens);
    assert.deepEqual(charge.reported, { outputTokens: 23 });
  } finally {
    await subject.close();
  }
});

test("typed provider cleanup failures retain known charge fields and mark cleanup unconfirmed", async () => {
  const subject = coordinator(async (_input, _signal, reportUsage) => {
    reportUsage({ inputTokens: 31, totalTokens: 31 });
    throw new NativeProviderCleanupError();
  });
  try {
    await assert.rejects(subject.prepare(body(), undefined), NativeProviderCleanupError);
    const charge = subject.charges[0]!;
    assert.equal(charge.reservedInputTokens, subject.summaryPolicy.capacityTokens);
    assert.equal(charge.reservedOutputTokens, subject.summaryPolicy.outputReserveTokens);
    assert.deepEqual(charge.reported, { inputTokens: 31, totalTokens: 31 });
    assert.equal(subject.cleanupConfirmed, false);
    assert.equal(subject.coverage, undefined);
  } finally {
    await subject.close();
  }
});

test("usage callbacks after the awaited summary settles cannot alter charges", async () => {
  const lateCallbacks: ((usage: { inputTokens?: number; outputTokens?: number; totalTokens?: number }) => void)[] = [];
  const subject = coordinator(async (_input, _signal, reportUsage) => {
    lateCallbacks.push(reportUsage);
    return { ...result, usage: { inputTokens: 3 } };
  });
  try {
    await subject.prepare(body(), undefined);
    const before = subject.charges.map(charge => charge.reported);
    for (const reportUsage of lateCallbacks) reportUsage({ inputTokens: 99, outputTokens: 99, totalTokens: 99 });
    assert.deepEqual(subject.charges.map(charge => charge.reported), before);
  } finally {
    await subject.close();
  }
});

test("cancellation retains usage reported before a held summary settles", async () => {
  const entered = deferred<void>();
  const release = deferred<ContextSummaryResult>();
  const controller = new AbortController();
  const subject = coordinator(async (_input, _signal, reportUsage) => {
    reportUsage({ inputTokens: 29, totalTokens: 29 });
    entered.resolve();
    return release.promise;
  }, controller.signal);
  const flight = subject.prepare(body(), undefined);
  try {
    await entered.promise;
    controller.abort();
    release.resolve(result);
    await assert.rejects(flight);
    assert.deepEqual(subject.charges[0]?.reported, { inputTokens: 29, totalTokens: 29 });
    assert.equal(subject.coverage, undefined);
  } finally {
    release.resolve(result);
    await subject.close();
  }
});

test("combined usage omits incomplete fields and summary usage uses raw provider totals only", () => {
  assert.deepEqual(combineContextUsage(
    { inputTokens: 10, outputTokens: 20, totalTokens: 30 },
    [
      { reservedInputTokens: 4096, reservedOutputTokens: 512, reported: { inputTokens: 1, outputTokens: 2, totalTokens: 3 } },
      { reservedInputTokens: 4096, reservedOutputTokens: 512, reported: { outputTokens: 4, totalTokens: 5 } },
    ],
  ), { outputTokens: 26, totalTokens: 38 });
  assert.equal(combineContextUsage(undefined, []), undefined);

  assert.deepEqual(reportedSummaryUsage({}), {});
  assert.deepEqual(reportedSummaryUsage({ inputTokens: 4, outputTokens: 5 }), {},
    "Normalized counters without raw provider evidence are not reports");
  assert.deepEqual(reportedSummaryUsage({ raw: { raw: { usage: { total_tokens: 0 } } } }), { totalTokens: 0 });
  assert.deepEqual(reportedSummaryUsage({ inputTokens: 4, outputTokens: 0,
    raw: { raw: { prompt_tokens: 4, total_tokens: 9 } } }), { inputTokens: 4, totalTokens: 9 });
});

test("summary usage never promotes SDK defaults or invalid raw counts into provider reports", () => {
  const normalized = { inputTokens: 0, outputTokens: 0 };
  for (const raw of [undefined, {}, { raw: {} }, { raw: { prompt_tokens: null, completion_tokens: -1 } },
    { raw: { prompt_tokens: 1.5, completion_tokens: 1_000_000_001, total_tokens: Infinity } }]) {
    assert.deepEqual(reportedSummaryUsage({ ...normalized, raw }), {});
  }
  assert.deepEqual(reportedSummaryUsage({ ...normalized, raw: {
    raw: { prompt_tokens: 0, completion_tokens: 0, total_tokens: 0 },
  } }), { inputTokens: 0, outputTokens: 0, totalTokens: 0 });
  assert.deepEqual(reportedSummaryUsage({ ...normalized, raw: {
    raw: { prompt_tokens: 12 },
  } }), { inputTokens: 12 });
  assert.deepEqual(reportedSummaryUsage({ ...normalized, raw: {
    raw: { completion_tokens: 7 },
  } }), { outputTokens: 7 });
});

test("whole-run usage rejects invalid values before summing and omits overflowing fields", () => {
  assert.equal(combineReportedTokenUsage([]), undefined);
  assert.equal(combineReportedTokenUsage([{ inputTokens: 1 }, undefined]), undefined);
  for (const invalid of [-1, 0.5, NaN, Infinity, 1_000_000_001]) {
    assert.equal(combineReportedTokenUsage([{ inputTokens: invalid }, { inputTokens: 1 - invalid }]), undefined);
  }
  assert.deepEqual(combineReportedTokenUsage([
    { inputTokens: 1_000_000_000, outputTokens: 0 },
    { inputTokens: 1, outputTokens: 0 },
  ]), { outputTokens: 0 });
  assert.deepEqual(combineReportedTokenUsage([{ totalTokens: 1_000_000_000 }]), { totalTokens: 1_000_000_000 });
});
