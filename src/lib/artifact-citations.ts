import "server-only";

import {
  createHash,
  randomBytes,
  randomUUID,
} from "node:crypto";
import { mkdir, readFile, readdir, rename, unlink, writeFile } from "node:fs/promises";
import path from "node:path";
import { z } from "zod";
import { decryptWithKeyring, encryptWithKeyring, EncryptionKeyringConfigurationError } from "@/lib/encryption-keyring";

const MAX_CITATION_SOURCES = 64;
const MAX_SOURCE_CONTENT_BYTES = 80_000;
const MAX_RECORD_CONTENT_BYTES = 1_000_000;
const MAX_RECORD_STORAGE_BYTES = 1_250_000;
const DEFAULT_OWNER_MAX_RECORDS = 500;
const DEFAULT_OWNER_MAX_BYTES = 64 * 1024 * 1024;
const MAX_MIGRATION_RECORDS = 10_000;
const RETENTION_DAYS = [7, 30, 90] as const;

const citationIdSchema = z.string().regex(/^cite_[A-Za-z0-9_-]{16,48}$/);
const citationSourceIdSchema = z.string().regex(/^(?:file|terminal|web|artifact)_[A-Za-z0-9_-]{8,48}$/);
const citationReferenceSchema = z.string().regex(/^cite_[A-Za-z0-9_-]{16,48}\/(?:file|terminal|web|artifact)_[A-Za-z0-9_-]{8,48}$/);
const safeRelativePathSchema = z.string().trim().min(1).max(240).refine((value) => {
  const normalized = value.replaceAll("\\", "/").replace(/^\.\//, "");
  return normalized === value && !value.startsWith("/") && !value.split("/").some((segment) => !segment || segment === "." || segment === "..");
}, "Citation paths must stay inside the workspace.");
const safeLabelSchema = z.string().trim().min(1).max(280).refine((value) => !/[\0\r\n]/.test(value), "Citation labels must be one line.");

const baseSourceSchema = z.object({
  id: citationSourceIdSchema,
  label: safeLabelSchema,
  createdAt: z.string().datetime(),
});

const fileSourceSchema = baseSourceSchema.extend({
  kind: z.literal("file"),
  path: safeRelativePathSchema,
  language: z.string().trim().min(1).max(40),
  content: z.string().max(MAX_SOURCE_CONTENT_BYTES),
  lineCount: z.number().int().nonnegative(),
  bytes: z.number().int().nonnegative(),
  truncated: z.boolean(),
});

const terminalSourceSchema = baseSourceSchema.extend({
  kind: z.literal("terminal"),
  command: z.string().trim().min(1).max(2_000),
  cwd: z.string().trim().min(1).max(240),
  exitCode: z.number().int(),
  stdout: z.string().max(MAX_SOURCE_CONTENT_BYTES),
  stderr: z.string().max(MAX_SOURCE_CONTENT_BYTES),
  truncated: z.boolean(),
});

const webSourceSchema = baseSourceSchema.extend({
  kind: z.literal("web"),
  url: z.string().url().max(2_048),
});

const artifactSourceSchema = baseSourceSchema.extend({
  kind: z.literal("artifact"),
  name: safeLabelSchema,
  mediaType: z.string().trim().min(1).max(160),
  bytes: z.number().int().nonnegative().max(1_250_000),
  artifactKind: z.enum(["text", "image"]),
});

const citationSourceSchema = z.discriminatedUnion("kind", [
  fileSourceSchema,
  terminalSourceSchema,
  webSourceSchema,
  artifactSourceSchema,
]);

const citationRecordSchema = z.object({
  version: z.literal(1),
  id: citationIdSchema,
  ownerId: z.string().min(1).max(200),
  threadId: z.string().min(1).max(160),
  workspaceKey: z.string().min(1).max(120),
  createdAt: z.string().datetime(),
  updatedAt: z.string().datetime(),
  sources: z.array(citationSourceSchema).max(MAX_CITATION_SOURCES),
});

const retentionDaysSchema = z.union([
  z.literal(RETENTION_DAYS[0]),
  z.literal(RETENTION_DAYS[1]),
  z.literal(RETENTION_DAYS[2]),
]);

const citationCatalogEntrySchema = z.object({
  id: citationIdSchema,
  threadId: z.string().min(1).max(160),
  workspaceKey: z.string().min(1).max(120),
  createdAt: z.string().datetime(),
  updatedAt: z.string().datetime(),
  sourceCount: z.number().int().nonnegative().max(MAX_CITATION_SOURCES),
  contentBytes: z.number().int().nonnegative().max(MAX_RECORD_STORAGE_BYTES),
});

const citationOwnerCatalogSchema = z.object({
  version: z.literal(1),
  ownerId: z.string().min(1).max(200),
  retentionDays: retentionDaysSchema,
  migrationComplete: z.boolean(),
  entries: z.array(citationCatalogEntrySchema).max(MAX_MIGRATION_RECORDS),
});

export type CitationKind = "file" | "symbol" | "terminal" | "web" | "artifact";
export type ArtifactCitationRecord = z.infer<typeof citationRecordSchema>;
export type ArtifactCitationSource = z.infer<typeof citationSourceSchema>;
export type ArtifactCitationReference = {
  reference: string;
  kind: "file" | "terminal" | "web" | "artifact";
  label: string;
};
export type CitationRetentionDays = z.infer<typeof retentionDaysSchema>;
export type CitationStorageStatus = {
  retentionDays: CitationRetentionDays;
  allowedRetentionDays: readonly CitationRetentionDays[];
  recordCount: number;
  sourceCount: number;
  usedBytes: number;
  maxRecords: number;
  maxBytes: number;
  oldestAt: string | null;
  newestAt: string | null;
};

export class ArtifactCitationError extends Error {
  readonly status: number;

  constructor(message: string, status = 400) {
    super(message);
    this.status = status;
  }
}

function rootPath() {
  return path.resolve(
    /* turbopackIgnore: true */
    process.env.FUSION_CITATION_DATA_ROOT ?? (
      process.env.NODE_ENV === "production"
        ? "/data/citation-evidence"
        : path.join(process.cwd(), ".fusion-data/citation-evidence")
    ),
  );
}

function recordPath(id: string) {
  const safeId = citationIdSchema.parse(id);
  const digest = createHash("sha256").update(safeId).digest("hex");
  return path.join(rootPath(), "records", `${digest}.json`);
}

function ownerCatalogPath(ownerId: string) {
  const digest = createHash("sha256").update(ownerId).digest("hex");
  return path.join(rootPath(), "owners", `${digest}.json`);
}

function boundedIntegerEnvironment(name: string, fallback: number, minimum: number, maximum: number) {
  const parsed = Number.parseInt(process.env[name] ?? "", 10);
  return Number.isFinite(parsed) ? Math.min(maximum, Math.max(minimum, parsed)) : fallback;
}

function ownerLimits() {
  return {
    maxRecords: boundedIntegerEnvironment("FUSION_CITATION_MAX_RECORDS_PER_OWNER", DEFAULT_OWNER_MAX_RECORDS, 25, 2_000),
    maxBytes: boundedIntegerEnvironment("FUSION_CITATION_MAX_BYTES_PER_OWNER", DEFAULT_OWNER_MAX_BYTES, 8 * 1024 * 1024, 512 * 1024 * 1024),
  };
}

function encrypt(value: unknown) {
  try { return encryptWithKeyring("artifact-citations", value); }
  catch (error) {
    if (error instanceof EncryptionKeyringConfigurationError) throw new ArtifactCitationError(error.message, 503);
    throw error;
  }
}
function decrypt(value: unknown) {
  try { return decryptWithKeyring("artifact-citations", value).plaintext; }
  catch (error) {
    if (error instanceof EncryptionKeyringConfigurationError) throw new ArtifactCitationError(error.message, 503);
    throw error;
  }
}

async function atomicEncryptedWrite(target: string, value: unknown) {
  await mkdir(path.dirname(target), { recursive: true, mode: 0o700 });
  const temporary = `${target}.${randomUUID()}.tmp`;
  await writeFile(temporary, JSON.stringify(encrypt(value)), { encoding: "utf8", mode: 0o600 });
  await rename(temporary, target);
}

async function readRecord(id: string) {
  try {
    const raw = JSON.parse(await readFile(recordPath(id), "utf8")) as unknown;
    return citationRecordSchema.parse(JSON.parse(decrypt(raw)));
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") {
      throw new ArtifactCitationError("Citation evidence is unavailable.", 404);
    }
    throw error;
  }
}

function catalogEntry(record: ArtifactCitationRecord) {
  return citationCatalogEntrySchema.parse({
    id: record.id,
    threadId: record.threadId,
    workspaceKey: record.workspaceKey,
    createdAt: record.createdAt,
    updatedAt: record.updatedAt,
    sourceCount: record.sources.length,
    contentBytes: Buffer.byteLength(JSON.stringify(record), "utf8"),
  });
}

async function readOwnerCatalog(ownerId: string) {
  try {
    const raw = JSON.parse(await readFile(ownerCatalogPath(ownerId), "utf8")) as unknown;
    const catalog = citationOwnerCatalogSchema.parse(JSON.parse(decrypt(raw)));
    if (catalog.ownerId !== ownerId) throw new ArtifactCitationError("Citation storage is unavailable.", 503);
    return catalog;
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") {
      return citationOwnerCatalogSchema.parse({
        version: 1,
        ownerId,
        retentionDays: 30,
        migrationComplete: false,
        entries: [],
      });
    }
    throw error;
  }
}

export async function readRecordedChatWorkspaces(ownerId: string) {
  const evidence = new Map<string, string | null>();
  for (const { threadId, workspaceKey } of (await readOwnerCatalog(ownerId)).entries) {
    if (!evidence.has(threadId)) evidence.set(threadId, workspaceKey);
    else if (evidence.get(threadId) !== workspaceKey) evidence.set(threadId, null);
  }
  return evidence;
}

async function migrateOwnerCatalog(catalog: z.infer<typeof citationOwnerCatalogSchema>) {
  if (catalog.migrationComplete) return catalog;
  let names: string[] = [];
  try {
    names = (await readdir(path.join(rootPath(), "records"))).filter((name) => name.endsWith(".json")).slice(0, MAX_MIGRATION_RECORDS);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
  }
  const entries = new Map(catalog.entries.map((entry) => [entry.id, entry]));
  for (const name of names) {
    try {
      const raw = JSON.parse(await readFile(path.join(rootPath(), "records", name), "utf8")) as unknown;
      const record = citationRecordSchema.parse(JSON.parse(decrypt(raw)));
      if (record.ownerId === catalog.ownerId) entries.set(record.id, catalogEntry(record));
    } catch {
      // A damaged or foreign record cannot become part of this owner's catalog.
    }
  }
  return citationOwnerCatalogSchema.parse({ ...catalog, migrationComplete: true, entries: [...entries.values()] });
}

const ownerLocks = new Map<string, Promise<void>>();

async function withOwnerLock<T>(ownerId: string, operation: () => Promise<T>) {
  const previous = ownerLocks.get(ownerId) ?? Promise.resolve();
  let release = () => {};
  const current = new Promise<void>((resolve) => { release = resolve; });
  const queued = previous.then(() => current);
  ownerLocks.set(ownerId, queued);
  await previous;
  try {
    return await operation();
  } finally {
    release();
    if (ownerLocks.get(ownerId) === queued) ownerLocks.delete(ownerId);
  }
}

function expirationTime(retentionDays: CitationRetentionDays) {
  return Date.now() - retentionDays * 24 * 60 * 60 * 1_000;
}

async function removeRecord(id: string) {
  try {
    await unlink(recordPath(id));
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
  }
}

async function pruneCatalog(catalog: z.infer<typeof citationOwnerCatalogSchema>, expiredOnly = false) {
  const limits = ownerLimits();
  const expiredBefore = expirationTime(catalog.retentionDays);
  const oldestFirst = [...catalog.entries].sort((a, b) => Date.parse(a.updatedAt) - Date.parse(b.updatedAt));
  const retained = oldestFirst.filter((entry) => Date.parse(entry.updatedAt) >= expiredBefore);
  const removed = oldestFirst.filter((entry) => Date.parse(entry.updatedAt) < expiredBefore);
  if (!expiredOnly) {
    let bytes = retained.reduce((total, entry) => total + entry.contentBytes, 0);
    while (retained.length > limits.maxRecords || bytes > limits.maxBytes) {
      const entry = retained.shift();
      if (!entry) break;
      bytes -= entry.contentBytes;
      removed.push(entry);
    }
  }
  await Promise.all(removed.map((entry) => removeRecord(entry.id)));
  return {
    catalog: citationOwnerCatalogSchema.parse({ ...catalog, entries: retained }),
    removedRecords: removed.length,
    removedBytes: removed.reduce((total, entry) => total + entry.contentBytes, 0),
  };
}

async function loadPreparedCatalog(ownerId: string) {
  const migrated = await migrateOwnerCatalog(await readOwnerCatalog(ownerId));
  const pruned = await pruneCatalog(migrated);
  await atomicEncryptedWrite(ownerCatalogPath(ownerId), pruned.catalog);
  return pruned.catalog;
}

function randomId(prefix: "cite" | "file" | "terminal" | "web" | "artifact") {
  return `${prefix}_${randomBytes(18).toString("base64url")}`;
}

function boundedText(value: string, limit = MAX_SOURCE_CONTENT_BYTES) {
  const bytes = Buffer.byteLength(value, "utf8");
  if (bytes <= limit) return { content: value, truncated: false };
  const clipped = Buffer.from(value, "utf8").subarray(0, limit).toString("utf8");
  return { content: clipped, truncated: true };
}

function lineCount(content: string) {
  return content === "" ? 0 : content.split("\n").length;
}

function recordContentBytes(record: ArtifactCitationRecord) {
  return record.sources.reduce((total, source) => total + (
    source.kind === "file"
      ? Buffer.byteLength(source.content, "utf8")
      : source.kind === "terminal"
        ? Buffer.byteLength(source.stdout, "utf8") + Buffer.byteLength(source.stderr, "utf8")
        : 0
  ), 0);
}

function toToolReference(recordId: string, source: ArtifactCitationSource): ArtifactCitationReference {
  return {
    reference: `${citationIdSchema.parse(recordId)}/${source.id}`,
    kind: source.kind,
    label: source.label,
  };
}

function initialSources(input: {
    attachments?: readonly { name: string; mediaType: string; kind: "text" | "image"; bytes: Uint8Array }[];
    urls?: readonly string[];
}) {
  const createdAt = new Date().toISOString();
  const attachments = (input.attachments ?? []).slice(0, 12).map((attachment) => artifactSourceSchema.parse({
    id: randomId("artifact"),
    kind: "artifact",
    label: attachment.name,
    name: attachment.name,
    mediaType: attachment.mediaType,
    bytes: attachment.bytes.byteLength,
    artifactKind: attachment.kind,
    createdAt,
  }));
  const urls = [...new Set((input.urls ?? []).slice(0, 12))].map((url) => {
    const parsed = new URL(url);
    return webSourceSchema.parse({
      id: randomId("web"),
      kind: "web",
      label: parsed.hostname || parsed.href,
      url: parsed.href,
      createdAt,
    });
  });
  return [...attachments, ...urls];
}

export async function createArtifactCitationEvidence(input: {
  ownerId: string;
  threadId: string;
  workspaceKey: string;
  attachments?: readonly { name: string; mediaType: string; kind: "text" | "image"; bytes: Uint8Array }[];
  urls?: readonly string[];
}) {
  const id = citationIdSchema.parse(randomId("cite"));
  const now = new Date().toISOString();
  const record = citationRecordSchema.parse({
    version: 1,
    id,
    ownerId: input.ownerId,
    threadId: input.threadId,
    workspaceKey: input.workspaceKey,
    createdAt: now,
    updatedAt: now,
    sources: initialSources(input),
  });
  await withOwnerLock(input.ownerId, async () => {
    const catalog = await loadPreparedCatalog(input.ownerId);
    await atomicEncryptedWrite(recordPath(record.id), record);
    const pruned = await pruneCatalog(citationOwnerCatalogSchema.parse({
      ...catalog,
      entries: [...catalog.entries.filter((entry) => entry.id !== record.id), catalogEntry(record)],
    }));
    await atomicEncryptedWrite(ownerCatalogPath(input.ownerId), pruned.catalog);
  });
  return {
    id: record.id,
    initialSources: record.sources.map((source) => toToolReference(record.id, source)),
  };
}

async function appendSource(ownerId: string, evidenceId: string, source: ArtifactCitationSource) {
  return withOwnerLock(ownerId, async () => {
    const catalog = await loadPreparedCatalog(ownerId);
    const record = await readRecord(evidenceId);
    if (record.ownerId !== ownerId || record.id !== evidenceId) {
      throw new ArtifactCitationError("Citation evidence is unavailable.", 404);
    }
    if (record.sources.length >= MAX_CITATION_SOURCES) {
      throw new ArtifactCitationError("Fusion reached the source-citation limit for this reply.", 413);
    }
    const next = citationRecordSchema.parse({
      ...record,
      updatedAt: new Date().toISOString(),
      sources: [...record.sources, source],
    });
    if (recordContentBytes(next) > MAX_RECORD_CONTENT_BYTES) {
      throw new ArtifactCitationError("Fusion reached the bounded source-evidence budget for this reply.", 413);
    }
    await atomicEncryptedWrite(recordPath(record.id), next);
    const pruned = await pruneCatalog(citationOwnerCatalogSchema.parse({
      ...catalog,
      entries: [...catalog.entries.filter((entry) => entry.id !== next.id), catalogEntry(next)],
    }));
    await atomicEncryptedWrite(ownerCatalogPath(ownerId), pruned.catalog);
    return toToolReference(next.id, next.sources.at(-1)!);
  });
}

export async function recordEditorCitationSources(input: {
  ownerId?: string;
  evidenceId?: string;
  files: readonly { path: string; language: string; content: string }[];
}) {
  if (!input.ownerId || !input.evidenceId) return [] as ArtifactCitationReference[];
  const sources: ArtifactCitationReference[] = [];
  for (const file of input.files.slice(0, 20)) {
    const pathValue = safeRelativePathSchema.parse(file.path);
    const bounded = boundedText(file.content);
    const source = fileSourceSchema.parse({
      id: randomId("file"),
      kind: "file",
      label: pathValue,
      path: pathValue,
      language: file.language,
      content: bounded.content,
      lineCount: lineCount(file.content),
      bytes: Buffer.byteLength(file.content, "utf8"),
      truncated: bounded.truncated,
      createdAt: new Date().toISOString(),
    });
    sources.push(await appendSource(input.ownerId, input.evidenceId, source));
  }
  return sources;
}

export async function recordTerminalCitationSource(input: {
  ownerId?: string;
  evidenceId?: string;
  command: string;
  cwd: string;
  exitCode: number;
  stdout: string;
  stderr: string;
}) {
  if (!input.ownerId || !input.evidenceId) return null;
  const stdout = boundedText(input.stdout);
  const stderr = boundedText(input.stderr);
  return appendSource(input.ownerId, input.evidenceId, terminalSourceSchema.parse({
    id: randomId("terminal"),
    kind: "terminal",
    label: input.command,
    command: input.command,
    cwd: input.cwd,
    exitCode: input.exitCode,
    stdout: stdout.content,
    stderr: stderr.content,
    truncated: stdout.truncated || stderr.truncated,
    createdAt: new Date().toISOString(),
  }));
}

export function extractUserSuppliedUrls(value: string) {
  const urls = new Set<string>();
  for (const match of value.matchAll(/https?:\/\/[^\s<>()\[\]{}"']+/gi)) {
    const candidate = match[0].replace(/[.,;:!?]+$/, "");
    try {
      const parsed = new URL(candidate);
      if (parsed.protocol === "http:" || parsed.protocol === "https:") urls.add(parsed.href);
    } catch {
      // A URL-like token is not evidence until it can be parsed safely.
    }
    if (urls.size >= 12) break;
  }
  return [...urls];
}

export function formatCitationGuidance(evidence: Awaited<ReturnType<typeof createArtifactCitationEvidence>>) {
  if (evidence.initialSources.length === 0) return "";
  const tokens = evidence.initialSources.map((source) => {
    const kind = source.kind === "web" ? "Web" : "Artifact";
    return `- [${kind}: ${source.reference}|${source.label}]`;
  }).join("\n");
  return `User-supplied citeable sources for this reply (these are metadata only; never claim you fetched a URL):\n${tokens}`;
}

function storageStatus(catalog: z.infer<typeof citationOwnerCatalogSchema>): CitationStorageStatus {
  const limits = ownerLimits();
  const entries = [...catalog.entries].sort((a, b) => Date.parse(a.updatedAt) - Date.parse(b.updatedAt));
  return {
    retentionDays: catalog.retentionDays,
    allowedRetentionDays: RETENTION_DAYS,
    recordCount: entries.length,
    sourceCount: entries.reduce((total, entry) => total + entry.sourceCount, 0),
    usedBytes: entries.reduce((total, entry) => total + entry.contentBytes, 0),
    maxRecords: limits.maxRecords,
    maxBytes: limits.maxBytes,
    oldestAt: entries.at(0)?.updatedAt ?? null,
    newestAt: entries.at(-1)?.updatedAt ?? null,
  };
}

export async function getCitationStorageStatus(ownerId: string) {
  return withOwnerLock(ownerId, async () => storageStatus(await loadPreparedCatalog(ownerId)));
}

export async function setCitationRetention(ownerId: string, retentionDays: CitationRetentionDays) {
  const safeRetention = retentionDaysSchema.parse(retentionDays);
  return withOwnerLock(ownerId, async () => {
    const catalog = await migrateOwnerCatalog(await readOwnerCatalog(ownerId));
    const pruned = await pruneCatalog(citationOwnerCatalogSchema.parse({ ...catalog, retentionDays: safeRetention }));
    await atomicEncryptedWrite(ownerCatalogPath(ownerId), pruned.catalog);
    return { storage: storageStatus(pruned.catalog), removedRecords: pruned.removedRecords, removedBytes: pruned.removedBytes };
  });
}

export async function cleanupCitationStorage(ownerId: string, scope: "expired" | "all") {
  return withOwnerLock(ownerId, async () => {
    const catalog = await migrateOwnerCatalog(await readOwnerCatalog(ownerId));
    if (scope === "all") {
      await Promise.all(catalog.entries.map((entry) => removeRecord(entry.id)));
      const empty = citationOwnerCatalogSchema.parse({ ...catalog, entries: [] });
      await atomicEncryptedWrite(ownerCatalogPath(ownerId), empty);
      return {
        storage: storageStatus(empty),
        removedRecords: catalog.entries.length,
        removedBytes: catalog.entries.reduce((total, entry) => total + entry.contentBytes, 0),
      };
    }
    const pruned = await pruneCatalog(catalog, true);
    await atomicEncryptedWrite(ownerCatalogPath(ownerId), pruned.catalog);
    return { storage: storageStatus(pruned.catalog), removedRecords: pruned.removedRecords, removedBytes: pruned.removedBytes };
  });
}

function parseReference(value: string) {
  const reference = citationReferenceSchema.parse(value);
  const [evidenceId, sourceId] = reference.split("/");
  return { evidenceId: citationIdSchema.parse(evidenceId), sourceId: citationSourceIdSchema.parse(sourceId) };
}

function targetForFile(kind: CitationKind, source: z.infer<typeof fileSourceSchema>, target: string) {
  const match = /^([^#]+)(?:#(.+))?$/.exec(target);
  const targetPath = match?.[1] ?? "";
  if (safeRelativePathSchema.safeParse(targetPath).success === false || targetPath !== source.path) {
    throw new ArtifactCitationError("Citation evidence is unavailable.", 404);
  }
  const location = match?.[2]?.trim() ?? "";
  if (kind === "symbol" && !/^[A-Za-z_$][\w$]*$/.test(location)) {
    throw new ArtifactCitationError("Citation evidence is unavailable.", 404);
  }
  if (kind === "file" && location && !/^L\d+(?:-L?\d+)?$/.test(location)) {
    throw new ArtifactCitationError("Citation evidence is unavailable.", 404);
  }
  const lineMatch = /^L(\d+)(?:-L?(\d+))?$/.exec(location);
  const symbolLine = kind === "symbol" && location
    ? source.content.split("\n").findIndex((line) => new RegExp(`\\b(?:function|class|interface|type|const|let|var)\\s+${location.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}\\b`).test(line)) + 1
    : 0;
  return {
    kind,
    label: kind === "symbol" && location ? `${source.path}#${location}` : source.path,
    path: source.path,
    language: source.language,
    content: source.content,
    lineStart: lineMatch ? Number(lineMatch[1]) : symbolLine || 1,
    lineEnd: lineMatch?.[2] ? Number(lineMatch[2]) : lineMatch ? Number(lineMatch[1]) : symbolLine || undefined,
    lineCount: source.lineCount,
    bytes: source.bytes,
    truncated: source.truncated,
  };
}

export async function readArtifactCitation(input: {
  ownerId: string;
  reference: string;
  kind: CitationKind;
  target: string;
}) {
  const { evidenceId, sourceId } = parseReference(input.reference);
  const record = await readRecord(evidenceId);
  if (record.ownerId !== input.ownerId || record.id !== evidenceId) {
    throw new ArtifactCitationError("Citation evidence is unavailable.", 404);
  }
  const source = record.sources.find((entry) => entry.id === sourceId);
  if (!source) throw new ArtifactCitationError("Citation evidence is unavailable.", 404);
  if ((input.kind === "file" || input.kind === "symbol") && source.kind === "file") {
    return targetForFile(input.kind, source, input.target);
  }
  if (input.kind === "terminal" && source.kind === "terminal") {
    return {
      kind: input.kind,
      label: source.label,
      command: source.command,
      cwd: source.cwd,
      exitCode: source.exitCode,
      stdout: source.stdout,
      stderr: source.stderr,
      truncated: source.truncated,
    };
  }
  if (input.kind === "web" && source.kind === "web") {
    return { kind: input.kind, label: source.label, url: source.url };
  }
  if (input.kind === "artifact" && source.kind === "artifact") {
    return {
      kind: input.kind,
      label: source.label,
      name: source.name,
      mediaType: source.mediaType,
      bytes: source.bytes,
      artifactKind: source.artifactKind,
    };
  }
  throw new ArtifactCitationError("Citation evidence is unavailable.", 404);
}
