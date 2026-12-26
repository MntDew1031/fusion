import assert from "node:assert/strict";
import { BrowserSessionContinuity } from "../src/lib/browser-session-continuity";

const example = { ownerId: "user_example", threadId: "thread-a", workspaceKey: "example-compute-5" };
const demo = { ownerId: "user_demo", threadId: "thread-a", workspaceKey: "example-compute-5" };
const otherChat = { ownerId: "user_example", threadId: "thread-b", workspaceKey: "example-compute-5" };
const continuity = new BrowserSessionContinuity({ maxEntries: 2, ttlMs: 1_000 });

assert.equal(continuity.remember(example, "https://example.com/docs?q=browser#private-fragment", 1_000), true);
assert.equal(continuity.recall(example, 1_100), "https://example.com/docs?q=browser");
assert.equal(continuity.recall(demo, 1_100), null, "destinations must be isolated by WorkOS owner");
assert.equal(continuity.recall(otherChat, 1_100), null, "destinations must be isolated by chat");
assert.equal(continuity.remember(example, "about:blank", 1_200), false, "blank pages must never replace a recoverable destination");
assert.equal(continuity.remember(example, "https://user:secret@example.com/", 1_200), false, "credential-bearing URLs must never be retained");

let navigations = 0;
const navigate = async (url: string) => {
  navigations += 1;
  assert.equal(url, "https://example.com/docs?q=browser");
  await Promise.resolve();
};
const [firstRestore, joinedRestore] = await Promise.all([
  continuity.restore(example, "about:blank", navigate, 1_300),
  continuity.restore(example, "about:blank", navigate, 1_300),
]);
assert.equal(firstRestore, true);
assert.equal(joinedRestore, true);
assert.equal(navigations, 1, "concurrent panes must join one worker recovery navigation");

assert.equal(await continuity.restore(example, "https://example.com/next", navigate, 1_400), false);
assert.equal(continuity.recall(example, 1_400), "https://example.com/next");
assert.equal(continuity.recall(example, 2_401), null, "stale destinations must expire");

continuity.remember(example, "https://example.com/a", 3_000);
continuity.remember(demo, "https://example.com/b", 3_001);
continuity.remember(otherChat, "https://example.com/c", 3_002);
assert.equal(continuity.size(), 2, "the destination ledger must remain bounded");
assert.equal(continuity.recall(example, 3_002), null, "the least-recent destination must be evicted first");
continuity.forget(demo);
assert.equal(continuity.recall(demo, 3_002), null);

console.log("Fusion browser session continuity regression passed.");
