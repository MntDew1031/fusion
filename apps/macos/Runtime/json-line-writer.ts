import type { Writable } from "node:stream";

function waitForDrain(stream: Writable) {
  return new Promise<void>((resolve, reject) => {
    const cleanup = () => {
      stream.off("drain", onDrain);
      stream.off("close", onClose);
      stream.off("error", onError);
    };
    const onDrain = () => {
      cleanup();
      resolve();
    };
    const onClose = () => {
      cleanup();
      reject(new Error("Native runtime output closed before draining."));
    };
    const onError = () => {
      cleanup();
      reject(new Error("Native runtime output failed before draining."));
    };
    stream.once("drain", onDrain);
    stream.once("close", onClose);
    stream.once("error", onError);
  });
}

/**
 * Serializes protocol frames and propagates stdout backpressure to the model
 * stream. The queue bound is checked before retaining another serialized line.
 */
export class BoundedSerializedJsonLineWriter {
  readonly #stream: Writable;
  readonly #maximumFrameBytes: number;
  readonly #maximumQueuedBytes: number;
  #queuedBytes = 0;
  #tail: Promise<void> = Promise.resolve();
  #failed = false;

  constructor(
    stream: Writable,
    maximumFrameBytes: number,
    maximumQueuedBytes: number = maximumFrameBytes * 2 + 2,
  ) {
    this.#stream = stream;
    this.#maximumFrameBytes = maximumFrameBytes;
    this.#maximumQueuedBytes = maximumQueuedBytes;
  }

  async write(output: unknown) {
    if (this.#failed || this.#stream.destroyed) {
      throw new Error("Native runtime output is unavailable.");
    }
    const line = `${JSON.stringify(output)}\n`;
    const byteLength = Buffer.byteLength(line, "utf8");
    if (byteLength > this.#maximumFrameBytes) {
      throw new Error("Native runtime output frame exceeds its limit.");
    }
    if (this.#queuedBytes + byteLength > this.#maximumQueuedBytes) {
      throw new Error("Native runtime output queue exceeds its limit.");
    }
    this.#queuedBytes += byteLength;

    const operation = this.#tail.then(async () => {
      if (this.#failed || this.#stream.destroyed) {
        throw new Error("Native runtime output is unavailable.");
      }
      if (!this.#stream.write(line, "utf8")) {
        await waitForDrain(this.#stream);
      }
    }).catch(() => {
      this.#failed = true;
      throw new Error("Native runtime output is unavailable.");
    }).finally(() => {
      this.#queuedBytes -= byteLength;
    });

    this.#tail = operation.catch(() => {});
    await operation;
  }
}
