import assert from "node:assert/strict";
import { BrowserFrameBroker, browserFrameKey, type BrowserFrameValue } from "../src/lib/browser-frame-broker";

const frame = (value: number): BrowserFrameValue => ({
  src: `data:image/jpeg;base64,${Buffer.from([value]).toString("base64")}`,
  data: Buffer.from([value]),
  mimeType: "image/jpeg",
  width: 1_280,
  height: 720,
});

{
  const broker = new BrowserFrameBroker({ maxAgeMs: 200, maxEntries: 4 });
  let captures = 0;
  let release!: () => void;
  const gate = new Promise<void>((resolve) => { release = resolve; });
  const capture = async () => {
    captures += 1;
    await gate;
    return frame(captures);
  };
  const first = broker.read("session", capture, 1_000);
  const second = broker.read("session", capture, 1_001);
  assert.equal(captures, 1, "concurrent reads should share one capture");
  release();
  assert.equal((await first).source, "capture");
  assert.equal((await second).source, "inflight");
  const cached = await broker.read("session", capture, Date.now());
  assert.equal(cached.source, "cache");
  assert.equal(captures, 1);
}

{
  const broker = new BrowserFrameBroker({ maxAgeMs: 10_000 });
  let captures = 0;
  const capture = async () => frame(++captures);
  const initial = await broker.read("session", capture);
  broker.invalidate("session");
  const refreshed = await broker.read("session", capture);
  assert.equal(initial.revision, 1);
  assert.equal(refreshed.revision, 2);
  assert.equal(captures, 2, "an action invalidation should force a fresh frame");
}

{
  const broker = new BrowserFrameBroker({ maxAgeMs: 0 });
  let captures = 0;
  const capture = async () => {
    captures += 1;
    return frame(7);
  };
  const initial = await broker.read("session", capture, 1);
  const unchanged = await broker.read("session", capture, Date.now() + 1_000);
  assert.equal(captures, 2, "an expired frame should be recaptured");
  assert.equal(unchanged.revision, initial.revision, "byte-identical captures should preserve their revision");
}

{
  const broker = new BrowserFrameBroker({ maxAgeMs: 10_000 });
  let captures = 0;
  let releaseFirst!: () => void;
  const firstGate = new Promise<void>((resolve) => { releaseFirst = resolve; });
  const first = broker.read("session", async () => {
    captures += 1;
    await firstGate;
    return frame(1);
  });
  broker.invalidate("session");
  const second = broker.read("session", async () => frame(++captures));
  releaseFirst();
  await first;
  const current = await second;
  assert.equal(captures, 2, "a post-action read must not join a pre-action capture");
  assert.equal(current.frame.data[0], 2);
}

{
  const broker = new BrowserFrameBroker({ maxEntries: 2 });
  const capture = async () => frame(1);
  await broker.read("a", capture, 1);
  await broker.read("b", capture, 2);
  await broker.read("c", capture, 3);
  assert.equal(broker.size(), 2, "the process-local cache must remain bounded");
}

assert.notEqual(
  browserFrameKey("ab", "c", "d"),
  browserFrameKey("a", "bc", "d"),
  "session keys must preserve component boundaries",
);

console.log("browser frame broker checks passed");
