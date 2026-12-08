import { createHash } from "node:crypto";
import { z } from "zod";
import { buildNativeMemoryGalaxyV2, decodeMemoryGalaxyResultV2, decodeMemoryGalaxySnapshotV2,
  MEMORY_GALAXY_LIMITS, type MemoryGalaxySnapshotV2 } from "./memory-galaxy";
import { NativeRuntimeProtocol, type MemoryGalaxyProtocolHandler, type RuntimeOutput } from "./protocol";

const requestId = z.string().regex(/^[A-Za-z0-9_-]{1,64}$/);
const operationId = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/);
const common = { requestId, operationId, version: z.literal(2) };
const begin = z.object({ ...common, type: z.literal("memory-galaxy-begin"), byteLength: z.number().int().min(1).max(MEMORY_GALAXY_LIMITS.inputBytes),
  sha256: z.string().regex(/^[a-f0-9]{64}$/), chunkCount: z.number().int().min(1).max(MEMORY_GALAXY_LIMITS.inputChunks) }).strict();
const chunk = z.object({ ...common, type: z.literal("memory-galaxy-chunk"), index: z.number().int().min(0).max(MEMORY_GALAXY_LIMITS.inputChunks - 1), data: z.string().max(43_692) }).strict();
const build = z.object({ ...common, type: z.literal("memory-galaxy-build") }).strict();
const read = z.object({ ...common, type: z.literal("memory-galaxy-read"), index: z.number().int().min(0).max(MEMORY_GALAXY_LIMITS.outputChunks - 1) }).strict();
const release = z.object({ ...common, type: z.literal("memory-galaxy-release") }).strict();
const ping = z.object({ type: z.literal("ping"), requestId }).strict();
const cancel = z.object({ type: z.literal("cancel"), requestId, targetRequestId: requestId }).strict();
const request = z.discriminatedUnion("type", [begin, chunk, build, read, release, ping, cancel]);
const failureCodes = new Set(["invalidSnapshot", "tooLarge", "cancelled", "deadline", "unavailable"]);

function base64(data: string, maximum: number) {
  if (!/^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/.test(data)) throw new Error("invalidSnapshot");
  const bytes = Buffer.from(data, "base64");
  if (bytes.length > maximum || bytes.toString("base64") !== data) throw new Error("invalidSnapshot");
  return bytes;
}
function hash(bytes: Uint8Array) { return createHash("sha256").update(bytes).digest("hex"); }

type Operation = { id: string; beginRequestId: string; lastRequestId: string; byteLength: number; sha256: string; chunkCount: number;
  chunks: Buffer[]; uploaded: number; nextIndex: number; output?: Buffer; nextRead: number; building: boolean;
  deadline: ReturnType<typeof setTimeout>; startedAt: number; controller: AbortController; closed: boolean };
type Emit = (payload: Record<string, unknown>) => Promise<void> | false;

class MemoryGalaxyHandler implements MemoryGalaxyProtocolHandler {
  #operation: Operation | null = null;
  #usedOperation = false;
  readonly #seen = new Set<string>();
  readonly #generate: (snapshot: MemoryGalaxySnapshotV2, signal: AbortSignal) => Promise<unknown> | unknown;
  readonly #reject: () => void;
  constructor(generate: (snapshot: MemoryGalaxySnapshotV2, signal: AbortSignal) => Promise<unknown> | unknown, reject: () => void) {
    this.#generate = generate;
    this.#reject = reject;
  }
  close() {
    const op = this.#operation;
    if (op) { clearTimeout(op.deadline); op.controller.abort(); op.chunks = []; op.output = undefined; op.closed = true; }
    this.#operation = null;
  }
  #send(emit: Emit, payload: Record<string, unknown>) {
    const emission = emit(payload);
    if (!emission) throw new Error("tooLarge");
    void emission.catch(() => this.#reject());
  }
  #failure(emit: Emit, requestIdValue: string, code: string) {
    const op = this.#operation;
    const fixed = failureCodes.has(code) ? code : "invalidSnapshot";
    if (!op) {
      this.#send(emit, { type: "failure", requestId: requestIdValue, code: "invalid-request", message: "Invalid memory galaxy request." });
      this.#reject();
      return;
    }
    this.#send(emit, { type: "memory-galaxy-failure", requestId: requestIdValue, operationId: op.id, version: 2, code: fixed });
    this.close();
  }
  receive(candidate: unknown, emit: Emit) {
    const parsed = request.safeParse(candidate);
    const raw = candidate && typeof candidate === "object" ? candidate as Record<string, unknown> : {};
    const requestIdValue = typeof raw.requestId === "string" && requestId.safeParse(raw.requestId).success ? raw.requestId : "unknown";
    if (!parsed.success || this.#seen.has(requestIdValue) || this.#seen.size >= 8_192) {
      this.#failure(emit, requestIdValue, "invalidSnapshot"); return;
    }
    const value = parsed.data;
    this.#seen.add(value.requestId);
    if (this.#operation && performance.now() - this.#operation.startedAt >= MEMORY_GALAXY_LIMITS.deadlineMs) {
      this.#failure(emit, value.requestId, "deadline"); return;
    }
    if (value.type === "ping") { this.#send(emit, { type: "pong", requestId: value.requestId }); return; }
    if (value.type === "cancel") {
      const accepted = this.#operation?.beginRequestId === value.targetRequestId;
      this.#send(emit, { type: "cancel-acknowledged", requestId: value.requestId, targetRequestId: value.targetRequestId, accepted });
      if (accepted) this.close();
      return;
    }
    if (value.type === "memory-galaxy-begin") {
      if (this.#usedOperation || this.#operation || value.chunkCount !== Math.ceil(value.byteLength / MEMORY_GALAXY_LIMITS.inputChunkBytes)) {
        this.#failure(emit, value.requestId, "invalidSnapshot"); return;
      }
      this.#usedOperation = true;
      const operation: Operation = { id: value.operationId, beginRequestId: value.requestId, lastRequestId: value.requestId, byteLength: value.byteLength,
        sha256: value.sha256, chunkCount: value.chunkCount, chunks: [], uploaded: 0, nextIndex: 0, nextRead: 0,
        building: false, controller: new AbortController(), closed: false, startedAt: performance.now(),
        deadline: setTimeout(() => this.#failure(emit, this.#operation?.lastRequestId ?? value.requestId, "deadline"), MEMORY_GALAXY_LIMITS.deadlineMs) };
      this.#operation = operation;
      this.#send(emit, { type: "memory-galaxy-ack", requestId: value.requestId, operationId: operation.id, version: 2, nextIndex: 0 });
      return;
    }
    const op = this.#operation;
    if (!op || op.id !== value.operationId || op.closed) { this.#failure(emit, value.requestId, "invalidSnapshot"); return; }
    op.lastRequestId = value.requestId;
    if (value.type === "memory-galaxy-chunk") {
      if (value.index !== op.nextIndex || op.output || op.nextIndex >= op.chunkCount) { this.#failure(emit, value.requestId, "invalidSnapshot"); return; }
      try {
        const bytes = base64(value.data, MEMORY_GALAXY_LIMITS.inputChunkBytes);
        if (bytes.length !== Math.min(MEMORY_GALAXY_LIMITS.inputChunkBytes, op.byteLength - op.uploaded)) throw new Error("invalidSnapshot");
        op.chunks.push(bytes); op.uploaded += bytes.length; op.nextIndex++;
      } catch { this.#failure(emit, value.requestId, "invalidSnapshot"); return; }
      this.#send(emit, { type: "memory-galaxy-ack", requestId: value.requestId, operationId: op.id, version: 2, nextIndex: op.nextIndex });
      return;
    }
    if (value.type === "memory-galaxy-build") {
      if (op.nextIndex !== op.chunkCount || op.uploaded !== op.byteLength || op.output || op.building) { this.#failure(emit, value.requestId, "invalidSnapshot"); return; }
      op.building = true;
      const input = Buffer.concat(op.chunks, op.uploaded);
      op.chunks = [];
      if (hash(input) !== op.sha256) { this.#failure(emit, value.requestId, "invalidSnapshot"); return; }
      let snapshot: MemoryGalaxySnapshotV2;
      try {
        snapshot = decodeMemoryGalaxySnapshotV2(input);
        if (snapshot.snapshotId !== op.id) throw new Error("invalidSnapshot");
      } catch (error) { this.#failure(emit, value.requestId, error instanceof Error && error.message === "tooLarge" ? "tooLarge" : "invalidSnapshot"); return; }
      void Promise.resolve().then(() => this.#generate(snapshot, op.controller.signal)).then(result => {
        if (op.closed || this.#operation !== op) return;
        const output = Buffer.from(JSON.stringify(result));
        if (output.length > MEMORY_GALAXY_LIMITS.outputBytes) throw new Error("tooLarge");
        const verified = decodeMemoryGalaxyResultV2(output);
        const outputPaths = new Set(verified.nodes.map(node => node.path));
        if (verified.snapshotId !== op.id || verified.noteCount !== snapshot.inventory.length
          || verified.folderCount !== snapshot.directories.length
          || verified.layout !== snapshot.layout || JSON.stringify(verified.skipped) !== JSON.stringify(snapshot.skipped)
          || JSON.stringify(verified.parse) !== JSON.stringify(snapshot.parse)
          || verified.status !== (snapshot.parse.parsedDocuments === snapshot.inventory.length ? "complete" : "partial")
          || outputPaths.size !== snapshot.inventory.length + snapshot.directories.length
          || snapshot.inventory.some(item => !outputPaths.has(item.path))
          || snapshot.directories.some(path => !outputPaths.has(path))) throw new Error("invalidSnapshot");
        const chunkCount = Math.ceil(output.length / MEMORY_GALAXY_LIMITS.outputChunkBytes);
        if (chunkCount > MEMORY_GALAXY_LIMITS.outputChunks) throw new Error("tooLarge");
        op.output = output;
        this.#send(emit, { type: "memory-galaxy-ready", requestId: value.requestId, operationId: op.id, version: 2,
          byteLength: output.length, sha256: hash(output), chunkCount });
      }).catch(error => { if (!op.closed && this.#operation === op) this.#failure(emit, value.requestId, String(error?.message ?? error)); });
      return;
    }
    if (value.type === "memory-galaxy-read") {
      const output = op.output;
      if (!output || value.index !== op.nextRead) { this.#failure(emit, value.requestId, "invalidSnapshot"); return; }
      const start = value.index * MEMORY_GALAXY_LIMITS.outputChunkBytes;
      const data = output.subarray(start, start + MEMORY_GALAXY_LIMITS.outputChunkBytes);
      if (data.length === 0) { this.#failure(emit, value.requestId, "invalidSnapshot"); return; }
      op.nextRead++;
      this.#send(emit, { type: "memory-galaxy-data", requestId: value.requestId, operationId: op.id,
        version: 2, index: value.index, data: data.toString("base64"), last: start + data.length === output.length });
      return;
    }
    if (!op.output || op.nextRead !== Math.ceil(op.output.length / MEMORY_GALAXY_LIMITS.outputChunkBytes)) {
      this.#failure(emit, value.requestId, "invalidSnapshot"); return;
    }
    this.#send(emit, { type: "memory-galaxy-released", requestId: value.requestId, operationId: op.id, version: 2 });
    this.close();
  }
}

export class MemoryGalaxyService {
  readonly #protocol: NativeRuntimeProtocol;
  constructor(bootstrapSecret: Buffer, emit: (output: RuntimeOutput) => void | Promise<void>,
    generate: (snapshot: MemoryGalaxySnapshotV2, signal: AbortSignal) => Promise<unknown> | unknown = buildNativeMemoryGalaxyV2) {
    const handler = new MemoryGalaxyHandler(generate, () => this.#protocol.close());
    this.#protocol = new NativeRuntimeProtocol(bootstrapSecret, async () => { throw new Error("unavailable"); }, emit, handler);
  }
  get isRejected() { return this.#protocol.isRejected; }
  start() { this.#protocol.start(); }
  receive(bytes: Uint8Array) { try { this.#protocol.receive(bytes); } catch { this.#protocol.close(); } }
  frameTooLarge() { this.#protocol.frameTooLarge(); }
  close() { this.#protocol.close(); }
}
