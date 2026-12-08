import assert from "node:assert/strict";
import { test } from "node:test";
import { NativeContextCoordinator } from "../../../../src/mastra/native-context-coordinator";
import { inspectOriginalContext, coverOriginalCycles, projectOriginalContext, NativeContextError } from "../../../../src/mastra/native-context-cycles";
import { accountSerializedProviderBody, type ContextBudgetPolicy } from "../../../../src/mastra/native-context-budget";

const policy: ContextBudgetPolicy = { version: 1, capacityTokens: 4096, outputReserveTokens: 512,
  capacityProvenance: "manual", accountingPolicy: "estimated-openai-compatible-body-v1" };
function group(id: string, tool = "readFile", size = 8000) {
  return [{ role: "assistant", content: "Inspecting original " + id,
    tool_calls: [{ id, type: "function", function: { name: tool, arguments: JSON.stringify({ path: id + ".txt" }) } }] },
  { role: "tool", tool_call_id: id, content: JSON.stringify({ success: true, output: id.repeat(size) }) }];
}
function messages(count = 3) { return [{ role: "system", content: "System instructions" },
  { role: "user", content: "Read the project" }, ...Array.from({ length: count }, (_, i) => group(String(i))).flat()]; }
const body = (items = messages()) => JSON.stringify({ model: "synthetic", max_tokens: 512, messages: items });
const deferred = <T,>() => { let resolve!: (value: T) => void; const promise = new Promise<T>(r => { resolve = r; }); return { promise, resolve }; };
const result = { text: "Observed the earlier original files; do not repeat their reads.", finishReason: "stop" };

test("only a trusted exact pre-execution rejection admits malformed receipt targets", () => {
  const items = messages(2);
  const first = items[2] as { tool_calls: { function: { arguments: string } }[] };
  first.tool_calls[0].function.arguments = JSON.stringify({ path: 42 });
  const serialized = body(items);
  assert.throws(() => inspectOriginalContext(serialized), NativeContextError);
  assert.throws(() => inspectOriginalContext(serialized, () => false), NativeContextError);
  const rejected = inspectOriginalContext(serialized, (id, name, args) =>
    id === "0" && name === "readFile" && JSON.stringify(args) === '{"path":42}');
  assert.deepEqual(rejected.messages, JSON.parse(serialized).messages, "original wire evidence remains byte-for-byte represented");
  assert.equal(rejected.eligible[0].receipts[0].outcome, "failed-or-declined");
  assert.deepEqual({ ...rejected.eligible[0].receipts[0].target }, {});
  const wrongName = inspectOriginalContext.bind(null, serialized, (id, name) => id === "0" && name === "createFile");
  assert.throws(wrongName, NativeContextError);
});

test("selector preserves systems, latest user, newest and pending groups; rejects malformed graphs", () => {
  const items = messages();
  const original = inspectOriginalContext(body(items));
  const coverage = coverOriginalCycles(original)!;
  assert.equal(coverage.cycleCount, 2);
  assert.equal(coverage.start, 2); assert.equal(coverage.end, 6);
  const projected = projectOriginalContext(original, coverage, "summary");
  assert.deepEqual(projected.slice(0, 2), items.slice(0, 2));
  assert.deepEqual(projected.slice(-2), items.slice(-2));
  assert(Object.isFrozen(original.messages[2].tool_calls));
  const malformed = JSON.parse(body()); malformed.messages[3].tool_calls = group("foreign")[0].tool_calls;
  assert.throws(() => inspectOriginalContext(JSON.stringify(malformed)), NativeContextError);
  const duplicate = [...items, ...group("0")];
  assert.throws(() => inspectOriginalContext(body(duplicate)), NativeContextError);
  const pending = [...items, group("pending")[0]];
  const pendingContext = inspectOriginalContext(body(pending));
  const pendingProjection = projectOriginalContext(pendingContext, coverOriginalCycles(pendingContext)!, "summary");
  assert.deepEqual(pendingProjection.slice(-3), pending.slice(-3));
  const barrier = [...items.slice(0, 4), { role: "system", content: "Additional protected system" }, ...items.slice(4)];
  const barrierContext = inspectOriginalContext(body(barrier));
  const barrierProjection = projectOriginalContext(barrierContext, coverOriginalCycles(barrierContext)!, "summary");
  assert.deepEqual(barrierProjection.slice(3), barrier.slice(4));
});

test("completed parallel group is indivisible and submission/command uncertainty is deterministic", () => {
  const first = group("a", "browser_click", 1); const second = group("b", "runCommand", 1);
  const assistant = { ...first[0], tool_calls: [...first[0].tool_calls!, ...second[0].tool_calls!] };
  const items = [messages()[0], messages()[1], assistant, first[1], second[1], ...group("c", "readFile", 1)];
  const context = inspectOriginalContext(body(items));
  assert.equal(context.eligible.length, 1);
  assert.equal(context.eligible[0].end, 5);
  assert.deepEqual(context.eligible[0].receipts.map(r => r.outcome), ["submitted", "uncertain"]);
  assert.deepEqual(context.eligible[0].receipts.map(r => r.callId), ["a", "b"]);
});

test("original context admits all 96 workspace and 48 browser calls, then refuses another", () => {
  const groups = Array.from({ length: 144 }, (_, index) =>
    group(`mixed-${index}`, index < 96 ? "readFile" : "browser_snapshot", 1)).flat();
  const items = [messages()[0], messages()[1], ...groups];
  const context = inspectOriginalContext(body(items));
  assert.equal(context.eligible.length, 143);
  assert.equal(context.eligible.flatMap(cycle => cycle.receipts).length, 143);
  const projected = projectOriginalContext(context, coverOriginalCycles(context)!, "Earlier observations");
  assert.deepEqual(projected.slice(-2), items.slice(-2));
  assert.throws(() => inspectOriginalContext(body([...items, ...group("overflow", "browser_snapshot", 1)])),
    (error: unknown) => error instanceof NativeContextError && error.code === "invalid-history");
});

test("repeated preparation compacts exact original extensions and rejects changed previously protected source", async () => {
  const calls: string[] = []; const progress: string[] = [];
  const coordinator = new NativeContextCoordinator({ policy, signal: new AbortController().signal,
    summarize: async input => { calls.push(input); return result; }, progress: async p => { progress.push(p.phase); } });
  try {
    const firstBody = body(); const before = JSON.parse(firstBody).messages;
    const projected = await coordinator.prepare(firstBody, undefined);
    assert(calls.length > 0); assert.equal(coordinator.coverage?.cycleCount, 2);
    assert(accountSerializedProviderBody(JSON.stringify({ ...JSON.parse(firstBody), messages: projected }), policy).isAdmitted);
    assert.deepEqual(JSON.parse(firstBody).messages, before);
    const next = [...messages(), ...group("3")];
    await coordinator.prepare(body(next), undefined);
    assert.equal(coordinator.coverage?.cycleCount, 3);
    assert(progress.includes("summarizing")); assert(progress.includes("ready"));
    const altered = JSON.parse(body(next)).messages;
    altered[altered.length - 1].content = "changed previously protected result";
    altered.push(...group("4"));
    await assert.rejects(coordinator.prepare(body(altered), undefined), (e: unknown) => e instanceof NativeContextError && e.code === "source-changed");
    assert(coordinator.charges.every(c => c.reservedInputTokens === policy.capacityTokens && c.reported === undefined));
  } finally { await coordinator.close(); }
});

test("cancellation joins a held original summary and publishes no late coverage", async () => {
  const entered = deferred<void>(); const release = deferred<typeof result>();
  const controller = new AbortController(); let observedSignal: AbortSignal | undefined;
  const coordinator = new NativeContextCoordinator({ policy, signal: controller.signal,
    summarize: async (_input, signal) => { observedSignal = signal; entered.resolve(); return release.promise; } });
  const flight = coordinator.prepare(body(), undefined);
  const rejection = assert.rejects(flight);
  await entered.promise; controller.abort();
  let settled = false; const closing = coordinator.close().then(() => { settled = true; });
  await Promise.resolve(); assert.equal(settled, false); assert.equal(observedSignal?.aborted, true);
  assert.equal(coordinator.coverage, undefined);
  release.resolve(result); await rejection; await closing;
  assert.equal(settled, true); assert.equal(coordinator.coverage, undefined);
  assert.equal(coordinator.charges.length, 1);
});

test("reentrant progress close cannot escape flight ownership", async () => {
  const entered = deferred<void>(); const release = deferred<void>(); let closed = false;
  let closing: Promise<void> | undefined; let summaries = 0;
  const coordinator = new NativeContextCoordinator({ policy, signal: new AbortController().signal,
    summarize: async () => { summaries++; return result; },
    progress: async () => { closing = coordinator.close().then(() => { closed = true; }); entered.resolve(); await release.promise; } });
  const flight = coordinator.prepare(body(), undefined); const rejection = assert.rejects(flight);
  await entered.promise; await Promise.resolve(); assert.equal(closed, false);
  release.resolve(); await rejection; await closing;
  assert.equal(closed, true); assert.equal(summaries, 0);
});

test("failed summary retains charge and originals without publication; simultaneous preparation refuses", async () => {
  const entered = deferred<void>(); const release = deferred<void>(); let count = 0;
  const coordinator = new NativeContextCoordinator({ policy, signal: new AbortController().signal,
    summarize: async () => { count++; entered.resolve(); await release.promise; throw new Error("synthetic summary failure"); } });
  try {
    const flight = coordinator.prepare(body(), undefined); const failed = assert.rejects(flight);
    await entered.promise;
    await assert.rejects(coordinator.prepare(body(), undefined), NativeContextError);
    release.resolve(); await failed;
    assert.equal(count, 1); assert.equal(coordinator.coverage, undefined); assert.equal(coordinator.charges.length, 1);
  } finally { release.resolve(); await coordinator.close(); }
});

test("closing after admitted preparation starts still prevents publication through the provider seam", async () => {
  const { prepareNativeProviderMessages } = await import("../../../../src/mastra/native-provider-message-preparation");
  const controller = new AbortController();
  const coordinator = new NativeContextCoordinator({ policy, signal: controller.signal,
    summarize: async () => { throw new Error("No summary expected"); } });
  let closing: Promise<void> | undefined; let dispatched = false;
  const prepared = prepareNativeProviderMessages(body(messages(0)), controller.signal, (raw, signal) => {
    const flight = coordinator.prepare(raw, signal);
    queueMicrotask(() => { closing = coordinator.close(); });
    return flight;
  }).then(() => { dispatched = true; });
  await assert.rejects(prepared); await closing;
  assert.equal(dispatched, false); assert.equal(controller.signal.aborted, false);
});
