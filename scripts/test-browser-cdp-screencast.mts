import assert from "node:assert/strict";
import {
  BrowserCdpScreencast,
  type BrowserCdpSocket,
} from "../browser-broker/cdp-screencast";

class FakeSocket implements BrowserCdpSocket {
  readyState = 0;
  readonly sent: Array<{ id: number; method: string; params?: Record<string, unknown> }> = [];
  readonly listeners = new Map<string, Set<(event: unknown) => void>>();

  addEventListener(type: "open" | "message" | "close" | "error", listener: (event: unknown) => void) {
    const values = this.listeners.get(type) ?? new Set();
    values.add(listener);
    this.listeners.set(type, values);
  }
  removeEventListener(type: "open" | "message" | "close" | "error", listener: (event: unknown) => void) {
    this.listeners.get(type)?.delete(listener);
  }
  send(data: string) {
    const command = JSON.parse(data) as { id: number; method: string; params?: Record<string, unknown> };
    this.sent.push(command);
    if (command.method === "Page.enable" || command.method === "Page.startScreencast") {
      queueMicrotask(() => this.emit("message", { data: JSON.stringify({ id: command.id, result: {} }) }));
    } else if (command.method === "Page.captureScreenshot") {
      queueMicrotask(() => this.emit("message", {
        data: JSON.stringify({ id: command.id, result: { data: Buffer.from([8, 9, 10]).toString("base64") } }),
      }));
    } else if (command.method === "Page.getLayoutMetrics") {
      queueMicrotask(() => this.emit("message", {
        data: JSON.stringify({ id: command.id, result: { cssVisualViewport: { clientWidth: 1_440, clientHeight: 900 } } }),
      }));
    }
  }
  close() {
    this.readyState = 3;
    this.emit("close", {});
  }
  open() {
    this.readyState = 1;
    this.emit("open", {});
  }
  frame(sessionId: number, bytes: number[]) {
    this.emit("message", {
      data: JSON.stringify({
        method: "Page.screencastFrame",
        params: {
          data: Buffer.from(bytes).toString("base64"),
          sessionId,
          metadata: { deviceWidth: 1_280, deviceHeight: 720 },
        },
      }),
    });
  }
  emit(type: string, event: unknown) {
    for (const listener of this.listeners.get(type) ?? []) listener(event);
  }
}

assert.throws(
  () => new BrowserCdpScreencast({
    webSocketUrl: "https://example.com/devtools/page/1",
    signal: new AbortController().signal,
    socketFactory: () => new FakeSocket(),
  }),
  /WebSocket URL/,
  "non-WebSocket CDP endpoints must be rejected before connection",
);

const socket = new FakeSocket();
const abort = new AbortController();
const stream = new BrowserCdpScreencast({
  webSocketUrl: "ws://browser.internal/devtools/page/fusion-session",
  signal: abort.signal,
  quality: 82,
  maxWidth: 1_440,
  maxHeight: 900,
  socketFactory: () => socket,
});
const started = stream.start();
socket.open();
await started;
assert.deepEqual(socket.sent.slice(0, 2).map((value) => value.method), ["Page.enable", "Page.startScreencast"]);
assert.deepEqual(socket.sent[1]?.params, {
  format: "jpeg",
  quality: 82,
  maxWidth: 1_440,
  maxHeight: 900,
  everyNthFrame: 5,
});

const bootstrap = await stream.captureScreenshot();
assert.deepEqual(bootstrap.data, Uint8Array.from([8, 9, 10]));
assert.deepEqual(bootstrap.metadata, { deviceWidth: 1_440, deviceHeight: 900 });
assert.doesNotThrow(() => bootstrap.ack(), "a bootstrap screenshot has no screencast acknowledgement");

const framePromise = stream.nextFrame();
socket.frame(17, [1, 2, 3, 4]);
const frame = await framePromise;
assert.deepEqual(frame.data, Uint8Array.from([1, 2, 3, 4]));
assert.equal(frame.mimeType, "image/jpeg");
assert.equal(
  socket.sent.filter((value) => value.method === "Page.screencastFrameAck").length,
  0,
  "receiving a frame must not acknowledge it before downstream acceptance",
);
frame.ack();
frame.ack();
assert.deepEqual(
  socket.sent.filter((value) => value.method === "Page.screencastFrameAck").map((value) => value.params),
  [{ sessionId: 17 }],
  "acknowledgement must be explicit and idempotent",
);

const cancelled = stream.nextFrame();
abort.abort();
await assert.rejects(cancelled, /cancelled/);

console.log("Fusion native CDP screencast transport regression passed.");
