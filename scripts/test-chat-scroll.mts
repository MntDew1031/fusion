import assert from "node:assert/strict";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { distanceFromScrollEnd, isNearScrollEnd, reduceChatScrollOwnership, type ChatScrollEvent, type ChatScrollOwnership } from "../src/lib/chat-scroll.ts";

assert.equal(distanceFromScrollEnd({ scrollTop: 700, scrollHeight: 1_000, clientHeight: 300 }), 0);
assert.equal(distanceFromScrollEnd({ scrollTop: 560, scrollHeight: 1_000, clientHeight: 300 }), 140);
assert.equal(isNearScrollEnd({ scrollTop: 610, scrollHeight: 1_000, clientHeight: 300 }), true);
assert.equal(isNearScrollEnd({ scrollTop: 580, scrollHeight: 1_000, clientHeight: 300 }), false);
assert.equal(isNearScrollEnd({ scrollTop: 0, scrollHeight: 80, clientHeight: 100 }), true);

const detachedReaderTrace: readonly ChatScrollEvent[] = [
  { type: "reader-scroll", nearEnd: false },
  { type: "content-change" },
  { type: "content-change" },
  { type: "content-change" },
];

let ownership: ChatScrollOwnership = "following";
let detachedScrollRequests = 0;
for (const event of detachedReaderTrace) {
  const transition = reduceChatScrollOwnership(ownership, event);
  ownership = transition.ownership;
  if (event.type === "content-change" && transition.requestScroll) {
    detachedScrollRequests += 1;
  }
}

assert.equal(ownership, "detached");
assert.equal(
  detachedScrollRequests,
  0,
  "stream events must never force-scroll a detached reader",
);

const returnTransition = reduceChatScrollOwnership(ownership, {
  type: "return-to-latest",
});
assert.deepEqual(returnTransition, {
  ownership: "following",
  requestScroll: true,
});
assert.equal(
  reduceChatScrollOwnership(returnTransition.ownership, {
    type: "content-change",
  }).requestScroll,
  true,
  "content may follow again only after an explicit return to latest",
);

console.log("chat scroll regression passed");
