import assert from "node:assert/strict";
import { BrowserFrameFanout } from "../browser-broker/frame-fanout";

const fanout = new BrowserFrameFanout();
const fast: number[] = [];
const slow: number[] = [];
let slowWritable = false;

const fastSubscription = fanout.subscribe((packet) => {
  fast.push(packet[0] ?? -1);
  return true;
});
const slowSubscription = fanout.subscribe((packet) => {
  slow.push(packet[0] ?? -1);
  return slowWritable;
});

fanout.publish(Uint8Array.of(1));
fanout.publish(Uint8Array.of(2));
fanout.publish(Uint8Array.of(3));
assert.deepEqual(fast, [1, 2, 3], "a responsive viewer must receive every produced frame");
assert.deepEqual(slow, [1], "a backpressured viewer must not make the producer write history");

slowWritable = true;
slowSubscription.drain();
assert.deepEqual(slow, [1, 3], "a draining viewer must resume at the newest frame");

const late: number[] = [];
const lateSubscription = fanout.subscribe((packet) => {
  late.push(packet[0] ?? -1);
  return true;
});
assert.deepEqual(late, [3], "a remounted viewer must paint the latest shared frame immediately");

fastSubscription.unsubscribe();
slowSubscription.unsubscribe();
lateSubscription.unsubscribe();
assert.equal(fanout.size, 0);

console.log("Fusion browser frame fan-out regression passed.");
