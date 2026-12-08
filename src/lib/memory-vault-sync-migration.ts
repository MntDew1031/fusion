import "server-only";

import { createHash } from "node:crypto";
import { z } from "zod";
import { prepareMemoryVaultArchiveImport } from "@/lib/memory-vault-archive-import";
import { memoryArchiveWorkspaceMappingSchema } from "@/lib/memory-vault-archive-import-types";
import { MAX_MEMORY_IMPORT_FILE_BYTES } from "@/lib/memory-vault-import-types";
import { MAX_MEMORY_EXPORT_BYTES, MAX_MEMORY_EXPORT_REVISIONS } from "@/lib/memory-vault-portability";
import {
  applyPortableMemoryVaultImport,
  listMemoryDirectories,
  listMemoryDocuments,
  memoryVaultStateToken,
  MemoryVaultConflictError,
  readMemoryVaultAuthority,
  readMemoryDocument,
  undoPortableMemoryVaultImport,
  withMemoryVaultOwner,
} from "@/lib/memory-vault";
import { makeVaultReceipt, vaultOperationIdSchema, type VaultOperationBinding } from "@/lib/memory-vault-journal";
import { memoryVaultPathSchema } from "@/lib/memory-vault-types";

const revisionSchema = z.string().regex(/^[a-f0-9]{64}$/);
const migration = z.object({
  archive: z.unknown(),
  workspaceMappings: z.array(memoryArchiveWorkspaceMappingSchema).max(500),
  expectedRevisions: z.array(z.object({ path: memoryVaultPathSchema, revision: revisionSchema }).strict()).max(500).default([]),
  importWorkspaceConfigs: z.boolean().default(false),
  importHistory: z.boolean().default(false),
});
const previewSchema = migration.extend({ action: z.literal("previewMigration") }).strict();
const applySchema = migration.extend({
  action: z.literal("applyMigration"),
  planId: revisionSchema,
  selectedPaths: z.array(memoryVaultPathSchema).max(500),
  operationId: vaultOperationIdSchema.optional(),
}).strict();
const undoSchema = z.object({ action: z.literal("undoMigration"), checkpointId: z.string().uuid(), operationId: vaultOperationIdSchema.optional() }).strict();

export const vaultSyncMigrationRequestSchema = z.discriminatedUnion("action", [previewSchema, applySchema, undoSchema]);
export class VaultMigrationRequestError extends Error {}

type Migration = z.infer<typeof migration>;
type MigrationItem = {
  sourcePath: string;
  targetPath: string;
  status: "create" | "update" | "conflict" | "unchanged";
  expectedRevision: string | null;
  currentRevision: string | null;
  incomingRevision: string;
  currentContent?: string;
};

function folded(value: string) {
  return value.normalize("NFC").toLocaleLowerCase("en-US");
}

function isPortablePath(value: string) {
  return value.split("/").every((part) =>
    part !== "." && folded(part) !== ".fusion"
    && Buffer.byteLength(part) <= 255 && Buffer.from(part).toString("utf8") === part
    && !/[\x00-\x1f\x7f:<>|"*?]|[. ]$/.test(part)
    && !/^(?:con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³])(?:\.|$)/i.test(part));
}

function hasPortableAliases(paths: readonly string[]) {
  const prefixes = new Map<string, string>();
  for (const path of paths) {
    let prefix = "";
    for (const part of path.split("/")) {
      prefix = prefix ? `${prefix}/${part}` : part;
      const key = folded(prefix);
      const previous = prefixes.get(key);
      if (previous && previous !== prefix) return true;
      prefixes.set(key, prefix);
    }
  }
  return false;
}

async function migrationPlan(ownerId: string, request: Migration) {
  if (new Set(request.workspaceMappings.map(({ targetWorkspaceKey }) => folded(targetWorkspaceKey))).size !== request.workspaceMappings.length) {
    throw new VaultMigrationRequestError("Each source workspace needs a distinct destination.");
  }
  let prepared;
  try {
    prepared = prepareMemoryVaultArchiveImport(request.archive, request.workspaceMappings);
  } catch {
    throw new VaultMigrationRequestError("The supplied Memory archive or workspace mapping is invalid.");
  }
  const { archive, transformed } = prepared;
  if (archive.stats.bytes > MAX_MEMORY_EXPORT_BYTES || archive.stats.revisions > MAX_MEMORY_EXPORT_REVISIONS) {
    throw new VaultMigrationRequestError("The Memory archive exceeds the portable limits.");
  }
  if ([...archive.documents, ...(archive.history ?? []).flatMap(({ revisions }) => revisions)]
    .some(({ content, size }) => size > MAX_MEMORY_IMPORT_FILE_BYTES || Buffer.from(content).toString("utf8") !== content)) {
    throw new VaultMigrationRequestError("The Memory archive contains an invalid or oversized text note.");
  }
  const targetPaths = new Set(transformed.documents.map(({ path }) => path));
  const expected = new Map(request.expectedRevisions.map(({ path, revision }) => [path, revision]));
  if (expected.size !== request.expectedRevisions.length || [...expected.keys()].some((path) => !targetPaths.has(path))) {
    throw new VaultMigrationRequestError("Expected revisions must name unique mapped archive notes.");
  }
  const settingsPaths = transformed.workspaceConfigs.flatMap(({ config }) =>
    [...config.selectedPaths, ...(config.defaultWriteFolder ? [config.defaultWriteFolder] : [])]);
  const archivePaths = [...targetPaths, ...transformed.directories, ...settingsPaths];
  if (!archivePaths.every(isPortablePath)) {
    throw new VaultMigrationRequestError("The Memory archive contains an unsupported path.");
  }
  if (transformed.directories.some((directory) => targetPaths.has(directory)) || hasPortableAliases(archivePaths)) {
    throw new VaultMigrationRequestError("The archive contains paths that resolve to the same portable path.");
  }
  const inventory = await listMemoryDocuments(ownerId);
  const existingNotes = new Map(inventory.map((note) => [folded(note.path), note]));
  const noteAliases = new Set(inventory.filter((note) => existingNotes.get(folded(note.path)) !== note).map(({ path }) => folded(path)));
  const existingFolders = new Map<string, string>();
  const folderAliases = new Set<string>();
  for (const member of [...await listMemoryDirectories(ownerId), ...inventory.map(({ path }) => path)]) {
    const parts = member.split("/");
    const isNote = existingNotes.has(folded(member));
    for (let depth = 1; depth <= parts.length - Number(isNote); depth += 1) {
      const folder = parts.slice(0, depth).join("/");
      const key = folded(folder);
      const existing = existingFolders.get(key);
      if (existing && existing !== folder) folderAliases.add(key);
      existingFolders.set(key, folder);
    }
  }
  function pathBlocked(target: string, directory = false) {
    const parts = target.split("/");
    for (let depth = 1; depth <= parts.length - Number(!directory); depth += 1) {
      const folder = parts.slice(0, depth).join("/");
      const key = folded(folder);
      const alias = existingFolders.get(key);
      if ((alias && alias !== folder) || folderAliases.has(key) || existingNotes.has(key)) return true;
    }
    return !directory && existingFolders.has(folded(target));
  }
  const directoryConflicts = transformed.directories.filter((directory) => pathBlocked(directory, true));
  const items: MigrationItem[] = [];
  const counts = { create: 0, update: 0, conflict: 0, unchanged: 0 };
  for (const [index, incoming] of transformed.documents.entries()) {
    const current = existingNotes.get(folded(incoming.path));
    const expectedRevision = expected.get(incoming.path) ?? null;
    const currentRevision = current?.hash ?? null;
    const alias = noteAliases.has(folded(incoming.path)) || current && current.path !== incoming.path;
    let status: MigrationItem["status"];
    if (alias || pathBlocked(incoming.path)) status = "conflict";
    else if (currentRevision === incoming.hash) status = "unchanged";
    else if (expectedRevision !== currentRevision) status = "conflict";
    else status = current ? "update" : "create";
    const currentContent = current && (status === "update" || status === "conflict")
      ? (await readMemoryDocument(ownerId, current.path)).content : undefined;
    counts[status] += 1;
    items.push({
      sourcePath: archive.documents[index]!.path, targetPath: incoming.path, status,
      expectedRevision, currentRevision, incomingRevision: incoming.hash,
      ...(currentContent !== undefined && { currentContent }),
    });
  }
  const { sourceOfTruth } = await readMemoryVaultAuthority(ownerId);
  const planId = createHash("sha256").update(JSON.stringify({
    ownerId, vault: await memoryVaultStateToken(ownerId), archive, mappings: request.workspaceMappings,
    revisions: request.expectedRevisions, configs: request.importWorkspaceConfigs, history: request.importHistory,
    ...(sourceOfTruth !== "mac" && { sourceOfTruth }),
  })).digest("hex");
  const blockedDirectories = new Set(directoryConflicts);
  const directories = transformed.directories.filter((directory) => !blockedDirectories.has(directory));
  return {
    preview: {
      planId, items, counts, directoryConflicts, directories: directories.length,
      workspaceConfigs: request.importWorkspaceConfigs ? transformed.workspaceConfigs.length : 0,
      revisions: request.importHistory ? archive.stats.revisions : 0,
    },
    transformed,
    directories,
  };
}

export function previewVaultSyncMigration(ownerId: string, request: z.infer<typeof previewSchema>) {
  return withMemoryVaultOwner(ownerId, async () => (await migrationPlan(ownerId, request)).preview);
}

export function applyVaultSyncMigration(ownerId: string, request: z.infer<typeof applySchema>, binding?: VaultOperationBinding) {
  return withMemoryVaultOwner(ownerId, async () => {
    const { preview, transformed, directories } = await migrationPlan(ownerId, request);
    if (preview.planId !== request.planId) {
      throw new MemoryVaultConflictError("The archive or Memory Vault changed after review. Preview the migration again.");
    }
    const selected = new Set(request.selectedPaths);
    const reviewed = preview.items.filter((item) => selected.has(item.targetPath));
    if (selected.size !== request.selectedPaths.length || reviewed.length !== selected.size
      || reviewed.some(({ status }) => status !== "create" && status !== "update")) {
      throw new MemoryVaultConflictError("The selection contains a duplicate, conflicting, or unreviewed note.");
    }
    const result = (checkpointId: string | null) => ({
      checkpointId,
      created: reviewed.filter(({ status }) => status === "create").length,
      updated: reviewed.filter(({ status }) => status === "update").length,
    });
    const { checkpointId } = await applyPortableMemoryVaultImport(ownerId, {
      documents: transformed.documents.filter(({ path }) => selected.has(path)),
      directories,
      workspaceConfigs: request.importWorkspaceConfigs ? transformed.workspaceConfigs : [],
      history: request.importHistory ? transformed.history.filter(({ path }) => selected.has(path)) : [],
      expectedHashes: Object.fromEntries(reviewed.flatMap(({ targetPath, currentRevision }) =>
        currentRevision === null ? [] : [[targetPath, currentRevision]])),
    }, { checkpoint: true, receipt: binding && ((id) => makeVaultReceipt(binding, { httpStatus: 200, body: result(id) })) });
    return result(checkpointId);
  });
}

export function undoVaultSyncMigration(ownerId: string, request: z.infer<typeof undoSchema>, binding?: VaultOperationBinding) {
  return undoPortableMemoryVaultImport(ownerId, request.checkpointId, binding);
}
