import {
  BoundedJsonLineDecoder,
  NATIVE_RUNTIME_SECRET_ENV,
  NativeRuntimeProtocol,
  RUNTIME_LIMITS,
  parseBootstrapSecret,
  type RuntimeOutput,
} from "./protocol";
import { BoundedSerializedJsonLineWriter } from "./json-line-writer";
import { BoundedMemoryGalaxyFrameDecoder, MEMORY_GALAXY_LIMITS } from "./memory-galaxy";
import { MemoryGalaxyService } from "./memory-galaxy-protocol";
import { once } from "node:events";

// stdout is the authenticated parent/child protocol. Third-party provider
// loggers can include prompt/request details, so suppress ambient console output
// entirely. Fatal child diagnostics below use a fixed string on stderr.
console.log = () => {};
console.info = () => {};
console.debug = () => {};
console.warn = () => {};
console.error = () => {};

const serviceMode = process.argv.length === 3 && process.argv[2] === "--memory-galaxy-service";
if (process.argv.length > 2 && !serviceMode) {
  process.stderr.write("Fusion native runtime mode is unavailable.\n");
  process.exit(64);
}

const writer = new BoundedSerializedJsonLineWriter(
  process.stdout,
  RUNTIME_LIMITS.maxResponseFrameBytes + 1,
);

let serviceTail = Promise.resolve();
let serviceQueuedBytes = 0;
function emit(output: RuntimeOutput) {
  if (!serviceMode) return writer.write(output);
  const payload = Buffer.from(JSON.stringify(output));
  if (payload.length > MEMORY_GALAXY_LIMITS.responseFrameBytes
    || serviceQueuedBytes + payload.length + 4 > (MEMORY_GALAXY_LIMITS.responseFrameBytes + 4) * 2) {
    throw new Error("Native runtime output frame exceeds its limit.");
  }
  const frame = Buffer.allocUnsafe(payload.length + 4);
  frame.writeUInt32BE(payload.length, 0);
  payload.copy(frame, 4);
  serviceQueuedBytes += frame.length;
  const operation = serviceTail.then(async () => {
    if (process.stdout.destroyed) throw new Error("Native runtime output is unavailable.");
    if (!process.stdout.write(frame)) {
      const controller = new AbortController();
      try {
        await Promise.race([once(process.stdout, "drain", { signal: controller.signal }),
          once(process.stdout, "close", { signal: controller.signal }).then(() => {
            throw new Error("Native runtime output closed before draining.");
          })]);
      } finally { controller.abort(); }
    }
  }).finally(() => { serviceQueuedBytes -= frame.length; });
  serviceTail = operation.catch(() => {});
  return operation;
}

let encodedBootstrapSecret: string | undefined = process.env[NATIVE_RUNTIME_SECRET_ENV];
delete process.env[NATIVE_RUNTIME_SECRET_ENV];
let bootstrapSecret: Buffer;
try {
  bootstrapSecret = parseBootstrapSecret(encodedBootstrapSecret);
} catch {
  encodedBootstrapSecret = undefined;
  process.stderr.write("Fusion native runtime authentication is unavailable.\n");
  process.exit(78);
}
encodedBootstrapSecret = undefined;

const protocol = serviceMode ? new MemoryGalaxyService(bootstrapSecret, emit) : new NativeRuntimeProtocol(
    bootstrapSecret,
    async (...args) => {
      // Delay Mastra/provider loading until after the bootstrap secret has been
      // removed from process.env and the channel has authenticated.
      const { generateNativeLocalResponse } = await import("./mastra-engine");
      return generateNativeLocalResponse(...args);
    },
    emit,
  );
bootstrapSecret.fill(0);
const decoder = serviceMode ? new BoundedMemoryGalaxyFrameDecoder() : new BoundedJsonLineDecoder();

function dispatch(events: ReturnType<BoundedJsonLineDecoder["feed"]>) {
  for (const event of events) {
    if (event.type === "frame-too-large") protocol.frameTooLarge();
    else if (protocol instanceof NativeRuntimeProtocol) protocol.receive(event.value);
  }
  if (protocol.isRejected) setImmediate(() => process.exit(78));
}

process.stdin.on("data", (chunk: Buffer) => {
  if (decoder instanceof BoundedMemoryGalaxyFrameDecoder) {
    try { for (const frame of decoder.feed(chunk)) protocol.receive(frame); }
    catch { protocol.frameTooLarge(); }
    if (protocol.isRejected) setImmediate(() => process.exit(78));
  } else dispatch(decoder.feed(chunk));
});
process.stdin.on("end", () => {
  if (decoder instanceof BoundedMemoryGalaxyFrameDecoder) {
    try { decoder.end(); } catch { protocol.frameTooLarge(); }
  } else dispatch(decoder.end());
  protocol.close();
});
process.stdin.on("error", () => {
  protocol.close();
  process.exitCode = 1;
});

for (const signal of ["SIGINT", "SIGTERM"] as const) {
  process.once(signal, () => {
    protocol.close();
    process.exit(signal === "SIGINT" ? 130 : 143);
  });
}

process.on("uncaughtException", () => {
  protocol.close();
  process.stderr.write("Fusion native runtime stopped after an unexpected failure.\n");
  process.exit(1);
});
process.on("unhandledRejection", () => {
  protocol.close();
  process.stderr.write("Fusion native runtime stopped after an unexpected failure.\n");
  process.exit(1);
});

protocol.start();
