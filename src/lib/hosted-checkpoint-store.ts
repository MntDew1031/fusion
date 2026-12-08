import { createHash, randomUUID } from "node:crypto";
import { constants } from "node:fs";
import { lstat, mkdir, open, readdir, realpath, rename, rmdir, unlink } from "node:fs/promises";
import path from "node:path";
import { z } from "zod";

export const HOSTED_CHECKPOINT_DIRECTORY = ".fusion-hosted-v1";
const MAX_FILE_BYTES = 250_000;
const MAX_JOURNAL_BYTES = 24_000_000;
const MAX_CHECKPOINTS = 16;
const STAGING = "file.tmp";
const PENDING = "next.json";
const PENDING_TEMP = "next.tmp";
const ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const SHA = /^[0-9a-f]{64}$/;

export type HostedFileState = { kind: "missing" } | { kind: "directory" } | { kind: "file"; bytes: Buffer; mode: number };
export type HostedCheckpointChange = { path: string; before: HostedFileState; after: HostedFileState };
export type HostedCheckpointSummary = { id: string; label: string; createdAt: number; undo: boolean; fileCount: number };

export interface HostedCheckpointScope {
  root: string;
  read(path: string): Promise<HostedFileState>;
  list(): Promise<HostedCheckpointSummary[]>;
  commit(label: string, changes: readonly HostedCheckpointChange[]): Promise<HostedCheckpointSummary>;
  restore(id: string): Promise<HostedCheckpointSummary | null>;
}

export class HostedWorkspaceConflict extends Error {}

type Journal = { workspace: string; summary: HostedCheckpointSummary; changes: readonly HostedCheckpointChange[] };
const processState = globalThis as typeof globalThis & { fusionHostedCheckpointLocks?: Map<string, Promise<void>> };
const locks = processState.fusionHostedCheckpointLocks ??= new Map();
const summarySchema = z.object({
  id: z.string().regex(ID), label: z.string().max(100), createdAt: z.number().int().nonnegative(),
  undo: z.boolean(), fileCount: z.number().int().nonnegative(),
});
const stateSchema = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("missing") }),
  z.object({ kind: z.literal("directory") }),
  z.object({ kind: z.literal("file"), mode: z.number().int().min(0).max(0o777), bytes: z.string().max(333_336) }),
]);
const journalSchema = z.object({
  version: z.literal(1), workspace: z.string(),
  changes: z.array(z.object({ path: z.string(), before: stateSchema, after: stateSchema })).min(1),
});

function digest(value: string) {
  return createHash("sha256").update(value).digest("hex");
}

function platformKey(value: string) {
  return process.platform === "win32" ? value.toLowerCase() : value;
}

function parts(relative: string) {
  const segments = relative.split("/");
  if (relative.length > 2048 || segments.some((segment) =>
    !segment || segment === "." || segment === ".." || /[\\:\x00-\x1f\x7f]/.test(segment) ||
    (process.platform === "win32" && (/[. ]$|[<>"|?*]/.test(segment) || /^(?:con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³])(?:\.|$)/i.test(segment))),
  )) throw new Error("Workspace paths must be relative and remain inside the configured root.");
  return segments;
}

function workspaceKey(workspace: string) {
  if (workspace !== ".") parts(workspace);
  return digest(platformKey(workspace));
}

function isMissing(error: unknown) {
  return (error as NodeJS.ErrnoException).code === "ENOENT";
}

async function see(target: string) {
  try { return await lstat(target); }
  catch (error) { if (!isMissing(error)) throw error; }
}

async function syncDirectory(directory: string) {
  if (process.platform === "win32") return;
  const handle = await open(directory, constants.O_RDONLY | constants.O_DIRECTORY | constants.O_NOFOLLOW);
  try { await handle.sync(); }
  finally { await handle.close(); }
}

async function requireCanonical(target: string) {
  if (process.platform === "win32" && await realpath(target) !== target) {
    throw new Error("Workspace paths must use their exact on-disk name.");
  }
}

async function directory(target: string, create = false, mode = 0o700) {
  let state = await see(target);
  if (!state && create) {
    try { await mkdir(target, { mode }); }
    catch (error) { if ((error as NodeJS.ErrnoException).code !== "EEXIST") throw error; }
    state = await see(target);
    await syncDirectory(path.dirname(target));
  }
  if (state && (!state.isDirectory() || state.isSymbolicLink())) throw new Error("Workspace boundary contains an unsupported path.");
  if (state) await requireCanonical(target);
  return Boolean(state);
}

function sameStat(a: Awaited<ReturnType<typeof lstat>>, b: Awaited<ReturnType<typeof lstat>>) {
  return a.dev === b.dev && a.ino === b.ino && a.mode === b.mode && a.nlink === b.nlink
    && a.size === b.size && a.mtimeMs === b.mtimeMs && a.ctimeMs === b.ctimeMs;
}

async function readBytes(target: string, limit: number, prefix = false): Promise<{ bytes: Buffer; mode: number } | undefined> {
  const state = await see(target);
  if (!state) return;
  if (!state.isFile() || state.nlink !== 1) throw new Error("Workspace snapshots require regular, unlinked files.");
  await requireCanonical(target);
  if (!prefix && state.size > limit) throw new Error("A file exceeds the workspace checkpoint size limit.");
  const handle = await open(target, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0) | (constants.O_NONBLOCK ?? 0));
  try {
    if (!sameStat(state, await handle.stat())) throw new HostedWorkspaceConflict("A workspace file changed during checkpoint capture.");
    const bytes = Buffer.alloc(Math.min(state.size, limit));
    let offset = 0;
    while (offset < bytes.length) {
      const { bytesRead } = await handle.read(bytes, offset, bytes.length - offset, offset);
      if (!bytesRead) break;
      offset += bytesRead;
    }
    const named = await see(target);
    if (offset !== bytes.length || !named || !sameStat(state, named) || !sameStat(state, await handle.stat())) {
      throw new HostedWorkspaceConflict("A workspace file changed during checkpoint capture.");
    }
    return { bytes, mode: state.mode & 0o777 };
  } finally { await handle.close(); }
}

async function readState(root: string, relative: string): Promise<HostedFileState> {
  const segments = parts(relative);
  let cursor = root;
  for (const segment of segments.slice(0, -1)) {
    cursor = path.join(cursor, segment);
    if (!(await directory(cursor))) return { kind: "missing" };
  }
  const target = path.join(cursor, segments.at(-1)!);
  const state = await see(target);
  if (state?.isDirectory() && !state.isSymbolicLink()) {
    await requireCanonical(target);
    return { kind: "directory" };
  }
  const data = await readBytes(target, MAX_FILE_BYTES);
  return data ? { kind: "file", ...data } : { kind: "missing" };
}

function sameState(left: HostedFileState, right: HostedFileState) {
  return left.kind === "file" && right.kind === "file"
    ? left.mode === right.mode && left.bytes.equals(right.bytes)
    : left.kind === right.kind;
}

function validateChanges(changes: readonly HostedCheckpointChange[]) {
  if (!changes.length) throw new Error("Checkpoint requires at least one workspace path.");
  if (changes.length > 4096) throw new Error("The changes exceed the workspace checkpoint size limit.");
  const paths = new Set<string>();
  let totalBytes = 0;
  for (const change of changes) {
    const key = platformKey(parts(change.path).join("/"));
    if (paths.has(key)) throw new Error("Checkpoint workspace paths must be unique.");
    paths.add(key);
    if (change.before.kind !== "missing" && change.after.kind !== "missing" && change.before.kind !== change.after.kind) {
      throw new Error("Checkpoints cannot change a path between a file and a directory.");
    }
    for (const state of [change.before, change.after]) {
      if (state.kind !== "file") continue;
      if (state.bytes.length > MAX_FILE_BYTES || state.mode < 0 || state.mode > 0o777 || !Number.isInteger(state.mode)) {
        throw new Error("A file exceeds the workspace checkpoint size or mode limits.");
      }
      totalBytes += state.bytes.length;
      if (totalBytes > MAX_JOURNAL_BYTES / 2) throw new Error("The changes exceed the workspace checkpoint size limit.");
    }
  }
}

async function writePrivate(target: string, bytes: Buffer, mode?: number) {
  const handle = await open(target, "wx", 0o600);
  try {
    await handle.writeFile(bytes);
    if (mode !== undefined) await handle.chmod(mode);
    await handle.sync();
  } finally { await handle.close(); }
}

async function removePrivate(target: string) {
  try { await unlink(target); }
  catch (error) { if (!isMissing(error)) throw error; }
}

function encodeState(state: HostedFileState) {
  return state.kind === "file" ? { ...state, bytes: state.bytes.toString("base64") } : state;
}

function decodeState(state: z.infer<typeof stateSchema>): HostedFileState {
  if (state.kind !== "file") return state;
  const bytes = Buffer.from(state.bytes, "base64");
  if (bytes.toString("base64") !== state.bytes) throw new Error("Checkpoint contains an invalid file snapshot.");
  return { ...state, bytes };
}

function splitRecord(bytes: Buffer) {
  const delimiter = bytes.indexOf(0x0a);
  if (delimiter < 0) throw new Error("Checkpoint metadata is incomplete.");
  return { summary: summarySchema.parse(JSON.parse(bytes.subarray(0, delimiter).toString("utf8"))), delimiter };
}

async function readJournal(target: string): Promise<Journal | undefined> {
  const data = await readBytes(target, MAX_JOURNAL_BYTES);
  if (!data) return;
  const { summary, delimiter } = splitRecord(data.bytes);
  const record = journalSchema.parse(JSON.parse(data.bytes.subarray(delimiter + 1).toString("utf8")));
  const changes = record.changes.map(({ path: relative, before, after }) => ({ path: relative, before: decodeState(before), after: decodeState(after) }));
  validateChanges(changes);
  return { summary, workspace: record.workspace, changes };
}

async function listRecords(records: string) {
  const summaries: HostedCheckpointSummary[] = [];
  for (const name of await readdir(records)) {
    const id = name.slice(0, -5);
    if (!name.endsWith(".json") || !ID.test(id)) continue;
    const data = await readBytes(path.join(records, name), 1024, true);
    if (!data) throw new Error("Checkpoint metadata disappeared.");
    const { summary } = splitRecord(data.bytes);
    if (summary.id !== id) throw new Error("Checkpoint identity does not match its record.");
    summaries.push(summary);
  }
  return summaries.sort((left, right) => right.createdAt - left.createdAt || right.id.localeCompare(left.id));
}

async function prune(records: string) {
  const excess = (await listRecords(records)).slice(MAX_CHECKPOINTS);
  for (const { id } of excess) await unlink(path.join(records, `${id}.json`));
  if (excess.length) await syncDirectory(records);
}

async function applyState(root: string, records: string, relative: string, expected: HostedFileState, desired: HostedFileState) {
  if (!sameState(await readState(root, relative), expected)) throw new HostedWorkspaceConflict("A workspace file changed before the checkpoint could publish.");
  if (sameState(expected, desired)) return;
  const target = path.join(root, ...parts(relative));
  const parent = path.dirname(target);
  if (desired.kind === "missing") {
    if (expected.kind === "directory") await rmdir(target);
    else await unlink(target);
  } else if (desired.kind === "directory") await mkdir(target);
  else {
    const staged = path.join(records, STAGING);
    await writePrivate(staged, desired.bytes, desired.mode);
    if (!sameState(await readState(root, relative), expected)) throw new HostedWorkspaceConflict("A workspace file changed before the checkpoint could publish.");
    await rename(staged, target);
    await syncDirectory(records);
  }
  await syncDirectory(parent);
}

async function applyChanges(root: string, records: string, changes: readonly HostedCheckpointChange[]) {
  const active = changes.filter(({ before, after }) => !sameState(before, after));
  const byDepth = (left: HostedCheckpointChange, right: HostedCheckpointChange) => parts(left.path).length - parts(right.path).length;
  const removals = active.filter(({ after }) => after.kind === "missing").sort((left, right) => byDepth(right, left));
  const writes = active.filter(({ after }) => after.kind !== "missing").sort(byDepth);
  for (const { path: relative, before, after } of [...removals, ...writes]) await applyState(root, records, relative, before, after);
}

async function verifyChanges(root: string, changes: readonly HostedCheckpointChange[]) {
  const removals = new Set(changes.filter(({ after }) => after.kind === "missing").map(({ path }) => path));
  for (const { path: relative, before, after } of changes) {
    if (!sameState(await readState(root, relative), before)) throw new HostedWorkspaceConflict("A workspace file changed since the checkpoint. Refresh before retrying.");
    if (before.kind === "directory" && after.kind === "missing") {
      const children = await readdir(path.join(root, ...parts(relative)));
      if (children.some((child) => !removals.has(`${relative}/${child}`))) {
        throw new HostedWorkspaceConflict("A workspace folder now contains changes outside this checkpoint.");
      }
    }
  }
}

async function promote(records: string, id: string) {
  const target = path.join(records, `${id}.json`);
  if (await see(target)) throw new Error("Checkpoint journal has a duplicate record ID.");
  await rename(path.join(records, PENDING), target);
  await syncDirectory(records);
  await prune(records);
}

async function withOwner<T>(key: string, action: () => Promise<T>): Promise<T> {
  const previous = locks.get(key) ?? Promise.resolve();
  const result = previous.then(action);
  const queued = result.then(() => undefined, () => undefined);
  locks.set(key, queued);
  try { return await result; }
  finally { if (locks.get(key) === queued) locks.delete(key); }
}

export class HostedCheckpointStore {
  private readonly root: string;

  constructor(root: string) { this.root = root; }

  private async paths(ownerKey?: string, create = false) {
    const privateRoot = path.join(this.root, HOSTED_CHECKPOINT_DIRECTORY);
    if (!(await directory(this.root)) || !(await directory(privateRoot, create))) return;
    const worktrees = path.join(privateRoot, "worktrees");
    const checkpoints = path.join(privateRoot, "checkpoints");
    if (!(await directory(worktrees, create)) || !(await directory(checkpoints, create))) return;
    if (!ownerKey) return { worktrees, checkpoints };
    const ownerWorktrees = path.join(worktrees, ownerKey);
    const ownerCheckpoints = path.join(checkpoints, ownerKey);
    if (!(await directory(ownerWorktrees, create)) || !(await directory(ownerCheckpoints, create))) return;
    return { worktrees: ownerWorktrees, checkpoints: ownerCheckpoints };
  }

  private async workspaceRoot(worktrees: string, workspace: string) {
    let root = worktrees;
    for (const part of workspace === "." ? [] : parts(workspace)) {
      root = path.join(root, part);
      if (!(await directory(root))) throw new Error("The selected hosted worktree is unavailable.");
    }
    return root;
  }

  private async reconcileOwner(worktrees: string, checkpoints: string) {
    for (const key of await readdir(checkpoints)) {
      if (!SHA.test(key)) continue;
      const records = path.join(checkpoints, key);
      if (!(await directory(records))) continue;
      await removePrivate(path.join(records, STAGING));
      await removePrivate(path.join(records, PENDING_TEMP));
      const pending = await readJournal(path.join(records, PENDING));
      if (!pending) { await prune(records); continue; }
      if (workspaceKey(pending.workspace) !== key) throw new Error("Checkpoint journal has an invalid workspace identity.");
      const root = await this.workspaceRoot(worktrees, pending.workspace);
      const undo: HostedCheckpointChange[] = [];
      let unchanged = false;
      for (const { path: relative, before, after } of pending.changes) {
        const current = await readState(root, relative);
        const beforeMatches = sameState(current, before);
        const afterMatches = sameState(current, after);
        if (!beforeMatches && !afterMatches) throw new HostedWorkspaceConflict("A pending checkpoint conflicts with a newer workspace change.");
        if (!afterMatches) unchanged = true;
        if (!beforeMatches) undo.push({ path: relative, before: after, after: before });
      }
      if (!unchanged) { await promote(records, pending.summary.id); continue; }
      if (undo.length) {
        await verifyChanges(root, undo);
        await applyChanges(root, records, undo);
      }
      await unlink(path.join(records, PENDING));
      await syncDirectory(records);
      await prune(records);
    }
  }

  async reconcile() {
    const roots = await this.paths();
    if (!roots) return 0;
    let ownersRequiringReview = 0;
    for (const key of await readdir(roots.checkpoints)) {
      if (!SHA.test(key)) continue;
      try {
        await withOwner(path.join(this.root, key), async () => {
          const owner = await this.paths(key);
          if (!owner) throw new Error("Hosted checkpoint owner storage is incomplete.");
          await this.reconcileOwner(owner.worktrees, owner.checkpoints);
        });
      } catch { ownersRequiringReview += 1; }
    }
    return ownersRequiringReview;
  }

  async run<T>(owner: string, workspace: string, action: (scope: HostedCheckpointScope) => Promise<T>): Promise<T> {
    if (!owner) throw new Error("A hosted checkpoint requires an owner.");
    const key = digest(owner);
    const workspaceHash = workspaceKey(workspace);
    return withOwner(path.join(this.root, key), async () => {
      const paths = await this.paths(key, true);
      if (!paths) throw new Error("Hosted checkpoint storage is unavailable.");
      await this.reconcileOwner(paths.worktrees, paths.checkpoints);
      const root = await this.workspaceRoot(paths.worktrees, workspace);
      const records = path.join(paths.checkpoints, workspaceHash);
      await directory(records, true);

      const commit = async (label: string, changes: readonly HostedCheckpointChange[], undo = false) => {
        validateChanges(changes);
        await verifyChanges(root, changes);
        const [last] = await listRecords(records);
        const summary = summarySchema.parse({ id: randomUUID(), label, undo, createdAt: Math.max(Date.now(), (last?.createdAt ?? 0) + 1),
          fileCount: changes.filter(({ before, after }) => before.kind === "file" || after.kind === "file").length });
        const body = Buffer.from(`${JSON.stringify(summary)}\n${JSON.stringify({ version: 1, workspace, changes: changes.map(({ path: relative, before, after }) => ({ path: relative, before: encodeState(before), after: encodeState(after) })) })}`);
        if (body.length > MAX_JOURNAL_BYTES) throw new Error("The changes exceed the workspace checkpoint size limit.");
        await writePrivate(path.join(records, PENDING_TEMP), body);
        await rename(path.join(records, PENDING_TEMP), path.join(records, PENDING));
        await syncDirectory(records);
        try {
          await applyChanges(root, records, changes);
          for (const { path: relative, after } of changes) {
            if (!sameState(await readState(root, relative), after)) throw new HostedWorkspaceConflict("A workspace file changed while the checkpoint was published.");
          }
        }
        catch (error) {
          await this.reconcileOwner(paths.worktrees, paths.checkpoints);
          throw error;
        }
        await promote(records, summary.id);
        return summary;
      };

      return action({ root,
        read: (relative) => readState(root, relative),
        list: () => listRecords(records),
        commit,
        restore: async (id) => {
          if (!ID.test(id)) return null;
          const journal = await readJournal(path.join(records, `${id}.json`));
          if (!journal) return null;
          if (journal.summary.id !== id || workspaceKey(journal.workspace) !== workspaceHash) throw new Error("Checkpoint identity does not match its record.");
          return commit("Undo restore", journal.changes.map(({ path: relative, before, after }) => ({ path: relative, before: after, after: before })), true);
        },
      });
    });
  }
}
