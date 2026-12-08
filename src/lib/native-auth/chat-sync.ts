import "server-only";
import { createHash, randomUUID } from "node:crypto";
import { setImmediate } from "node:timers/promises";
import { z } from "zod";
import {
  CHAT_SYNC_MAX_MESSAGE_BYTES, CHAT_SYNC_MAX_PAGE_BYTES, CHAT_SYNC_REPLAY_MS, CHAT_SYNC_SNAPSHOT_MS,
  ChatSyncError, chatSyncBatch, chatSyncOperationId,
} from "../chat-sync-contract";
import { resolveChatSyncFile, withChatSyncFileRead, withChatSyncTransaction, type ChatSyncTransaction } from "../chat-sync-store";
import { readBoundedBody, RequestSafetyError } from "../http-safety";
import { NativeAuthError } from "./errors";
import { assertNativeOrigin, noStoreJson, parseNative } from "./http";

const limit = z.string().regex(/^(?:[1-9][0-9]?|100)$/).transform(Number).optional();
const cursorPattern = /^([0-9a-f-]{36}):(0|[1-9][0-9]{0,15})$/;
const querySchema = z.union([
  z.object({ operationId: chatSyncOperationId }).strict(),
  z.object({ snapshot: z.literal("1"), pageToken: z.string().max(55).regex(cursorPattern).optional(), limit }).strict(),
  z.object({ cursor: z.string().max(512).optional(), recovery: z.literal("snapshot").optional(), limit }).strict(),
]);
const activeCaptures = new Set<string>();
const snapshotRetrySeconds = 5;
let foregroundFileWrite = false;
const storedSnapshot = z.object({ capturedAt: z.number().int(), expiresAt: z.number().int(), cursor: z.string() }).strict();
const storedReceipt = z.object({
  httpStatus: z.union([z.literal(200), z.literal(409)]),
  result: z.object({ results: z.array(z.object({
    status: z.enum(["applied", "unchanged", "conflict"]),
    chatId: z.string(), messageId: z.string().optional(), revision: z.string().nullable().optional(),
    currentRevision: z.string().nullable().optional(), code: z.string().optional(),
  }).strict()).max(100) }).strict(),
}).strict();

function operationWindow(id: string, now: number) {
  const stamped = Number(id.slice(0, 13));
  if (stamped <= now - CHAT_SYNC_REPLAY_MS || stamped > now + 5 * 60 * 1000) {
    throw new ChatSyncError(410, "operation_expired", "This operation is outside its replay window.");
  }
}

function size(value: unknown) { return Buffer.byteLength(JSON.stringify(value)); }

function boundedPage<T, R>(rows: T[], maximum: number, make: (page: T[]) => R): R {
  const selected = rows.slice(0, maximum);
  while (true) {
    const body = make(selected);
    if (size(body) <= CHAT_SYNC_MAX_PAGE_BYTES && (selected.length || !rows.length)) return body;
    if (selected.length <= 1) throw new ChatSyncError(413, "page_limit", "This chat data cannot fit in a sync page.");
    selected.pop();
  }
}

async function readSync(query: z.infer<typeof querySchema>, store: ChatSyncTransaction, now: number) {
  if ("operationId" in query) {
    operationWindow(query.operationId, now);
    const entry = await store.receipt(query.operationId);
    if (!entry) throw new ChatSyncError(404, "operation_not_found", "No completed receipt was found.");
    return noStoreJson({ operationId: query.operationId, status: "completed", ...storedReceipt.parse(entry.receipt) });
  }
  const pageLimit = query.limit ?? 50;
  if ("snapshot" in query) {
    const token = query.pageToken && cursorPattern.exec(query.pageToken)!;
    const captured = token ? undefined : await captureSnapshot(store, now);
    return snapshotPage(store, token ? token[1] : captured!.id, token ? Number(token[2]) : 0, pageLimit, now);
  }
  await store.reconcile();
  const generation = await store.generation();
  const head = await store.head();
  const match = query.cursor === undefined ? null : cursorPattern.exec(query.cursor);
  const after = match ? Number(match[2]) : 0;
  if ((query.cursor !== undefined && match?.[1] !== generation) || !Number.isSafeInteger(after) || after > head) {
    throw new ChatSyncError(409, "cursor_invalid", "Capture a full chat snapshot.", "full_resync");
  }
  const changes = await store.changes(after, pageLimit);
  if (changes.length !== Math.min(pageLimit, head - after) ||
      changes.some((change, index) => change.sequence !== after + index + 1)) {
    throw new ChatSyncError(409, "feed_gap", "Capture a full chat snapshot.", "full_resync");
  }
  return noStoreJson(boundedPage(changes, pageLimit, (rows) => {
    const next = after + rows.length;
    return { changes: rows, cursor: `${generation}:${next}`, hasMore: next < head };
  }));
}

async function captureSnapshot(store: ChatSyncTransaction, requestedAt?: number) {
  await store.reconcile();
  const capturedAt = requestedAt ?? Date.now();
  const id = randomUUID();
  const expiresAt = capturedAt + CHAT_SYNC_SNAPSHOT_MS;
  const cursor = `${await store.generation()}:${await store.head()}`;
  await store.saveSnapshot(id, { capturedAt, expiresAt, cursor }, expiresAt);
  return { id, expiresAt };
}

async function snapshotPage(store: ChatSyncTransaction, id: string, position: number, limit: number, now: number) {
  const found = await store.snapshot(id, now);
  if (!found || !Number.isSafeInteger(position)) throw new ChatSyncError(409, "snapshot_invalid", "Capture a new chat snapshot.");
  const lease = storedSnapshot.parse(found);
  const rows = await store.snapshotEntries(id, position, limit + 1, now);
  if (position !== 0 && rows.length === 0) throw new ChatSyncError(409, "snapshot_invalid", "Capture a new chat snapshot.");
  return noStoreJson(boundedPage(rows, limit, (entries) => {
    const hasMore = entries.length < rows.length;
    return { snapshotId: id, capturedAt: lease.capturedAt, expiresAt: lease.expiresAt, entries, hasMore,
      nextPageToken: hasMore ? `${id}:${position + entries.length}` : null, cursor: hasMore ? null : lease.cursor };
  }));
}

const completedCaptures = new Map<string, { id: string } | { error: ChatSyncError }>();

function busyResponse() {
  const response = noStoreJson({ error: { code: "snapshot_busy",
    message: "Chat sync is preparing data. Try again shortly.", retryAfter: snapshotRetrySeconds } }, 503);
  response.headers.set("Retry-After", String(snapshotRetrySeconds));
  return response;
}

type FileOptions = {
  url: URL;
  schedule?: (work: () => Promise<void>) => void;
};

async function startFileSnapshot(owner: string, limit: number, now: number, file: FileOptions, initialize: boolean) {
  if (activeCaptures.has(owner)) return busyResponse();
  const ready = completedCaptures.get(owner);
  if (ready) {
    completedCaptures.delete(owner);
    if ("error" in ready) throw ready.error;
    return withChatSyncFileRead(file.url, owner, (store) => snapshotPage(store, ready.id, 0, limit, now));
  }
  if (activeCaptures.size >= 2) return busyResponse();
  activeCaptures.add(owner);
  const work = async () => {
    try {
      if (initialize) await resolveChatSyncFile(true);
      const capture = await withChatSyncTransaction(owner, (store) => captureSnapshot(store), file.url);
      completedCaptures.set(owner, { id: capture.id });
      setTimeout(() => {
        const result = completedCaptures.get(owner);
        if (result && "id" in result && result.id === capture.id) completedCaptures.delete(owner);
        void withChatSyncTransaction(owner, (store) => store.expireSnapshot(capture.id, Date.now()), file.url)
          .catch(() => { /* Expired rows will also be reclaimed by the next capture. */ });
      }, Math.max(1, capture.expiresAt - Date.now())).unref();
    } catch (cause) {
      const error = cause instanceof ChatSyncError ? cause : new ChatSyncError(503, "chat_storage_unavailable", "Chat synchronization could not complete.");
      const failure = { error };
      completedCaptures.set(owner, failure);
      setTimeout(() => {
        if (completedCaptures.get(owner) === failure) completedCaptures.delete(owner);
      }, CHAT_SYNC_SNAPSHOT_MS).unref();
    } finally {
      activeCaptures.delete(owner);
    }
  };
  try {
    if (file.schedule) file.schedule(work);
    else void setImmediate().then(work);
  } catch (error) {
    activeCaptures.delete(owner);
    throw error;
  }
  return busyResponse();
}

async function fileWrite(operation: () => Promise<Response>) {
  if (foregroundFileWrite || activeCaptures.size) return busyResponse();
  foregroundFileWrite = true;
  let timeout: ReturnType<typeof setTimeout> | undefined;
  const work = operation().finally(() => { foregroundFileWrite = false; });
  try {
    return await Promise.race([work, new Promise<Response>((resolve) => {
      timeout = setTimeout(() => resolve(busyResponse()), 20_000);
    })]);
  } finally {
    clearTimeout(timeout);
  }
}

async function readBatch(request: Request, issuer: string) {
  assertNativeOrigin(request, issuer);
  if (new URL(request.url).search || !/^application\/json(?:\s*;|$)/i.test(request.headers.get("content-type") ?? "")) {
    throw new NativeAuthError("invalid_request");
  }
  const bytes = await readBoundedBody(request, CHAT_SYNC_MAX_PAGE_BYTES);
  let value: unknown;
  try { value = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes)); }
  catch { throw new NativeAuthError("invalid_request"); }
  if (value && typeof value === "object" && "changes" in value && Array.isArray(value.changes) &&
      value.changes.some((item) => item?.entry?.kind === "message" && size(item.entry) > CHAT_SYNC_MAX_MESSAGE_BYTES)) {
    throw new ChatSyncError(413, "message_limit", "A message exceeds 256 KiB.");
  }
  const payload = parseNative(chatSyncBatch, value);
  if (payload.changes.some((item) => item.kind === "write" && item.entry.kind === "message" && item.expectedRevision !== null)) {
    throw new NativeAuthError("invalid_request");
  }
  return { payload, fingerprint: createHash("sha256").update(bytes).digest("hex") };
}

export async function handleChatSync(request: Request, ownerId: string, issuer: string,
  transaction = withChatSyncTransaction, now = Date.now(), fileOptions?: URL | FileOptions) {
  try {
    const initialize = transaction === withChatSyncTransaction && !fileOptions;
    const url = initialize ? await resolveChatSyncFile() : undefined;
    const file = fileOptions instanceof URL ? { url: fileOptions } : fileOptions ?? (url ? { url } : undefined);
    const transact = file ? <T,>(owner: string, operation: (store: ChatSyncTransaction) => Promise<T>) =>
      withChatSyncTransaction(owner, operation, file.url) : transaction;
    if (request.method === "GET") {
      const parameters = new URL(request.url).searchParams;
      if (parameters.size !== new Set(parameters.keys()).size) throw new NativeAuthError("invalid_request");
      const query = parseNative(querySchema, Object.fromEntries(parameters));
      const read = (store: ChatSyncTransaction) => readSync(query, store, now);
      if (file) {
        if ("snapshot" in query && !query.pageToken) return await startFileSnapshot(ownerId, query.limit ?? 50, now, file, initialize);
        if ("snapshot" in query || "operationId" in query) {
          try {
            return await withChatSyncFileRead(file.url, ownerId, read);
          } catch (error) {
            // A fresh database may not have processed any sync writes yet.
            if (!(error instanceof Error) || !/no such table: fusion_chat_sync_(snapshots|snapshot_rows|receipts)\b/i.test(error.message)) throw error;
            if ("operationId" in query) throw new ChatSyncError(404, "operation_not_found", "No completed receipt was found.");
            throw new ChatSyncError(409, "snapshot_invalid", "Capture a new chat snapshot.");
          }
        }
        if (query.cursor !== undefined && !cursorPattern.test(query.cursor)) throw new ChatSyncError(409, "cursor_invalid", "Capture a full chat snapshot.", "full_resync");
        return await fileWrite(async () => {
          if (initialize) await resolveChatSyncFile(true);
          return transact(ownerId, read);
        });
      }
      if (!("snapshot" in query) || query.pageToken) return await transact(ownerId, read);
      if (activeCaptures.has(ownerId) || activeCaptures.size >= 2) return busyResponse();
      activeCaptures.add(ownerId);
      try {
        // Admit pending requests before local SQLite starts a synchronous capture.
        await setImmediate();
        return await transaction(ownerId, read);
      } finally { activeCaptures.delete(ownerId); }
    }
    const { payload, fingerprint } = await readBatch(request, issuer);
    operationWindow(payload.operationId, now);
    const write = () => transact(ownerId, async (store) => {
      const saved = await store.receipt(payload.operationId);
      if (saved) {
        if (saved.fingerprint !== fingerprint) throw new ChatSyncError(409, "operation_id_conflict", "This operation ID belongs to another request.");
        const receipt = storedReceipt.parse(saved.receipt);
        return noStoreJson(receipt.result, receipt.httpStatus);
      }
      await store.reconcile();
      const results = [];
      for (const change of payload.changes) results.push(await store.apply(change));
      const httpStatus = results.every((result) => result.status === "conflict") ? 409 : 200;
      const result = { results };
      await store.recordReceipt(payload.operationId, fingerprint, { httpStatus, result });
      return noStoreJson(result, httpStatus);
    });
    if (!file) return await write();
    return await fileWrite(async () => {
      if (initialize) await resolveChatSyncFile(true);
      return write();
    });
  } catch (error) {
    if (error instanceof RequestSafetyError && error.status === 413) {
      return noStoreJson({ error: { code: "request_limit", message: "The sync request exceeds 1 MB." } }, 413);
    }
    if (!(error instanceof ChatSyncError)) throw error;
    return noStoreJson({ error: { code: error.code, message: error.message, ...(error.recovery && { recovery: error.recovery }), ...(error.actual && { actual: error.actual, limits: error.limits }) } }, error.status);
  }
}
