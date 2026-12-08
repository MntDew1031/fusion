import assert from "node:assert/strict";
import { test } from "node:test";
import { setTimeout as delay } from "node:timers/promises";
import { browserAgentToolName, isBrowserAgentToolName } from "../src/lib/browser-tool-policy";

const modulePath = "../browser-broker/dispatch.ts";
const broker = await import(modulePath).catch((error) => {
  if (error.code !== "ERR_MODULE_NOT_FOUND") throw error;
  return null;
});
function queue() {
  assert.ok(broker, "the broker must own a cancellable dispatch queue");
  return new broker.BrowserDispatch(8);
}
function deferred() {
  let resolve!: () => void;
  const promise = new Promise<void>((finish) => { resolve = finish; });
  return { promise, resolve };
}

function restartFenced(dispatch: ReturnType<typeof queue>, disconnect: () => Promise<void>) {
  return Promise.resolve().then(() => dispatch.reset(disconnect));
}

test("an unconfirmed action fences until reset tears down the old session", async () => {
  const dispatch = queue();
  const old = dispatch.epoch;
  await assert.rejects(dispatch.run(old, null, true, async () => {
    dispatch.fence();
    throw new Error("synthetic upstream error");
  }), /synthetic upstream error/);
  await assert.rejects(dispatch.run(dispatch.epoch, null, true, async () => assert.fail("fenced dispatch")), /unconfirmed/);
  await assert.rejects(dispatch.claim(60_000), /finishing/);
  await assert.rejects(restartFenced(dispatch, async () => { throw new Error("teardown failed"); }), /teardown failed/);
  await assert.rejects(dispatch.claim(60_000), /finishing/);
  await restartFenced(dispatch, async () => {
    await assert.rejects(dispatch.claim(60_000), /finishing/);
  });
  assert.notDeepEqual(dispatch.epoch, old);
  assert.equal((await dispatch.claim(60_000)).mode, "user");
  dispatch.release();
  await assert.rejects(dispatch.run(dispatch.epoch, null, true, async () => assert.fail("missing snapshot")), /fresh snapshot/i);
});

test("a torn-down fenced session releases its slot", async () => {
  const dispatch = queue();
  dispatch.fence();
  assert.equal(dispatch.canEvict, false);
  await restartFenced(dispatch, async () => { assert.equal(dispatch.canEvict, false); });
  assert.equal(dispatch.canEvict, true);
});

test("recovery never starts teardown while an action is still running", async () => {
  const dispatch = queue();
  const entered = deferred();
  const finished = deferred();
  const running = dispatch.run(dispatch.epoch, null, true, async () => {
    dispatch.fence();
    entered.resolve();
    await finished.promise;
  });
  await entered.promise;
  let teardowns = 0;
  const teardown = async () => { teardowns += 1; };
  try {
    await assert.rejects(restartFenced(dispatch, teardown), /unsettled/);
    assert.equal(teardowns, 0);
  } finally {
    finished.resolve();
    await running;
  }
  await restartFenced(dispatch, teardown);
  assert.equal(teardowns, 1);
});

test("a queue deadline cancels before dispatch to the synthetic runtime", async () => {
  const dispatch = queue();
  const slow = deferred();
  const first = dispatch.run(dispatch.epoch, null, false, () => slow.promise);
  const started = deferred();
  const deadline = AbortSignal.timeout(15);
  const keepAlive = delay(20);
  const second = dispatch.run(dispatch.epoch, deadline, true, async () => started.resolve());
  await assert.rejects(second, /timeout|timed out/i);
  slow.resolve();
  await Promise.all([first, keepAlive]);
  assert.equal(await Promise.race([started.promise.then(() => true), delay(0, false)]), false);
});

test("takeover revokes every queued action with the control message", async () => {
  const dispatch = queue();
  const slow = deferred();
  const entered = deferred();
  const first = dispatch.run(dispatch.epoch, null, true, async () => { entered.resolve(); await slow.promise; });
  await entered.promise;
  const pending = [false, true].map((agent) => dispatch.run(dispatch.epoch, null, agent, async () => assert.fail("stale work reached runtime")));
  const rejected = pending.map((action) => assert.rejects(action, /user has control/i));
  const claim = dispatch.claim(60_000);
  await Promise.all(rejected);
  slow.resolve();
  await first;
  assert.equal((await claim).mode, "user");
});

test("takeover confirms an empty queue only after the running action settles", async () => {
  const dispatch = queue();
  const slow = deferred();
  const entered = deferred();
  const first = dispatch.run(dispatch.epoch, null, true, async () => { entered.resolve(); await slow.promise; });
  await entered.promise;
  const claim = dispatch.claim(60_000);
  assert.equal(await Promise.race([claim.then(() => true), delay(10, false)]), false);
  assert.equal(dispatch.state().mode, "shared");
  slow.resolve();
  await first;
  assert.equal((await claim).mode, "user");
  assert.equal(dispatch.depth, 0);
});

test("client disconnect cancels its queued work without running it", async () => {
  const dispatch = queue();
  const slow = deferred();
  const first = dispatch.run(dispatch.epoch, null, false, () => slow.promise);
  const disconnected = new AbortController();
  const second = dispatch.run(dispatch.epoch, disconnected.signal, true, async () => assert.fail("disconnected work reached runtime"));
  const rejected = assert.rejects(second, /client disconnected/i);
  disconnected.abort(new Error("Client disconnected"));
  await rejected;
  slow.resolve();
  await first;
});

test("handback fences old permits and requires a fresh agent snapshot", async () => {
  const dispatch = queue();
  const oldEpoch = dispatch.epoch;
  await dispatch.claim(60_000);
  dispatch.release();
  await assert.rejects(dispatch.run(oldEpoch, null, true, async () => assert.fail("old permit reached runtime")), /user has control/i);
  const fresh = dispatch.epoch;
  const tool = "mcp_browser_browser_take_screenshot";
  const staleApproval = browserAgentToolName(tool, oldEpoch.leaseId);
  const currentApproval = browserAgentToolName(tool, fresh.leaseId);
  assert.notEqual(staleApproval, currentApproval);
  assert.match(currentApproval, /^[A-Za-z0-9_-]{1,64}$/);
  assert.equal(isBrowserAgentToolName(currentApproval), true);
  assert.equal(isBrowserAgentToolName(tool), true);
  assert.equal(isBrowserAgentToolName("mcp_browser_01234567_browser_take_screenshot"), false);
  await assert.rejects(dispatch.run(fresh, null, true, async () => assert.fail("action reached runtime before new snapshot")), /fresh snapshot/i);
  const calls: string[] = [];
  await dispatch.run(fresh, null, true, async () => { calls.push("new snapshot"); }, true);
  assert.equal(dispatch.needsSnapshot, false);
  await dispatch.run(fresh, null, true, async () => { calls.push("new action"); });
  assert.deepEqual(calls, ["new snapshot", "new action"]);
});

test("lease expiry invalidates its generation and restores shared mode", async () => {
  const dispatch = queue();
  await dispatch.claim(5);
  const held = dispatch.epoch;
  await delay(10);
  assert.equal(dispatch.state().mode, "shared");
  assert.notDeepEqual(dispatch.epoch, held);
});

test("a takeover deadline reports busy while a running action remains unsettled", async () => {
  assert.ok(broker);
  const dispatch = new broker.BrowserDispatch(8, 15);
  const slow = deferred();
  const entered = deferred();
  const first = dispatch.run(dispatch.epoch, null, true, async () => { entered.resolve(); await slow.promise; });
  await entered.promise;
  await assert.rejects(dispatch.claim(60_000), /still finishing/i);
  assert.equal(dispatch.state().mode, "shared");
  slow.resolve();
  await first;
  assert.equal((await dispatch.claim(60_000)).mode, "user");
  dispatch.release();
});
