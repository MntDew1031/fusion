import "server-only";

import { createHash, randomUUID } from "node:crypto";
import { cp, lstat, mkdir, readFile, readdir, rm, rmdir, stat, unlink } from "node:fs/promises";
import path from "node:path";
import {
  atomicVaultWrite as atomicWrite, commitVaultAuthority, commitVaultFiles, commitVaultTree, ensureVaultDirectory,
  initializeVaultFeed, loadVaultCheckpoint, makeVaultReceipt, readVaultAuthority, readVaultFile, recoverVaultJournals, safeVaultTarget,
  syncVaultTree, validateVaultPurgeCopies, vaultConflictPreference, vaultFeedPage, vaultStage, withVaultAccess, VaultPathOccupiedError,
  type VaultAuthority, type VaultEvent, type VaultFileChange, type VaultOperationBinding, type VaultOperationResult,
} from "@/lib/memory-vault-journal";
import {
  DEFAULT_MEMORY_VAULT_CONFIG,
  MAX_MEMORY_VAULT_PINS,
  canonicalMemoryServerWorkspaceKey,
  memoryVaultConfigSchema,
  memoryVaultDirectoryPathSchema,
  memoryVaultDocumentSchema,
  memoryVaultPathSchema,
  memoryVaultRevisionIdSchema,
  memoryVaultRevisionSchema,
  memoryVaultWriteFolderPathSchema,
  memoryWorkspaceKeySchema,
  pathBelongsToMemoryServer,
  pathBelongsToWorkspace,
  type MemoryVaultConfig,
  type MemoryVaultContext,
  type MemoryVaultDocument,
  type MemoryVaultFileSummary,
  type MemoryVaultRevision,
  type MemoryVaultRevisionReason,
  type MemoryVaultRevisionSummary,
} from "@/lib/memory-vault-types";

const MAX_FILES = 500;
const MAX_FILE_BYTES = 100_000;
const MAX_PRELOADED_BYTES = 32_000;
const MAX_DIRECTORIES = 500;
const MAX_REVISIONS_PER_DOCUMENT = 20;

export type VaultSyncConflict = {
  code: "revision_conflict";
  path: string;
  expectedRevision: string | null;
  currentRevision: string | null;
  currentContent: string | null;
};

export class MemoryVaultConflictError extends Error {
  readonly conflict?: VaultSyncConflict;
  constructor(message: string, conflict?: VaultSyncConflict) {
    super(message);
    this.name = "MemoryVaultConflictError";
    this.conflict = conflict;
  }
}
export class MemoryVaultCheckpointError extends Error {}

function vaultRoot() {
  return path.resolve(
    /* turbopackIgnore: true */
    process.env.FUSION_MEMORY_DATA_ROOT ??
      (process.env.NODE_ENV === "production" ? "/data/memory-vaults" : path.join(process.cwd(), ".fusion-data/memory-vaults")),
  );
}

function ownerRoot(ownerId: string) {
  if (!ownerId) throw new Error("Memory Vault owner is required.");
  const safeOwner = createHash("sha256").update(ownerId).digest("hex");
  return path.join(vaultRoot(), safeOwner);
}

export { ownerRoot as memoryVaultOwnerRoot };

function contentHash(content: string) {
  return createHash("sha256").update(content).digest("hex");
}

function vaultPathKey(relative: string) {
  return relative.normalize("NFC").toLocaleLowerCase("en-US");
}

function vaultParents(relative: string) {
  const parts = relative.split("/");
  return parts.slice(0, -1).map((_, index) => parts.slice(0, index + 1).join("/"));
}

function historyDirectory(ownerId: string, requestedPath: string) {
  const safePath = memoryVaultPathSchema.parse(requestedPath);
  const key = createHash("sha256").update(safePath).digest("hex");
  return { safePath, directory: path.join(ownerRoot(ownerId), ".fusion", "history", key) };
}

export function withMemoryVaultOwner<T>(ownerId: string, operation: () => Promise<T>) {
  return withVaultAccess(ownerRoot(ownerId), operation);
}

export function reconcileMemoryVaults() {
  return recoverVaultJournals(vaultRoot());
}

export async function readMemoryVaultConfig(ownerId: string, workspaceKey: string): Promise<MemoryVaultConfig> {
  return withMemoryVaultOwner(ownerId, async () => {
    const target = await safeVaultTarget(ownerRoot(ownerId), `.fusion/workspaces/${memoryWorkspaceKeySchema.parse(workspaceKey)}.json`);
    const raw = await readVaultFile(target);
    return raw === null ? structuredClone(DEFAULT_MEMORY_VAULT_CONFIG) : memoryVaultConfigSchema.parse(JSON.parse(raw));
  });
}

async function writeWorkspaceConfig(ownerId: string, workspaceKey: string, config: MemoryVaultConfig) {
  const parsed = memoryVaultConfigSchema.parse(config);
  const permitted = parsed.selectedPaths.filter((filePath) =>
    filePath.startsWith("shared/") || filePath.startsWith("handoffs/") || pathBelongsToMemoryServer(filePath, workspaceKey),
  );
  const next = { ...parsed, selectedPaths: [...new Set(permitted)] };
  const target = await safeVaultTarget(ownerRoot(ownerId), `.fusion/workspaces/${memoryWorkspaceKeySchema.parse(workspaceKey)}.json`, true);
  await atomicWrite(target, JSON.stringify(next, null, 2));
  return next;
}

export async function updateMemoryVaultConfig(ownerId: string, workspaceKey: string, update: (current: MemoryVaultConfig) => MemoryVaultConfig) {
  return withMemoryVaultOwner(ownerId, async () =>
    writeWorkspaceConfig(ownerId, workspaceKey, update(await readMemoryVaultConfig(ownerId, workspaceKey))),
  );
}

function handoffPins(config: MemoryVaultConfig) {
  return [...new Set(config.selectedPaths.filter((filePath) => filePath.startsWith("handoffs/")))];
}

export function scopedMemoryPinLimit(config: MemoryVaultConfig) {
  return MAX_MEMORY_VAULT_PINS - handoffPins(config).length;
}

export async function writeMemoryVaultConfig(ownerId: string, workspaceKey: string, config: MemoryVaultConfig, { scopeServer = false } = {}) {
  const preferences = memoryVaultConfigSchema.omit({ workspacePresentation: true, serverSelection: true }).parse(config);
  return updateMemoryVaultConfig(ownerId, workspaceKey, (current) => ({
    ...preferences,
    ...(scopeServer && {
      selectedPaths: [...new Set([...preferences.selectedPaths, ...handoffPins(current)])],
      defaultWriteFolder: preferences.defaultWriteFolder ?? current.defaultWriteFolder,
    }),
    ...(current.workspacePresentation && { workspacePresentation: current.workspacePresentation }),
    ...(current.serverSelection && { serverSelection: current.serverSelection }),
  }));
}

export async function listMemoryVaultConfigs(ownerId: string) {
  return withMemoryVaultOwner(ownerId, () => loadMemoryVaultConfigs(ownerId));
}

async function loadMemoryVaultConfigs(ownerId: string) {
  const directory = await safeVaultTarget(ownerRoot(ownerId), ".fusion/workspaces");
  let entries;
  try {
    if (!(await lstat(directory)).isDirectory()) throw new Error("Memory Vault settings folder is unavailable.");
    entries = await readdir(directory, { withFileTypes: true });
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return [];
    throw error;
  }
  const configs = await Promise.all(entries.map(async (entry) => {
    if (!entry.isFile() || !entry.name.endsWith(".json")) return null;
    const workspaceKey = entry.name.slice(0, -5);
    if (!memoryWorkspaceKeySchema.safeParse(workspaceKey).success) return null;
    try {
      return { workspaceKey, config: await readMemoryVaultConfig(ownerId, workspaceKey) };
    } catch {
      return null;
    }
  }));
  return configs.filter((entry): entry is { workspaceKey: string; config: MemoryVaultConfig } => Boolean(entry))
    .sort((left, right) => left.workspaceKey.localeCompare(right.workspaceKey));
}

export function effectiveMemoryWriteFolder(workspaceKey: string, config: MemoryVaultConfig, scopeServer = false) {
  const fallback = `workspaces/${memoryWorkspaceKeySchema.parse(workspaceKey)}`;
  return memoryVaultWriteFolderPathSchema.parse(
    config.defaultWriteFolder && (!scopeServer || pathBelongsToMemoryServer(config.defaultWriteFolder, workspaceKey))
      ? config.defaultWriteFolder : fallback,
  );
}

async function walk(current: string, root: string, results: string[]) {
  if (results.length >= MAX_FILES) return;
  let entries;
  try {
    entries = await readdir(current, { withFileTypes: true });
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return;
    throw error;
  }
  for (const entry of entries) {
    if (results.length >= MAX_FILES || entry.name === ".fusion" || entry.isSymbolicLink()) continue;
    const absolute = path.join(current, entry.name);
    if (entry.isDirectory()) await walk(absolute, root, results);
    if (entry.isFile() && /\.(md|txt|json|ya?ml)$/i.test(entry.name)) {
      results.push(path.relative(root, absolute).split(path.sep).join("/"));
    }
  }
}

async function walkDirectories(current: string, root: string, results: string[]) {
  if (results.length >= MAX_DIRECTORIES) return;
  let entries;
  try {
    entries = await readdir(current, { withFileTypes: true });
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return;
    throw error;
  }
  for (const entry of entries) {
    if (results.length >= MAX_DIRECTORIES || entry.name === ".fusion" || entry.isSymbolicLink() || !entry.isDirectory()) continue;
    const absolute = path.join(current, entry.name);
    const relative = path.relative(root, absolute).split(path.sep).join("/");
    if (memoryVaultDirectoryPathSchema.safeParse(relative).success) results.push(relative);
    await walkDirectories(absolute, root, results);
  }
}

export async function listMemoryDirectories(ownerId: string) {
  return withMemoryVaultOwner(ownerId, async () => {
    const root = ownerRoot(ownerId);
    await safeVaultTarget(root, "shared");
    const directories: string[] = [];
    await walkDirectories(root, root, directories);
    return directories.sort((left, right) => left.localeCompare(right));
  });
}

export async function listMemoryWorkspaceKeys(ownerId: string) {
  return withMemoryVaultOwner(ownerId, () => loadMemoryWorkspaceKeys(ownerId));
}

async function loadMemoryWorkspaceKeys(ownerId: string) {
  try {
    const folder = await safeVaultTarget(ownerRoot(ownerId), "workspaces");
    const found = await lstat(folder);
    if (!found.isDirectory()) throw new Error("Workspace memory folders are unavailable.");
    const entries = await readdir(folder, { withFileTypes: true });
    return entries.filter((entry) => entry.isDirectory() && memoryWorkspaceKeySchema.safeParse(entry.name).success)
      .map((entry) => entry.name);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return [];
    throw error;
  }
}

export async function createMemoryDirectory(ownerId: string, requestedPath: string) {
  return withMemoryVaultOwner(ownerId, async () => {
    const safePath = memoryVaultDirectoryPathSchema.parse(requestedPath);
    const directories = await listMemoryDirectories(ownerId);
    if (!directories.includes(safePath) && directories.length >= MAX_DIRECTORIES) throw new Error("The memory vault is limited to 500 folders.");
    await ensureVaultDirectory(await safeVaultTarget(ownerRoot(ownerId), safePath, true));
    return { path: safePath, created: true as const };
  });
}

async function removeEmptyDirectoryTree(target: string) {
  const entries = await readdir(target, { withFileTypes: true });
  if (entries.some((entry) => !entry.isDirectory() || entry.isSymbolicLink())) {
    throw new MemoryVaultConflictError("Delete the notes in this folder before deleting the folder.");
  }
  for (const entry of entries) await removeEmptyDirectoryTree(path.join(target, entry.name));
  try {
    await rmdir(target);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOTEMPTY") {
      throw new MemoryVaultConflictError("The folder changed while it was being deleted. Refresh and try again.");
    }
    throw error;
  }
}

async function clearDeletedWriteFolderDefaults(ownerId: string, deletedPath: string) {
  const configDirectory = await safeVaultTarget(ownerRoot(ownerId), ".fusion/workspaces");
  let entries;
  try {
    if (!(await lstat(configDirectory)).isDirectory()) throw new Error("Memory Vault settings folder is unavailable.");
    entries = await readdir(configDirectory, { withFileTypes: true });
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return;
    throw error;
  }
  for (const entry of entries) {
    if (!entry.isFile() || !entry.name.endsWith(".json")) continue;
    const workspaceKey = entry.name.slice(0, -5);
    if (!memoryWorkspaceKeySchema.safeParse(workspaceKey).success) continue;
    const config = await readMemoryVaultConfig(ownerId, workspaceKey);
    if (!config.defaultWriteFolder || (config.defaultWriteFolder !== deletedPath && !config.defaultWriteFolder.startsWith(`${deletedPath}/`))) continue;
    await writeMemoryVaultConfig(ownerId, workspaceKey, { ...config, defaultWriteFolder: `workspaces/${workspaceKey}` });
  }
}

export async function deleteEmptyMemoryDirectory(ownerId: string, requestedPath: string) {
  return withMemoryVaultOwner(ownerId, async () => {
    const safePath = memoryVaultDirectoryPathSchema.parse(requestedPath);
    const target = await safeVaultTarget(ownerRoot(ownerId), safePath);
    if (!(await lstat(target)).isDirectory()) throw new Error("Choose a Memory Vault folder.");
    await removeEmptyDirectoryTree(target);
    await clearDeletedWriteFolderDefaults(ownerId, safePath);
    return { deleted: true as const, path: safePath };
  });
}

export async function readMemoryDocument(ownerId: string, requestedPath: string): Promise<MemoryVaultDocument> {
  return withMemoryVaultOwner(ownerId, async () => {
    const safePath = memoryVaultPathSchema.parse(requestedPath);
    const target = await safeVaultTarget(ownerRoot(ownerId), safePath);
    const fileStat = await lstat(target);
    if (fileStat.isDirectory()) throw new VaultPathOccupiedError("A Memory Vault folder occupies that path.");
    if (!fileStat.isFile() || fileStat.size > MAX_FILE_BYTES) throw new Error("Memory file is unavailable or exceeds 100 KB.");
    const content = await readVaultFile(target);
    if (content === null) throw Object.assign(new Error("Memory file is unavailable."), { code: "ENOENT" });
    return { path: safePath, content, size: Buffer.byteLength(content), updatedAt: Math.trunc(fileStat.mtimeMs), hash: contentHash(content) };
  });
}

async function planMemoryHistory(ownerId: string, document: MemoryVaultDocument, reason: MemoryVaultRevisionReason) {
  const existingRevisions = await loadMemoryDocumentHistory(ownerId, document.path);
  const createdAt = Math.max(Date.now(), (existingRevisions[0]?.createdAt ?? -1) + 1);
  const id = memoryVaultRevisionIdSchema.parse(`${createdAt}-${randomUUID()}`);
  const revision = memoryVaultRevisionSchema.parse({
    id,
    path: document.path,
    createdAt,
    reason,
    size: document.size,
    hash: document.hash,
    content: document.content,
  });
  const prefix = `.fusion/history/${contentHash(document.path)}`;
  const root = ownerRoot(ownerId);
  const files: VaultFileChange[] = [{ path: `${prefix}/${id}.json`, before: null, after: JSON.stringify(revision) }];
  for (const stale of existingRevisions.slice(MAX_REVISIONS_PER_DOCUMENT - 1)) {
    const relative = `${prefix}/${stale.id}.json`;
    files.push({ path: relative, before: await readVaultFile(await safeVaultTarget(root, relative)), after: null });
  }
  return files;
}

async function loadMemoryDocumentHistory(ownerId: string, requestedPath: string): Promise<MemoryVaultRevisionSummary[]> {
  const { safePath } = historyDirectory(ownerId, requestedPath);
  const directory = await safeVaultTarget(ownerRoot(ownerId), `.fusion/history/${contentHash(safePath)}`);
  let entries;
  try {
    if (!(await lstat(directory)).isDirectory()) throw new Error("Memory Vault history folder is unavailable.");
    entries = await readdir(/* turbopackIgnore: true */ directory, { withFileTypes: true });
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return [];
    throw error;
  }
  const revisions = await Promise.all(entries.filter((entry) => entry.isFile() && entry.name.endsWith(".json")).map(async (entry) => {
    try {
      const raw = await readVaultFile(path.join(directory, entry.name));
      if (raw === null) return null;
      const parsed = memoryVaultRevisionSchema.parse(JSON.parse(raw));
      if (parsed.path !== safePath) return null;
      const { content: _content, ...summary } = parsed;
      void _content;
      return summary;
    } catch {
      return null;
    }
  }));
  return revisions
    .filter((revision): revision is MemoryVaultRevisionSummary => Boolean(revision))
    .sort((left, right) => right.createdAt - left.createdAt || right.id.localeCompare(left.id));
}

export async function listMemoryDocumentHistory(ownerId: string, requestedPath: string): Promise<MemoryVaultRevisionSummary[]> {
  return withMemoryVaultOwner(ownerId, async () => (await loadMemoryDocumentHistory(ownerId, requestedPath)).slice(0, MAX_REVISIONS_PER_DOCUMENT));
}

export async function readMemoryDocumentRevision(ownerId: string, requestedPath: string, revisionId: string): Promise<MemoryVaultRevision> {
  return withMemoryVaultOwner(ownerId, async () => {
    const safePath = memoryVaultPathSchema.parse(requestedPath);
    const id = memoryVaultRevisionIdSchema.parse(revisionId);
    const raw = await readVaultFile(await safeVaultTarget(ownerRoot(ownerId), `.fusion/history/${contentHash(safePath)}/${id}.json`));
    if (raw === null) throw new Error("Memory revision is unavailable.");
    const revision = memoryVaultRevisionSchema.parse(JSON.parse(raw));
    if (revision.path !== safePath) throw new Error("Memory revision does not belong to this note.");
    return revision;
  });
}

export async function listMemoryDocuments(ownerId: string): Promise<MemoryVaultFileSummary[]> {
  return withMemoryVaultOwner(ownerId, () => loadMemoryDocuments(ownerId));
}

async function loadMemoryDocuments(ownerId: string): Promise<MemoryVaultFileSummary[]> {
  const root = ownerRoot(ownerId);
  await safeVaultTarget(root, "shared");
  const paths: string[] = [];
  await walk(root, root, paths);
  const documents = await Promise.all(paths.map(async (filePath) => {
    try {
      const document = await readMemoryDocument(ownerId, filePath);
      return { path: document.path, size: document.size, updatedAt: document.updatedAt, hash: document.hash };
    } catch {
      return null;
    }
  }));
  return documents.filter((document): document is MemoryVaultFileSummary => Boolean(document)).sort((left, right) => left.path.localeCompare(right.path));
}

export async function writeMemoryDocument(ownerId: string, input: {
  path: string;
  content: string;
  mode: "create" | "overwrite";
  expectedHash?: string;
}) {
  return withMemoryVaultOwner(ownerId, async () => {
    const expected = input.mode === "create" ? null : input.expectedHash;
    if (expected === undefined) throw new MemoryVaultConflictError(
      "The memory file changed after it was read. Read it again before overwriting.",
      revisionConflict(input.path, null, await currentMemoryDocument(ownerId, input.path)),
    );
    await applyOneMemoryChange(ownerId, { kind: "write", path: input.path, expectedRevision: expected, content: input.content });
    return readMemoryDocument(ownerId, input.path);
  });
}

export type VaultSyncMutation =
  | { kind: "write"; path: string; expectedRevision: string | null; content: string }
  | { kind: "delete"; path: string; expectedRevision: string }
  | { kind: "rename"; path: string; toPath: string; expectedRevision: string };

type BatchResult =
  | { index: number; status: "applied"; revision: string | null }
  | { index: number; status: "conflict"; conflict: VaultSyncConflict };

function revisionConflict(path: string, expectedRevision: string | null, current: MemoryVaultDocument | null): VaultSyncConflict {
  return { code: "revision_conflict", path, expectedRevision, currentRevision: current?.hash ?? null, currentContent: current?.content ?? null };
}

async function currentMemoryDocument(ownerId: string, relative: string) {
  try { return await readMemoryDocument(ownerId, relative); }
  catch (error) { if ((error as NodeJS.ErrnoException).code === "ENOENT") return null; throw error; }
}

async function memoryWriteTarget(ownerId: string, relative: string) {
  try { return { document: await currentMemoryDocument(ownerId, relative), occupied: false }; }
  catch (error) {
    if (error instanceof VaultPathOccupiedError) return { document: null, occupied: true };
    throw error;
  }
}

function initMemoryFeed(ownerId: string) {
  return initializeVaultFeed(ownerRoot(ownerId), async () => (await listMemoryDocuments(ownerId)).map(({ path, hash }) => ({
    kind: "create", path, revision: hash, previousRevision: null,
  })));
}

export function readVaultSyncFeed(ownerId: string, cursor: string | null, limit: number) {
  return withMemoryVaultOwner(ownerId, async () => vaultFeedPage(ownerRoot(ownerId), await initMemoryFeed(ownerId), cursor, limit));
}

export function captureMemoryVaultFeedCursor(ownerId: string) {
  return withMemoryVaultOwner(ownerId, async () => {
    const head = await initMemoryFeed(ownerId);
    return `${head.generation}:${head.sequence}`;
  });
}

export function readMemoryVaultAuthority(ownerId: string) {
  return withMemoryVaultOwner(ownerId, async () => {
    const sourceOfTruth = await readVaultAuthority(ownerRoot(ownerId));
    return { sourceOfTruth, preferredResolution: vaultConflictPreference(sourceOfTruth) };
  });
}

export function updateMemoryVaultAuthority(ownerId: string, expected: VaultAuthority, sourceOfTruth: VaultAuthority, binding: VaultOperationBinding) {
  return withMemoryVaultOwner(ownerId, async (): Promise<VaultOperationResult> => {
    const current = await readMemoryVaultAuthority(ownerId);
    if (current.sourceOfTruth !== expected) return {
      httpStatus: 409,
      body: { error: { code: "authority_conflict", message: "The Vault source of truth changed. Read the current setting before retrying." }, ...current },
    };
    const result = { httpStatus: 200 as const, body: { sourceOfTruth, preferredResolution: vaultConflictPreference(sourceOfTruth) } };
    if (sourceOfTruth !== expected) {
      await commitVaultAuthority(ownerRoot(ownerId), await initMemoryFeed(ownerId), sourceOfTruth, makeVaultReceipt(binding, result));
    }
    return result;
  });
}

export function applyVaultSyncBatch(
  ownerId: string, changes: VaultSyncMutation[],
  historyReason: MemoryVaultRevisionReason = "overwrite", binding?: VaultOperationBinding,
) {
  return withMemoryVaultOwner(ownerId, async () => {
    if (changes.length < 1 || changes.length > 100) throw new Error("Memory Vault batches require 1 to 100 changes.");
    const root = ownerRoot(ownerId);
    await safeVaultTarget(root, "shared");
    const existing: string[] = [];
    await walk(root, root, existing);
    const notePaths = new Map(existing.filter((note) => memoryVaultPathSchema.safeParse(note).success).map((note) => [vaultPathKey(note), note]));
    const touched = new Map<string, MemoryVaultDocument | null>();
    const parentSpellings = new Map(existing.flatMap((note) => vaultParents(note).map((parent) => [vaultPathKey(parent), parent] as const)));
    const aliasesParent = (relative: string) => vaultParents(relative).some((parent) => {
      const spelling = parentSpellings.get(vaultPathKey(parent));
      return spelling !== undefined && spelling !== parent;
    });
    const recordParents = (relative: string) => {
      for (const parent of vaultParents(relative)) parentSpellings.set(vaultPathKey(parent), parent);
    };
    const overlaps = (key: string) => [...touched.keys()].some((other) =>
      key === other || key.startsWith(`${other}/`) || other.startsWith(`${key}/`));
    const files: VaultFileChange[] = [];
    const events: VaultEvent[] = [];
    const results: BatchResult[] = [];
    for (const [index, change] of changes.entries()) {
      const relative = memoryVaultPathSchema.parse(change.path);
      const key = vaultPathKey(relative);
      const existingPath = notePaths.get(key);
      const target = await memoryWriteTarget(ownerId, existingPath ?? relative);
      const current = touched.has(key) ? touched.get(key)! : target.document;
      if (overlaps(key) || target.occupied || (change.kind === "write" && !current && aliasesParent(relative))
        || (existingPath && existingPath !== relative) || (current?.hash ?? null) !== change.expectedRevision) {
        results.push({ index, status: "conflict", conflict: revisionConflict(relative, change.expectedRevision, current) });
        continue;
      }
      if (change.kind === "rename") {
        const to = memoryVaultPathSchema.parse(change.toPath);
        const toKey = vaultPathKey(to);
        const destination = await memoryWriteTarget(ownerId, notePaths.get(toKey) ?? to);
        const occupied = touched.has(toKey) ? touched.get(toKey)! : destination.document;
        if (overlaps(toKey) || destination.occupied || occupied || aliasesParent(to) || toKey === key || toKey.startsWith(`${key}/`) || key.startsWith(`${toKey}/`)) {
          results.push({ index, status: "conflict", conflict: revisionConflict(to, null, occupied) });
          continue;
        }
        if (!current) throw new Error("The Memory Vault rename requires an existing note.");
        files.push(...await planMemoryHistory(ownerId, current, "delete"));
        files.push({ path: relative, before: current.content, after: null }, { path: to, before: null, after: current.content });
        events.push({ kind: "rename", path: to, fromPath: relative, revision: current.hash, previousRevision: current.hash });
        touched.set(key, null);
        touched.set(toKey, { ...current, path: to });
        recordParents(to);
        notePaths.delete(key);
        touched.set(key, null);
        notePaths.set(toKey, to);
        results.push({ index, status: "applied", revision: current.hash });
      } else if (change.kind === "delete") {
        if (!current) throw new Error("The Memory Vault deletion requires an existing note.");
        files.push(...await planMemoryHistory(ownerId, current, "delete"));
        files.push({ path: relative, before: current.content, after: null });
        events.push({ kind: "delete", path: relative, revision: null, previousRevision: current.hash });
        notePaths.delete(key);
        touched.set(key, null);
        results.push({ index, status: "applied", revision: null });
      } else {
        if (Buffer.byteLength(change.content) > MAX_FILE_BYTES || Buffer.from(change.content).toString("utf8") !== change.content) {
          throw new Error("Memory files must be valid UTF-8 and are limited to 100 KB.");
        }
        if (!current && notePaths.size >= MAX_FILES) throw new Error("The memory vault is limited to 500 files.");
        const revision = contentHash(change.content);
        if (current?.content !== change.content) {
          if (current) files.push(...await planMemoryHistory(ownerId, current, historyReason));
          files.push({ path: relative, before: current?.content ?? null, after: change.content });
          events.push({ kind: current ? "update" : "create", path: relative, revision, previousRevision: current?.hash ?? null });
        }
        notePaths.set(key, relative);
        recordParents(relative);
        touched.set(key, { path: relative, hash: revision, content: change.content, size: Buffer.byteLength(change.content), updatedAt: Date.now() });
        results.push({ index, status: "applied", revision });
      }
    }
    const body = binding ? {
      // Retain conflict revisions without keeping a second copy of note content in receipts.
      results: results.map((row) => row.status === "conflict" ? { ...row, conflict: { ...row.conflict, currentContent: null } } : row),
      ...await readMemoryVaultAuthority(ownerId),
    } : { results };
    const status = results.every(({ status }) => status === "conflict") ? 409 : 200;
    if (files.length) {
      await commitVaultFiles(root, await initMemoryFeed(ownerId), files, events, binding && makeVaultReceipt(binding, { httpStatus: status, body }));
    }
    return body;
  });
}

async function applyOneMemoryChange(ownerId: string, change: VaultSyncMutation, reason?: MemoryVaultRevisionReason) {
  const { results: [result] } = await applyVaultSyncBatch(ownerId, [change], reason);
  if (result.status === "conflict") throw new MemoryVaultConflictError("The memory file changed. Read it again and retry.", result.conflict);
}

type PortableImportPayload = {
  documents: MemoryVaultDocument[];
  directories: string[];
  workspaceConfigs: Array<{ workspaceKey: string; config: MemoryVaultConfig }>;
  history: Array<{ path: string; revisions: MemoryVaultRevision[] }>;
  expectedHashes: Record<string, string>;
};

async function pathExists(target: string) {
  try {
    await stat(target);
    return true;
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return false;
    throw error;
  }
}

export function memoryVaultStateToken(ownerId: string) {
  return withMemoryVaultOwner(ownerId, async () => vaultTreeHash(ownerRoot(ownerId)));
}

async function vaultTreeHash(root: string) {
  await safeVaultTarget(root, "shared");
  const hash = createHash("sha256");
  async function visit(current: string) {
    let entries;
    try {
      entries = await readdir(current, { withFileTypes: true });
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === "ENOENT") return;
      throw error;
    }
    entries.sort((left, right) => left.name < right.name ? -1 : left.name > right.name ? 1 : 0);
    for (const entry of entries) {
      if (entry.isSymbolicLink()) throw new Error("Memory Vault imports cannot run while symbolic links are present.");
      const absolute = path.join(current, entry.name);
      const relative = path.relative(root, absolute).split(path.sep).join("/");
      if (entry.isDirectory()) {
        hash.update(JSON.stringify(["directory", relative]) + "\n");
        await visit(absolute);
      } else if (entry.isFile()) {
        const content = await readVaultFile(absolute);
        if (content === null) throw new Error("Memory Vault file disappeared during review.");
        hash.update(JSON.stringify(["file", relative, contentHash(content)]) + "\n");
      } else throw new Error("Memory Vault archive contains an unsupported file.");
    }
  }
  await visit(root);
  return hash.digest("hex");
}

function stagedTarget(stageRoot: string, safePath: string) {
  const target = path.resolve(stageRoot, safePath);
  if (!target.startsWith(`${stageRoot}${path.sep}`)) throw new Error("Memory archive path escaped the staged vault.");
  return target;
}

async function stagedDocument(stageRoot: string, requestedPath: string): Promise<MemoryVaultDocument | null> {
  const safePath = memoryVaultPathSchema.parse(requestedPath);
  const target = stagedTarget(stageRoot, safePath);
  try {
    const fileStat = await stat(target);
    if (!fileStat.isFile() || fileStat.size > MAX_FILE_BYTES) throw new Error("A staged Memory note is invalid.");
    const content = await readFile(target, "utf8");
    return { path: safePath, content, size: Buffer.byteLength(content), updatedAt: Math.trunc(fileStat.mtimeMs), hash: contentHash(content) };
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return null;
    throw error;
  }
}

async function writeStagedRevision(stageRoot: string, requestedPath: string, revision: Omit<MemoryVaultRevision, "id" | "path">) {
  const safePath = memoryVaultPathSchema.parse(requestedPath);
  const id = memoryVaultRevisionIdSchema.parse(`${revision.createdAt}-${randomUUID()}`);
  const parsed = memoryVaultRevisionSchema.parse({ ...revision, id, path: safePath });
  const directory = stagedTarget(stageRoot, `.fusion/history/${createHash("sha256").update(safePath).digest("hex")}`);
  await atomicWrite(path.join(directory, `${id}.json`), JSON.stringify(parsed));
}

async function pruneStagedHistory(stageRoot: string, requestedPath: string) {
  const safePath = memoryVaultPathSchema.parse(requestedPath);
  const directory = stagedTarget(stageRoot, `.fusion/history/${createHash("sha256").update(safePath).digest("hex")}`);
  let entries;
  try {
    entries = await readdir(directory, { withFileTypes: true });
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return;
    throw error;
  }
  const revisions = (await Promise.all(entries.filter((entry) => entry.isFile() && entry.name.endsWith(".json")).map(async (entry) => {
    try {
      const revision = memoryVaultRevisionSchema.parse(JSON.parse(await readFile(path.join(directory, entry.name), "utf8")));
      return revision.path === safePath ? { entry: entry.name, revision } : null;
    } catch {
      return null;
    }
  }))).filter((entry): entry is { entry: string; revision: MemoryVaultRevision } => Boolean(entry))
    .sort((left, right) => right.revision.createdAt - left.revision.createdAt || right.revision.id.localeCompare(left.revision.id));
  await Promise.all(revisions.slice(MAX_REVISIONS_PER_DOCUMENT).map((entry) => unlink(path.join(directory, entry.entry))));
}

type PortableImportOptions = { checkpoint?: boolean; receipt?: (checkpointId: string | null) => ReturnType<typeof makeVaultReceipt> };
export async function applyPortableMemoryVaultImport(ownerId: string, input: PortableImportPayload, options: PortableImportOptions = {}) {
  return withMemoryVaultOwner(ownerId, () => installPortableMemoryVault(ownerId, input, options));
}

async function installPortableMemoryVault(ownerId: string, input: PortableImportPayload, { checkpoint, receipt }: PortableImportOptions) {
  const documents = input.documents.map((document) => memoryVaultDocumentSchema.parse(document));
  const directories = [...new Set(input.directories.map((directory) => memoryVaultDirectoryPathSchema.parse(directory)))];
  const workspaceConfigs = input.workspaceConfigs.map(({ workspaceKey, config }) => ({ workspaceKey: memoryWorkspaceKeySchema.parse(workspaceKey), config: memoryVaultConfigSchema.omit({ serverSelection: true }).parse(config) }));
  if (new Set(documents.map((document) => document.path.toLocaleLowerCase("en-US"))).size !== documents.length) throw new Error("The reviewed archive selection contains duplicate Memory paths.");
  const currentInventory = await listMemoryDocuments(ownerId);
  const mergedPaths = new Set(currentInventory.map((document) => document.path));
  documents.forEach((document) => mergedPaths.add(document.path));
  if (mergedPaths.size > MAX_FILES) throw new Error("The restored Memory Vault would exceed the 500-file limit.");
  const currentDirectories = await listMemoryDirectories(ownerId);
  if (new Set([...currentDirectories, ...directories]).size > MAX_DIRECTORIES) throw new Error("The restored Memory Vault would exceed the 500-folder limit.");

  const root = ownerRoot(ownerId);
  const staged = randomUUID();
  const stageRoot = vaultStage(root, staged);
  await ensureVaultDirectory(path.dirname(root));
  const initialToken = await vaultTreeHash(root);
  const rootPresent = await pathExists(root);
  if (checkpoint && !rootPresent) await ensureVaultDirectory(root);
  let publishing = false;
  try {
    if (rootPresent) await cp(root, stageRoot, { recursive: true, errorOnExist: true, force: false });
    else await mkdir(stageRoot, { recursive: true, mode: 0o700 });

    for (const directory of directories) await mkdir(stagedTarget(stageRoot, directory), { recursive: true, mode: 0o700 });
    for (const document of documents) {
      const current = await stagedDocument(stageRoot, document.path);
      if (current) {
        if (input.expectedHashes[document.path] !== current.hash) throw new MemoryVaultConflictError(`The ${document.path} note changed after archive review.`);
        await writeStagedRevision(stageRoot, document.path, { createdAt: Date.now(), reason: "overwrite", size: current.size, hash: current.hash, content: current.content });
      } else if (input.expectedHashes[document.path]) {
        throw new MemoryVaultConflictError(`The ${document.path} note no longer matches the reviewed archive plan.`);
      }
      await atomicWrite(stagedTarget(stageRoot, document.path), document.content);
    }

    for (const group of input.history) {
      if (!documents.some((document) => document.path === group.path)) continue;
      for (const revision of group.revisions) {
        await writeStagedRevision(stageRoot, group.path, {
          createdAt: revision.createdAt,
          reason: revision.reason,
          size: revision.size,
          hash: revision.hash,
          content: revision.content,
        });
      }
      await pruneStagedHistory(stageRoot, group.path);
    }

    for (const { workspaceKey, config } of workspaceConfigs) {
      const permitted = config.selectedPaths.filter((filePath) => filePath.startsWith("shared/") || filePath.startsWith("handoffs/") || pathBelongsToMemoryServer(filePath, workspaceKey));
      const { serverSelection } = await readMemoryVaultConfig(ownerId, workspaceKey);
      const next = { ...config, selectedPaths: [...new Set(permitted)].slice(0, 16), ...(serverSelection && { serverSelection }) };
      await atomicWrite(stagedTarget(stageRoot, `.fusion/workspaces/${workspaceKey}.json`), JSON.stringify(next, null, 2));
    }

    for (const directory of directories) {
      const directoryStat = await stat(stagedTarget(stageRoot, directory));
      if (!directoryStat.isDirectory()) throw new Error(`The staged ${directory} Memory folder could not be verified.`);
    }
    for (const document of documents) {
      const staged = await stagedDocument(stageRoot, document.path);
      if (!staged || staged.size !== document.size || staged.hash !== document.hash) throw new Error(`The staged ${document.path} Memory note could not be verified.`);
    }
    for (const { workspaceKey } of workspaceConfigs) {
      const raw = await readFile(stagedTarget(stageRoot, `.fusion/workspaces/${workspaceKey}.json`), "utf8");
      memoryVaultConfigSchema.parse(JSON.parse(raw));
    }

    if ((await vaultTreeHash(root)) !== initialToken) throw new MemoryVaultConflictError("The Memory Vault changed while the archive was staged. Preview it again before restoring.");
    await syncVaultTree(stageRoot);
    const head = await initMemoryFeed(ownerId);
    const previous = new Map(currentInventory.map(({ path, hash }) => [path, hash]));
    const events: VaultEvent[] = documents.flatMap(({ path, hash }) => {
      const old = previous.get(path) ?? null;
      return old === hash ? [] : [{ kind: old ? "update" : "create", path, revision: hash, previousRevision: old }];
    });
    const retention = checkpoint ? { expectedState: await vaultTreeHash(stageRoot), previousState: initialToken } : undefined;
    publishing = true;
    return await commitVaultTree(root, head, staged, events, retention, undefined, { receipt });
  } catch (error) {
    if (!publishing) await rm(stageRoot, { recursive: true, force: true });
    throw error;
  }
}

export async function undoPortableMemoryVaultImport(ownerId: string, checkpointId: string, binding?: VaultOperationBinding) {
  return withMemoryVaultOwner(ownerId, async () => {
    const root = ownerRoot(ownerId);
    const checkpoint = await loadVaultCheckpoint(root, checkpointId);
    if (!checkpoint || !checkpoint.previousTree) throw new MemoryVaultCheckpointError("Memory Vault checkpoint was not found.");
    if ((await vaultTreeHash(root)) !== checkpoint.expectedState) {
      throw new MemoryVaultConflictError("The Memory Vault changed after migration. Review later changes before undoing.");
    }
    if ((await vaultTreeHash(checkpoint.before)) !== checkpoint.previousState) {
      throw new MemoryVaultCheckpointError("Memory Vault checkpoint no longer matches its original content.");
    }
    const head = await initMemoryFeed(ownerId);
    const current = new Map((await listMemoryDocuments(ownerId)).map(({ path, hash }) => [path, hash]));
    const paths: string[] = [];
    await walk(checkpoint.before, checkpoint.before, paths);
    const restored = new Map<string, string>();
    for (const relative of paths) {
      const note = await stagedDocument(checkpoint.before, relative);
      if (note) restored.set(relative, note.hash);
    }
    const events: VaultEvent[] = [];
    for (const [relative, revision] of restored) {
      const previous = current.get(relative) ?? null;
      if (revision !== previous) events.push({ kind: previous ? "update" : "create", path: relative, revision, previousRevision: previous });
    }
    for (const [relative, previousRevision] of current) {
      if (!restored.has(relative)) events.push({ kind: "delete", path: relative, revision: null, previousRevision });
    }
    const result = { undone: true as const };
    await commitVaultTree(root, head, randomUUID(), events, undefined, checkpointId, {
      receipt: binding && (() => makeVaultReceipt(binding, { httpStatus: 200, body: result })),
    });
    return result;
  });
}

export async function deleteMemoryDocument(ownerId: string, requestedPath: string, expectedHash: string) {
  const safePath = memoryVaultPathSchema.parse(requestedPath);
  await applyOneMemoryChange(ownerId, { kind: "delete", path: safePath, expectedRevision: expectedHash });
  return { deleted: true, path: safePath };
}

export async function restoreMemoryDocumentRevision(ownerId: string, input: {
  path: string;
  revisionId: string;
  expectedHash?: string;
}) {
  return withMemoryVaultOwner(ownerId, async () => {
    const revision = await readMemoryDocumentRevision(ownerId, input.path, input.revisionId);
    await applyOneMemoryChange(ownerId, {
      kind: "write", path: revision.path, expectedRevision: input.expectedHash ?? null, content: revision.content,
    }, "restore");
    return readMemoryDocument(ownerId, revision.path);
  });
}

export async function searchMemoryDocuments(ownerId: string, query: string, limit = 20, allowsPath?: (path: string) => boolean) {
  const needle = query.trim().toLowerCase();
  if (!needle) return [];
  const inventory = await listMemoryDocuments(ownerId);
  const matches: Array<{ path: string; excerpt: string; updatedAt: number }> = [];
  for (const summary of inventory) {
    if (allowsPath && !allowsPath(summary.path)) continue;
    const document = await readMemoryDocument(ownerId, summary.path);
    const content = document.content.toLowerCase();
    const index = content.indexOf(needle);
    if (index < 0 && !summary.path.toLowerCase().includes(needle)) continue;
    const start = Math.max(0, index < 0 ? 0 : index - 120);
    matches.push({ path: summary.path, excerpt: document.content.slice(start, start + 360), updatedAt: summary.updatedAt });
    if (matches.length >= limit) break;
  }
  return matches;
}

export async function loadMemoryVaultContext(ownerId: string, workspaceKey: string, { scopeServer = false, maxPreloadedBytes = MAX_PRELOADED_BYTES } = {}): Promise<MemoryVaultContext> {
  const contextKey = scopeServer ? canonicalMemoryServerWorkspaceKey(workspaceKey) : workspaceKey;
  const config = await readMemoryVaultConfig(ownerId, contextKey);
  const all = await listMemoryDocuments(ownerId);
  const inventory = scopeServer ? all.filter(({ path }) => path.startsWith("shared/") || pathBelongsToMemoryServer(path, workspaceKey)) : all;
  const inventoryPaths = new Set(inventory.map((item) => item.path));
  const allowed = config.selectedPaths.filter((filePath) =>
    inventoryPaths.has(filePath) &&
    ((!scopeServer && filePath.startsWith("handoffs/"))
      || (scopeServer ? pathBelongsToMemoryServer(filePath, workspaceKey) : pathBelongsToWorkspace(filePath, workspaceKey))
      || (config.includeShared && filePath.startsWith("shared/"))),
  );
  const loaded: MemoryVaultDocument[] = [];
  let bytes = 0;
  let truncated = false;
  for (const filePath of allowed) {
    const document = await readMemoryDocument(ownerId, filePath);
    if (bytes + document.size > Math.min(MAX_PRELOADED_BYTES, maxPreloadedBytes)) {
      truncated = true;
      continue;
    }
    loaded.push(document);
    bytes += document.size;
  }
  return { workspaceKey, defaultWriteFolder: effectiveMemoryWriteFolder(contextKey, config, scopeServer), inventory, loaded, truncated };
}

export function formatMemoryVaultContext(
  context: MemoryVaultContext,
  options: { canInspect?: boolean; publicPath?: (path: string) => string } = {},
) {
  const displayPath = options.publicPath ?? ((path: string) => path);
  const belongsToWorkspace = options.publicPath ? pathBelongsToMemoryServer : pathBelongsToWorkspace;
  const inventory = {
    shared: context.inventory.filter((item) => item.path.startsWith("shared/")).length,
    currentWorkspace: context.inventory.filter((item) => belongsToWorkspace(item.path, context.workspaceKey)).length,
    handoffs: context.inventory.filter((item) => item.path.startsWith("handoffs/")).length,
    otherWorkspaces: context.inventory.filter((item) => item.path.startsWith("workspaces/") && !belongsToWorkspace(item.path, context.workspaceKey)).length,
  };
  const loaded = context.loaded.length
    ? context.loaded.map((document) => `\n--- ${displayPath(document.path)} ---\n${document.content}`).join("\n")
    : "\nNo memory files are pinned for this workspace.";
  const inspectionGuidance = options.canInspect === false
    ? "File names and contents from unrelated workspaces are not injected into this isolated runtime."
    : options.publicPath
      ? "Use inspectMemoryVault for Shared and this chat server's notes."
      : "File names from unrelated workspaces are not injected automatically; use inspectMemoryVault only when the user or task calls for cross-workspace context.";
  const truncationGuidance = context.truncated
    ? options.canInspect === false
      ? "\nSome pinned files exceeded the preload budget and are not available in this request."
      : "\nSome pinned files exceeded the preload budget. Use inspectMemoryVault to read them deliberately."
    : "";
  const workspace = options.publicPath ? displayPath(`workspaces/${context.workspaceKey}`) : context.workspaceKey;
  const citationExamples = options.publicPath ? "[Memory: shared/path.md] or [Memory: workspaces/<id>/path.md]"
    : "[Memory: shared/path.md], [Memory: handoffs/path.md], or [Memory: workspaces/<workspace-key>/path.md]";
  return `MEMORY VAULT (portable per-user files)\nCurrent workspace key: ${workspace}\nDefault write folder: ${displayPath(context.defaultWriteFolder)}. Use this folder unless the user explicitly names a different Memory Vault destination.\nInventory counts: ${inventory.shared} shared, ${inventory.currentWorkspace} current workspace, ${inventory.handoffs} handoffs, ${inventory.otherWorkspaces} other workspace. ${inspectionGuidance}\nWhen a Memory Vault note materially informs your answer, cite its exact path as ${citationExamples}. Never cite a memory you did not read.\nPinned context:${loaded}${truncationGuidance}`;
}

export async function verifyMemoryWorkspaceInventory(ownerId: string, keys: string[], inventory: MemoryVaultFileSummary[]) {
  const captured = new Set(inventory.map(({ path }) => path));
  const root = ownerRoot(ownerId);
  async function inspect(relative: string) {
    const target = await safeVaultTarget(root, relative);
    let entries;
    try {
      if (!(await lstat(target)).isDirectory()) throw new Error("Workspace contains an unsafe folder.");
      entries = await readdir(target, { withFileTypes: true });
    }
    catch (error) { if ((error as NodeJS.ErrnoException).code === "ENOENT") return; throw error; }
    for (const entry of entries) {
      const child = `${relative}/${entry.name}`;
      if (entry.isDirectory()) await inspect(child);
      else if (!entry.isFile() || !captured.has(child)) throw new Error("Workspace contains data that cannot be safely exported or deleted.");
    }
  }
  for (const key of keys) await inspect(`workspaces/${memoryWorkspaceKeySchema.parse(key)}`);
}

function workspacePurgeReceiptPath(receipt: string) {
  if (!/^[a-f0-9]{64}$/.test(receipt)) throw new Error("Invalid Memory Vault purge receipt.");
  return `.fusion/workspace-purges/${receipt}`;
}

export function hasMemoryWorkspacePurgeReceipt(ownerId: string, receipt: string) {
  return withMemoryVaultOwner(ownerId, async () =>
    await readVaultFile(await safeVaultTarget(ownerRoot(ownerId), workspacePurgeReceiptPath(receipt))) === receipt,
  );
}

export async function purgeMemoryWorkspaces(ownerId: string, keys: string[], confirmation?: { receipt: string; expectedState: string }) {
  return withMemoryVaultOwner(ownerId, async () => {
    const { scrubMemoryWorkspaceTree } = await import("@/lib/memory-vault-workspace-purge");
    const parsedKeys = [...new Set(keys.map((key) => memoryWorkspaceKeySchema.parse(key)))];
    if (!parsedKeys.length || parsedKeys.length > MAX_DIRECTORIES) throw new Error("Archived workspace deletion exceeds the key limit.");
    const root = ownerRoot(ownerId);
    const initialToken = await vaultTreeHash(root);
    if (confirmation && initialToken !== confirmation.expectedState) throw new MemoryVaultConflictError("Memory Vault changed after review.");
    const inventory = await listMemoryDocuments(ownerId);
    await verifyMemoryWorkspaceInventory(ownerId, parsedKeys, inventory);
    const selected = new Set(parsedKeys);
    const events: VaultEvent[] = inventory.filter(({ path }) => selected.has(/^workspaces\/([^/]+)\//.exec(path)?.[1] ?? ""))
      .map(({ path, hash }) => ({ kind: "delete", path, revision: null, previousRevision: hash }));
    const staged = randomUUID();
    const stageRoot = vaultStage(root, staged);
    let publishing = false;
    try {
      await cp(root, stageRoot, { recursive: true, errorOnExist: true, force: false });
      await scrubMemoryWorkspaceTree(stageRoot, parsedKeys);
      // Commit the receipt with the purge and include it in future review state.
      if (confirmation) await atomicWrite(await safeVaultTarget(stageRoot, workspacePurgeReceiptPath(confirmation.receipt), true), confirmation.receipt);
      if (await vaultTreeHash(root) !== initialToken) throw new MemoryVaultConflictError("Memory Vault changed during deletion.");
      await syncVaultTree(stageRoot);
      await validateVaultPurgeCopies(root, parsedKeys);
      const head = await initMemoryFeed(ownerId);
      publishing = true;
      await commitVaultTree(root, head, staged, events, undefined, undefined, { purge: parsedKeys });
    } catch (error) {
      if (!publishing) await rm(stageRoot, { recursive: true, force: true });
      throw error;
    }
  });
}
