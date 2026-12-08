import assert from "node:assert/strict";
import {
  BrowserFrameStreamDecoder,
  encodeBrowserFrameStreamPacket,
  type BrowserFrameStreamHeader,
} from "../src/lib/browser-frame-stream-protocol";

const header: BrowserFrameStreamHeader = {
  version: 1,
  revision: 42,
  mimeType: "image/jpeg",
  width: 1_280,
  height: 720,
  source: "capture",
  capturedAt: 1_234,
  durationMs: 87,
};
const packet = encodeBrowserFrameStreamPacket(header, Uint8Array.from([1, 2, 3, 4]));

const fragmented = new BrowserFrameStreamDecoder();
assert.deepEqual(fragmented.push(packet.subarray(0, 3)), []);
assert.deepEqual(fragmented.push(packet.subarray(3, 11)), []);
const decoded = fragmented.push(packet.subarray(11));
assert.equal(decoded.length, 1);
assert.deepEqual(decoded[0]?.header, header);
assert.deepEqual(decoded[0]?.data, Uint8Array.from([1, 2, 3, 4]));

const joined = new BrowserFrameStreamDecoder().push(Uint8Array.from([...packet, ...packet]));
assert.equal(joined.length, 2, "one network chunk may contain multiple complete frames");

const hostileHeader = Uint8Array.from([0, 1, 0, 1]);
assert.throws(
  () => new BrowserFrameStreamDecoder().push(hostileHeader),
  /header length/,
  "hostile lengths must be rejected before frame-sized allocation",
);

console.log("Fusion browser frame stream protocol regression passed.");
