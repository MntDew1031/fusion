import assert from "node:assert/strict";
import { Writable } from "node:stream";
import { test } from "node:test";
import { BoundedSerializedJsonLineWriter } from "../json-line-writer";

class GatedWritable extends Writable {
  readonly chunks: string[] = [];
  readonly callbacks: Array<() => void> = [];

  constructor() {
    super({ highWaterMark: 1 });
  }

  override _write(chunk: Buffer, _encoding: BufferEncoding, callback: (error?: Error | null) => void) {
    this.chunks.push(chunk.toString("utf8"));
    this.callbacks.push(callback);
  }

  release() {
    this.callbacks.shift()?.();
  }
}

async function waitFor(predicate: () => boolean) {
  const deadline = Date.now() + 1_000;
  while (!predicate()) {
    if (Date.now() >= deadline) throw new Error("Timed out waiting for writer state");
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
}

test("serialized writer waits for drain and preserves frame order", async () => {
  const destination = new GatedWritable();
  const writer = new BoundedSerializedJsonLineWriter(destination, 1_024);
  const first = writer.write({ sequence: 1, text: "first" });
  const second = writer.write({ sequence: 2, text: "second" });

  await waitFor(() => destination.callbacks.length === 1);
  assert.deepEqual(destination.chunks, ['{"sequence":1,"text":"first"}\n']);
  destination.release();
  await first;
  await waitFor(() => destination.callbacks.length === 1);
  assert.deepEqual(destination.chunks, [
    '{"sequence":1,"text":"first"}\n',
    '{"sequence":2,"text":"second"}\n',
  ]);
  destination.release();
  await second;
});

test("serialized writer rejects retained output beyond its queue bound", async () => {
  const destination = new GatedWritable();
  const writer = new BoundedSerializedJsonLineWriter(destination, 1_024, 90);
  const first = writer.write({ text: "x".repeat(50) });
  await waitFor(() => destination.callbacks.length === 1);
  await assert.rejects(writer.write({ text: "y".repeat(50) }), /queue exceeds/);
  destination.release();
  await first;
});

test("serialized writer rejects when output closes before drain", async () => {
  const destination = new GatedWritable();
  const writer = new BoundedSerializedJsonLineWriter(destination, 1_024);
  const pending = writer.write({ sequence: 1, text: "will not drain" });
  await waitFor(() => destination.callbacks.length === 1);
  destination.destroy();
  await assert.rejects(pending, /output is unavailable/);
});
