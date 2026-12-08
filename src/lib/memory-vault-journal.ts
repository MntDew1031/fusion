import "server-only";

import { AsyncLocalStorage } from "node:async_hooks";
import { randomUUID } from "node:crypto";
import { constants } from "node:fs";
import { lstat, mkdir, open, readdir, realpath, rename, rm, unlink } from "node:fs/promises";
import path from "node:path";
import { z } from "zod";

const uuid = z.string().uuid();
const revision = z.string().regex(/^[a-f0-9]{64}$/).nullable();
const eventSchema = z.object({
  kind: z.enum(["create", "update", "rename", "delete"]),
  path: z.string(),
  revision,
  previousRevision: revision,
  fromPath: z.string().optional(),
});
const headSchema = z.object({ generation: uuid, sequence: z.number().int().nonnegative() });
const feedRetentionAge = 30 * 86_400_000;
const feedSweepLimit = 512;
const retentionSchema = z.object({
  generation: uuid,
  retainedAfter: z.number().int().positive(),
  pendingFrom: z.number().int().positive().optional(),
});
const storedEventSchema = eventSchema.extend({ sequence: z.number().int().positive(), occurredAt: z.number().int() });
const treeHash = z.string().regex(/^[a-f0-9]{64}$/);
const checkpointSchema = z.object({ id: uuid, previousTree: z.boolean(), expectedState: treeHash, previousState: treeHash, createdAt: z.number().int() });
const operationIdPattern = /^[1-9][0-9]{12}:[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
export const vaultOperationIdSchema = z.string().regex(operationIdPattern);
export const vaultAuthoritySchema = z.enum(["mac", "hosted"]);
export type VaultAuthority = z.infer<typeof vaultAuthoritySchema>;
const receiptSchema = z.object({
  operationId: vaultOperationIdSchema,
  requestHash: treeHash,
  httpStatus: z.union([z.literal(200), z.literal(404), z.literal(409)]),
  body: z.record(z.string(), z.unknown()),
});
type VaultReceipt = z.infer<typeof receiptSchema>;
export type VaultOperationBinding = Pick<VaultReceipt, "operationId" | "requestHash">;
export type VaultOperationResult = Pick<VaultReceipt, "httpStatus" | "body">;
export const vaultConflictPreference = (source: VaultAuthority) => source === "hosted" ? "keep_hosted" : "review_mac";
const operationLifetime = 7 * 86_400_000;
const operationFutureSkew = 5 * 60_000;
const operationLimit = 1_024;
const receiptByteLimit = 200_000;

export class VaultOperationError extends Error {
  readonly code: "operation_expired" | "operation_id_conflict" | "operation_capacity";
  constructor(code: VaultOperationError["code"]) { super(code); this.code = code; }
}

const fields = {
  head: headSchema,
  events: z.array(eventSchema),
  occurredAt: z.number().int(),
  receipt: receiptSchema.optional(),
};
const journalSchema = z.discriminatedUnion("kind", [
  z.object({ ...fields, kind: z.literal("files"), files: z.array(z.object({ path: z.string(), before: z.string().nullable(), after: z.string().nullable() })), authority: vaultAuthoritySchema.optional() }),
  z.object({ ...fields, kind: z.literal("tree"), id: uuid, staged: uuid, previousTree: z.boolean(), checkpoint: checkpointSchema.optional(), undo: uuid.optional(), purge: z.array(z.string()).min(1).max(500).optional() }),
]);
type Journal = z.infer<typeof journalSchema>;
type Head = z.infer<typeof headSchema>;
type FeedHead = Head & { retainedAfter?: number; pendingCutoff?: number };
type OwnerAccess = { root: string; active: boolean };
export type VaultEvent = z.infer<typeof eventSchema>;
export type VaultFileChange = Extract<Journal, { kind: "files" }>["files"][number];
export class VaultPathOccupiedError extends Error {}

const processState = globalThis as typeof globalThis & {
  fusionVaultAccess?: { context: AsyncLocalStorage<OwnerAccess>; locks: Map<string, Promise<void>> };
};
const { context, locks } = processState.fusionVaultAccess ??= {
  context: new AsyncLocalStorage<OwnerAccess>(), locks: new Map<string, Promise<void>>(),
};

export function vaultJournalRoot(root: string) {
  return path.join(path.dirname(root), ".fusion-vault-sync", path.basename(root));
}

function ledgerFile(root: string, name: string) {
  return path.join(vaultJournalRoot(root), name);
}

function receiptPath(root: string, operationId: string) {
  return ledgerFile(root, `operations/${vaultOperationIdSchema.parse(operationId).replace(":", "-")}.json`);
}

function recentOperation(operationId: string) {
  const timestamp = Number(vaultOperationIdSchema.parse(operationId).slice(0, 13));
  const now = Date.now();
  if (timestamp <= now - operationLifetime || timestamp > now + operationFutureSkew) throw new VaultOperationError("operation_expired");
}

async function loadReceipt(root: string, operationId: string) {
  if (!(await directory(ledgerFile(root, "operations")))) return null;
  const text = await readVaultFile(receiptPath(root, operationId));
  if (text === null) return null;
  const receipt = receiptSchema.parse(JSON.parse(text));
  if (receipt.operationId !== operationId) throw new Error("Invalid Memory Vault operation receipt.");
  return receipt;
}

function encodeReceipt(receipt: VaultReceipt) {
  const text = JSON.stringify(receiptSchema.parse(receipt));
  if (Buffer.byteLength(text) > receiptByteLimit) throw new Error("Memory Vault operation receipt exceeds its size limit.");
  return text;
}

export function makeVaultReceipt(binding: VaultOperationBinding, result: VaultOperationResult): VaultReceipt {
  return { ...binding, ...result };
}

export function readVaultOperation(root: string, operationId: string, checkpointOnly = false) {
  return withVaultAccess(root, async () => {
    recentOperation(operationId);
    const receipt = await loadReceipt(root, operationId);
    if (!receipt) return null;
    if (!checkpointOnly) return { operationId, status: "completed", httpStatus: receipt.httpStatus, result: receipt.body };
    const checkpoint = uuid.safeParse(receipt.body.checkpointId);
    return receipt.httpStatus === 200 && checkpoint.success && await loadVaultCheckpoint(root, checkpoint.data)
      ? { operationId, checkpointId: checkpoint.data }
      : null;
  });
}

export function runVaultOperation(root: string, binding: VaultOperationBinding, execute: () => Promise<VaultOperationResult>) {
  return withVaultAccess(root, async () => {
    recentOperation(binding.operationId);
    const previous = await loadReceipt(root, binding.operationId);
    if (previous) {
      if (previous.requestHash !== binding.requestHash) throw new VaultOperationError("operation_id_conflict");
      return previous;
    }
    const folder = ledgerFile(root, "operations");
    let retained = 0;
    if (await directory(folder)) {
      for (const name of await readdir(folder)) {
        const id = name.slice(0, -5).replace("-", ":");
        if (!name.endsWith(".json") || !operationIdPattern.test(id)) continue;
        if (Number(id.slice(0, 13)) <= Date.now() - operationLifetime) await removeFile(path.join(folder, name));
        else retained++;
      }
    }
    if (retained >= operationLimit) throw new VaultOperationError("operation_capacity");
    const outcome = await execute();
    const receipt = makeVaultReceipt(binding, outcome);
    const encoded = encodeReceipt(receipt);
    const committed = await loadReceipt(root, binding.operationId);
    if (!committed) await atomicVaultWrite(receiptPath(root, binding.operationId), encoded);
    else if (encodeReceipt(committed) !== encoded) throw new Error("Committed Memory Vault response differs from the receipt.");
    return outcome;
  });
}

export async function readVaultAuthority(root: string) {
  const value = await readVaultFile(ledgerFile(root, "authority.json"));
  return value === null ? "mac" : vaultAuthoritySchema.parse(JSON.parse(value));
}

export async function commitVaultAuthority(root: string, head: Head, authority: VaultAuthority, receipt: VaultReceipt) {
  await publish(root, { kind: "files", head, files: [], events: [], occurredAt: Date.now(), authority, receipt });
}

function checkpointFile(root: string, id: string) {
  return ledgerFile(root, `checkpoints/${uuid.parse(id)}.json`);
}

function treePath(root: string, kind: "stage" | "before", id: string) {
  return path.join(path.dirname(root), `${path.basename(root)}.vault-${kind}-${uuid.parse(id)}`);
}

export function vaultStage(root: string, id: string) {
  return treePath(root, "stage", id);
}

async function see(target: string) {
  try { return await lstat(target); }
  catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error; }
}

async function directory(target: string) {
  const found = await see(target);
  if (found && !found.isDirectory()) throw new Error("Memory Vault encountered an unsafe directory.");
  return !!found;
}

export async function syncDirectory(target: string) {
  if (process.platform === "win32") return;
  const handle = await open(target, constants.O_RDONLY | constants.O_DIRECTORY | constants.O_NOFOLLOW);
  try { await handle.sync(); }
  finally { await handle.close(); }
}

export async function ensureVaultDirectory(target: string) {
  if (await directory(target)) return;
  await ensureVaultDirectory(path.dirname(target));
  try { await mkdir(target, { mode: 0o700 }); }
  catch (error) { if ((error as NodeJS.ErrnoException).code !== "EEXIST" || !(await directory(target))) throw error; }
  await syncDirectory(path.dirname(target));
}

export async function safeVaultTarget(root: string, relative: string, makeParents = false) {
  const parts = relative.split("/");
  if (parts.some((part) => !part || part === "." || part === ".." || /[\\:\u0000-\u001f\u007f\uD800-\uDFFF]/u.test(part)
    || (process.platform === "win32" && (/[. ]$|[<>"|?*]/.test(part) || /^(?:con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³])(?:\.|$)/i.test(part))))) {
    throw new Error("Memory Vault path is unsafe.");
  }
  let current = root;
  if (makeParents) await ensureVaultDirectory(root);
  else await directory(root);
  for (const part of parts.slice(0, -1)) {
    current = path.join(current, part);
    const found = await see(current);
    if (found?.isFile()) throw new VaultPathOccupiedError("A note occupies a required Memory Vault folder.");
    if (makeParents) await ensureVaultDirectory(current);
    else await directory(current);
    if (found && process.platform === "win32" && path.basename(await realpath(current)) !== part) {
      throw new VaultPathOccupiedError("Use the exact on-disk name of the Memory Vault folder.");
    }
  }
  return path.join(current, parts.at(-1)!);
}

export async function readVaultFile(target: string) {
  const found = await see(target);
  if (!found) return null;
  if (!found.isFile() || found.nlink !== 1 || found.size > 64_000_000) throw new Error("Memory Vault file is unsafe or exceeds its size limit.");
  const handle = await open(target, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0));
  try {
    const actual = await handle.stat();
    if (actual.ino !== found.ino || actual.dev !== found.dev || actual.nlink !== 1 || actual.size !== found.size) {
      throw new Error("Memory Vault file changed during capture.");
    }
    return new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(await handle.readFile());
  } finally { await handle.close(); }
}

export async function atomicVaultWrite(target: string, content: string, temporaryDirectory = path.dirname(target)) {
  await ensureVaultDirectory(path.dirname(target));
  const temporary = path.join(temporaryDirectory, `${randomUUID()}.vault-tmp`);
  const handle = await open(temporary, "wx", 0o600);
  try {
    try { await handle.writeFile(content, "utf8"); await handle.sync(); }
    finally { await handle.close(); }
    await rename(temporary, target);
    await syncDirectory(path.dirname(target));
  } finally {
    await unlink(temporary).catch((error: NodeJS.ErrnoException) => { if (error.code !== "ENOENT") throw error; });
  }
}

async function removeFile(target: string) {
  try { await unlink(target); }
  catch (error) { if ((error as NodeJS.ErrnoException).code === "ENOENT") return; throw error; }
  await syncDirectory(path.dirname(target));
}

async function loadHead(root: string) {
  const text = await readVaultFile(ledgerFile(root, "head.json"));
  return text === null ? null : headSchema.parse(JSON.parse(text));
}

async function pruneCheckpoints(root: string, newest: string) {
  const checkpoints = [];
  for (const name of await readdir(ledgerFile(root, "checkpoints"))) {
    if (!/^[a-f0-9-]{36}\.json$/.test(name)) continue;
    const value = await readVaultFile(checkpointFile(root, name.slice(0, -5)));
    if (value !== null) checkpoints.push(checkpointSchema.parse(JSON.parse(value)));
  }
  checkpoints.sort((left, right) => Number(right.id === newest) - Number(left.id === newest) || right.createdAt - left.createdAt);
  for (const checkpoint of checkpoints.slice(3)) {
    await removeFile(checkpointFile(root, checkpoint.id));
    await rm(treePath(root, "before", checkpoint.id), { recursive: true, force: true }).catch(() => undefined);
  }
}

async function scrubRetainedVaultCopies(root: string, keys: string[], validateOnly: boolean) {
  const { scrubMemoryWorkspaceTree } = await import("./memory-vault-workspace-purge");
  const prefix = `${path.basename(root)}.vault-`;
  for (const name of await readdir(path.dirname(root))) {
    if (!name.startsWith(prefix)) continue;
    const match = /^(?:before|stage)-(.+)$/.exec(name.slice(prefix.length));
    if (!match || !uuid.safeParse(match[1]).success) continue;
    const copy = path.join(path.dirname(root), name);
    if (await directory(copy)) await scrubMemoryWorkspaceTree(copy, keys, validateOnly);
  }
}

export function validateVaultPurgeCopies(root: string, keys: string[]) {
  return scrubRetainedVaultCopies(root, keys, true);
}

async function finish(root: string, journal: Journal) {
  const ledger = vaultJournalRoot(root);
  const end = journal.head.sequence + journal.events.length;
  const head = await loadHead(root);
  if (head && (head.generation !== journal.head.generation || (head.sequence !== journal.head.sequence && head.sequence !== end))) {
    throw new Error("Memory Vault journal is out of sequence.");
  }
  if (journal.kind === "files") {
    const current = await Promise.all(journal.files.map(async (file) => {
      const actual = await readVaultFile(await safeVaultTarget(root, file.path));
      if (actual !== file.before && actual !== file.after) throw new Error("Memory Vault journal conflicts with an external write.");
      return actual;
    }));
    for (const [index, file] of journal.files.entries()) {
      if (file.after === current[index]) continue;
      const target = await safeVaultTarget(root, file.path, file.after !== null);
      if (file.after === null) await removeFile(target);
      else await atomicVaultWrite(target, file.after, ledger);
    }
  } else {
    const staged = journal.undo ? treePath(root, "before", journal.undo) : vaultStage(root, journal.staged);
    const before = treePath(root, "before", journal.id);
    if (await directory(staged)) {
      if (await directory(root)) {
        if (!journal.previousTree || await directory(before)) throw new Error("Memory Vault tree journal has an unexpected owner directory.");
        await rename(root, before);
        await syncDirectory(path.dirname(root));
      }
      if (journal.previousTree && !(await directory(before))) throw new Error("Memory Vault tree journal is missing its backup.");
      await rename(staged, root);
      await syncDirectory(path.dirname(root));
    } else if (!(await directory(root)) || (journal.previousTree && !(await directory(before)))) {
      throw new Error("Memory Vault tree journal is missing its staged data.");
    }
    if (journal.checkpoint) await atomicVaultWrite(checkpointFile(root, journal.id), JSON.stringify(journal.checkpoint));
  }
  for (const [index, event] of journal.events.entries()) {
    const sequence = journal.head.sequence + index + 1;
    await atomicVaultWrite(ledgerFile(root, `event-${sequence}.json`), JSON.stringify({ ...event, sequence, occurredAt: journal.occurredAt }));
  }
  await atomicVaultWrite(ledgerFile(root, "head.json"), JSON.stringify({ ...journal.head, sequence: end }));
  if (journal.kind === "files" && journal.authority) {
    await atomicVaultWrite(ledgerFile(root, "authority.json"), JSON.stringify(journal.authority));
  }
  if (journal.kind === "tree" && journal.undo) await removeFile(checkpointFile(root, journal.undo));
  if (journal.kind === "tree" && journal.purge) {
    await scrubRetainedVaultCopies(root, journal.purge, false);
    for (const capture of ["snapshot.json", "snapshot.json.pending", "archive.json", "archive.json.pending"]) {
      await removeFile(ledgerFile(root, capture));
    }
  }
  if (journal.receipt) await atomicVaultWrite(receiptPath(root, journal.receipt.operationId), encodeReceipt(journal.receipt));
  await removeFile(ledgerFile(root, "next.json"));
  if (journal.kind === "tree") {
    if (!journal.checkpoint) await rm(treePath(root, "before", journal.id), { recursive: true, force: true }).catch(() => undefined);
    else await pruneCheckpoints(root, journal.id).catch(() => undefined);
  }
}

async function recover(root: string) {
  if (!(await directory(path.dirname(root))) || !(await directory(path.dirname(vaultJournalRoot(root)))) || !(await directory(vaultJournalRoot(root)))) return;
  const encoded = await readVaultFile(ledgerFile(root, "next.json"));
  if (encoded !== null) await finish(root, journalSchema.parse(JSON.parse(encoded)));
}

export async function withVaultAccess<T>(root: string, operation: () => Promise<T>): Promise<T> {
  const held = context.getStore();
  if (held?.active && held.root === root) return operation();
  const access = { root, active: true };
  const work = (locks.get(root) ?? Promise.resolve()).then(() => context.run(access, async () => {
    try { await recover(root); return await operation(); }
    finally { access.active = false; }
  }));
  const queued = work.then(() => undefined, () => undefined);
  locks.set(root, queued);
  try { return await work; }
  finally { if (locks.get(root) === queued) locks.delete(root); }
}

export async function recoverVaultJournals(dataRoot: string) {
  const ledger = path.join(dataRoot, ".fusion-vault-sync");
  if (!(await directory(dataRoot)) || !(await directory(ledger))) return 0;
  let blocked = 0;
  for (const owner of await readdir(ledger)) {
    if (!/^[a-f0-9]{64}$/.test(owner)) continue;
    const root = path.join(dataRoot, owner);
    try {
      if (!(await directory(vaultJournalRoot(root))) || !(await see(ledgerFile(root, "next.json")))) continue;
      await withVaultAccess(root, async () => undefined);
    }
    catch { blocked += 1; }
  }
  return blocked;
}

async function publish(root: string, journal: Journal) {
  const validated = journalSchema.parse(journal);
  if (validated.receipt) encodeReceipt(validated.receipt);
  await ensureVaultDirectory(vaultJournalRoot(root));
  const text = JSON.stringify(validated);
  if (Buffer.byteLength(text) > 48_000_000) throw new Error("Memory Vault batch exceeds the journal limit.");
  await atomicVaultWrite(ledgerFile(root, "next.json"), text);
  await finish(root, validated);
}

export async function initializeVaultFeed(root: string, events: () => Promise<VaultEvent[]>): Promise<FeedHead> {
  const existing = await loadHead(root);
  if (existing) return { ...existing, ...await compactVaultFeed(root, existing) };
  const head = { generation: randomUUID(), sequence: 0 };
  await publish(root, { kind: "files", head, files: [], events: await events(), occurredAt: Date.now() });
  return (await loadHead(root))!;
}

export async function commitVaultFiles(root: string, head: Head, files: VaultFileChange[], events: VaultEvent[], receipt?: VaultReceipt) {
  if (!files.length && !events.length) return;
  await publish(root, { kind: "files", head, files, events, occurredAt: Date.now(), receipt });
}

export async function syncVaultTree(root: string) {
  for (const entry of await readdir(root, { withFileTypes: true })) {
    const target = path.join(root, entry.name);
    if (entry.isDirectory()) await syncVaultTree(target);
    else if (entry.isFile() && (await lstat(target)).nlink === 1) {
      const handle = await open(target, (process.platform === "win32" ? constants.O_RDWR : constants.O_RDONLY) | (constants.O_NOFOLLOW ?? 0));
      try { await handle.sync(); }
      finally { await handle.close(); }
    } else throw new Error("A staged Memory Vault tree contains an unsafe file.");
  }
  await syncDirectory(root);
}

export async function commitVaultTree(
  root: string, head: Head, staged: string, events: VaultEvent[],
  retention?: { expectedState: string; previousState: string }, undo?: string,
  options?: { receipt?: (checkpointId: string | null) => VaultReceipt; purge?: string[] },
) {
  const id = randomUUID();
  const previousTree = await directory(root);
  if (!(await directory(undo ? treePath(root, "before", undo) : vaultStage(root, staged)))) {
    throw new Error("Memory Vault staged tree or checkpoint is unavailable.");
  }
  await syncDirectory(path.dirname(root));
  const checkpoint = retention ? { id, previousTree, ...retention, createdAt: Date.now() } : undefined;
  await publish(root, {
    kind: "tree", head, id, staged, previousTree, events, occurredAt: Date.now(), checkpoint, undo,
    receipt: options?.receipt?.(checkpoint?.id ?? null), purge: options?.purge,
  });
  return { checkpointId: checkpoint?.id ?? null };
}

export async function loadVaultCheckpoint(root: string, id: string) {
  if (!(await directory(ledgerFile(root, "checkpoints")))) return null;
  const found = await readVaultFile(checkpointFile(root, id));
  if (found === null) return null;
  const checkpoint = checkpointSchema.parse(JSON.parse(found));
  if (checkpoint.id !== id) throw new Error("Memory Vault checkpoint is invalid.");
  return { ...checkpoint, before: treePath(root, "before", id) };
}

export class VaultCursorError extends Error {}
export class VaultFeedGapError extends Error {}

function feedEventFile(root: string, sequence: number) {
  return ledgerFile(root, `event-${sequence}.json`);
}

async function loadFeedEvent(target: string, sequence: number) {
  const text = await readVaultFile(target);
  if (text === null) return null;
  try {
    const parsed = storedEventSchema.safeParse(JSON.parse(text));
    if (parsed.success && parsed.data.sequence === sequence) return parsed.data;
  } catch (error) {
    if (!(error instanceof SyntaxError)) throw error;
  }
  throw new VaultFeedGapError("Memory Vault feed contains an invalid event. Obtain a complete snapshot before replacing the cursor.");
}

async function expiredFeedEvent(target: string, sequence: number, cutoff: number) {
  try {
    const event = await loadFeedEvent(target, sequence);
    return event === null || event.occurredAt <= cutoff;
  } catch (error) {
    // Prune an unreadable JSON row only after its file age has passed the same window.
    if (error instanceof VaultFeedGapError) return ((await see(target))?.mtimeMs ?? 0) <= cutoff;
    // An I/O failure in an old row must not keep valid later cursors or owner writes from working.
    return false;
  }
}

async function completeFeedSweep(root: string, target: string, retention: z.infer<typeof retentionSchema>) {
  const { pendingFrom, ...settled } = retention;
  if (pendingFrom === undefined) return;
  for (let sequence = pendingFrom; sequence <= settled.retainedAfter; sequence += 1) {
    await unlink(feedEventFile(root, sequence)).catch((error: NodeJS.ErrnoException) => {
      if (error.code !== "ENOENT") throw error;
    });
  }
  await syncDirectory(vaultJournalRoot(root));
  await atomicVaultWrite(target, JSON.stringify(settled));
}

async function compactVaultFeed(root: string, head: Head) {
  const target = ledgerFile(root, "retention.json");
  const text = await readVaultFile(target);
  const previous = text === null ? null : retentionSchema.parse(JSON.parse(text));
  if (previous && (previous.generation !== head.generation || previous.retainedAfter > head.sequence
    || (previous.pendingFrom !== undefined && (previous.pendingFrom > previous.retainedAfter
      || previous.retainedAfter - previous.pendingFrom >= feedSweepLimit)))) {
    throw new Error("Memory Vault feed retention state is out of sequence.");
  }
  if (previous) await completeFeedSweep(root, target, previous);
  const start = previous?.retainedAfter ?? 0;
  const end = Math.min(head.sequence, start + feedSweepLimit);
  const cutoff = Date.now() - feedRetentionAge;
  let retainedAfter = start;
  while (retainedAfter < end && await expiredFeedEvent(feedEventFile(root, retainedAfter + 1), retainedAfter + 1, cutoff)) {
    retainedAfter += 1;
  }
  if (retainedAfter > start) {
    const retention = { generation: head.generation, retainedAfter, pendingFrom: start + 1 };
    // Publish the new cursor floor before unlinking any event. The durable range lets recovery finish the same sweep.
    await atomicVaultWrite(target, JSON.stringify(retention));
    await completeFeedSweep(root, target, retention);
  }
  return { retainedAfter, pendingCutoff: retainedAfter === end && end < head.sequence ? cutoff : undefined };
}

export async function vaultFeedPage(root: string, head: FeedHead, cursor: string | null, limit: number) {
  const match = cursor === null ? null : /^([0-9a-f-]{36}):(0|[1-9][0-9]{0,15})$/.exec(cursor);
  const after = match ? Number(match[2]) : 0;
  if ((cursor !== null && match?.[1] !== head.generation) || !Number.isSafeInteger(after) || after > head.sequence) {
    throw new VaultCursorError("This Memory Vault cursor is unavailable. Start again without a cursor.");
  }
  const expired = () => new VaultFeedGapError("This Memory Vault cursor has expired. Obtain a complete snapshot before replacing the cursor.");
  if (after < (head.retainedAfter ?? 0)) throw expired();
  if (!Number.isInteger(limit) || limit < 1 || limit > 100) throw new Error("Memory Vault feed limit must be 1 to 100.");
  const end = Math.min(head.sequence, after + limit);
  const changes = [];
  for (let sequence = after + 1; sequence <= end; sequence += 1) {
    const event = await loadFeedEvent(feedEventFile(root, sequence), sequence);
    if (!event) throw new VaultFeedGapError("Memory Vault feed is incomplete. Obtain a complete snapshot before replacing the cursor.");
    if (sequence === after + 1 && head.pendingCutoff !== undefined && event.occurredAt <= head.pendingCutoff) throw expired();
    changes.push(event);
  }
  return { changes, cursor: `${head.generation}:${end}`, hasMore: end < head.sequence };
}
