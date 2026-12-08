import "server-only";

import { createHash } from "node:crypto";
import {
  memoryArchiveImportApplyRequestSchema,
  memoryArchiveImportPreviewRequestSchema,
  type MemoryArchiveImportPreview,
  type MemoryArchiveImportPreviewItem,
  type MemoryArchiveImportResult,
  type MemoryArchiveWorkspaceMapping,
} from "@/lib/memory-vault-archive-import-types";
import { portableMemoryVaultSchema, type PortableMemoryVault } from "@/lib/memory-vault-portability";
import {
  applyPortableMemoryVaultImport,
  listMemoryDocuments,
  memoryVaultStateToken,
  MemoryVaultConflictError,
  readMemoryDocument,
  withMemoryVaultOwner,
} from "@/lib/memory-vault";
import {
  memoryVaultDirectoryPathSchema,
  memoryVaultPathSchema,
  memoryVaultWriteFolderPathSchema,
  memoryWorkspaceKeySchema,
  type MemoryVaultConfig,
  type MemoryVaultDocument,
  type MemoryVaultRevision,
} from "@/lib/memory-vault-types";

function hashContent(content: string) {
  return createHash("sha256").update(content).digest("hex");
}

function excerpt(content: string) {
  return content.slice(0, 1_600);
}

function archiveWorkspaceKeys(archive: PortableMemoryVault) {
  const keys = new Set<string>(archive.workspaceConfigs.map((entry) => entry.workspaceKey));
  for (const value of [
    ...archive.directories,
    ...archive.documents.map((document) => document.path),
    ...(archive.history?.map((entry) => entry.path) ?? []),
  ]) {
    const match = /^workspaces\/([^/]+)(?:\/|$)/.exec(value);
    if (match?.[1]) keys.add(memoryWorkspaceKeySchema.parse(match[1]));
  }
  return [...keys].sort((left, right) => left.localeCompare(right));
}

function mappingTable(sourceWorkspaces: string[], mappings: MemoryArchiveWorkspaceMapping[]) {
  const supplied = new Map(mappings.map((mapping) => [mapping.sourceWorkspaceKey, mapping.targetWorkspaceKey]));
  if (supplied.size !== mappings.length) throw new Error("Each source workspace can be mapped only once.");
  const targets = new Set<string>();
  const table = new Map<string, string>();
  for (const source of sourceWorkspaces) {
    const target = supplied.get(source);
    if (!target) throw new Error(`Choose a destination for the ${source} workspace before continuing.`);
    if (targets.has(target)) throw new Error("Two source workspaces cannot be restored into the same destination workspace.");
    table.set(source, target);
    targets.add(target);
  }
  if (mappings.some((mapping) => !sourceWorkspaces.includes(mapping.sourceWorkspaceKey))) throw new Error("The workspace mapping contains an unknown source workspace.");
  return table;
}

function mapPath(value: string, mappings: ReadonlyMap<string, string>) {
  const match = /^workspaces\/([^/]+)(\/.*)?$/.exec(value);
  if (!match) return value;
  const target = mappings.get(match[1]!);
  if (!target) throw new Error(`The ${match[1]} workspace has no import destination.`);
  return `workspaces/${target}${match[2] ?? ""}`;
}

function validateArchive(unknownArchive: unknown) {
  const archive = portableMemoryVaultSchema.parse(unknownArchive);
  const documentPaths = new Set<string>();
  const directoryPaths = new Set<string>();
  for (const directory of archive.directories) {
    const folded = directory.toLocaleLowerCase("en-US");
    if (directoryPaths.has(folded)) throw new Error("The archive contains duplicate or case-colliding Memory folders.");
    directoryPaths.add(folded);
  }
  const configWorkspaces = new Set<string>();
  for (const entry of archive.workspaceConfigs) {
    const folded = entry.workspaceKey.toLocaleLowerCase("en-US");
    if (configWorkspaces.has(folded)) throw new Error("The archive contains duplicate or case-colliding workspace settings.");
    configWorkspaces.add(folded);
  }
  let bytes = 0;
  for (const document of archive.documents) {
    const actualSize = Buffer.byteLength(document.content);
    if (actualSize !== document.size || hashContent(document.content) !== document.hash) throw new Error(`Archive integrity check failed for ${document.path}.`);
    const folded = document.path.toLocaleLowerCase("en-US");
    if (documentPaths.has(folded)) throw new Error("The archive contains duplicate or case-colliding Memory paths.");
    documentPaths.add(folded);
    const segments = document.path.split("/").slice(0, -1);
    for (let depth = 1; depth <= segments.length; depth += 1) {
      const candidate = segments.slice(0, depth).join("/");
      if (!memoryVaultDirectoryPathSchema.safeParse(candidate).success) continue;
      const ancestor = candidate.toLocaleLowerCase("en-US");
      if (!directoryPaths.has(ancestor)) throw new Error(`Archive folder topology is incomplete for ${document.path}.`);
    }
    bytes += actualSize;
  }
  let revisions = 0;
  const historyPaths = new Set<string>();
  for (const group of archive.history ?? []) {
    if (!archive.documents.some((document) => document.path === group.path)) throw new Error(`Archive history references a missing current note: ${group.path}.`);
    const folded = group.path.toLocaleLowerCase("en-US");
    if (historyPaths.has(folded)) throw new Error("The archive contains duplicate history groups.");
    historyPaths.add(folded);
    for (const revision of group.revisions) {
      const actualSize = Buffer.byteLength(revision.content);
      if (revision.path !== group.path || actualSize !== revision.size || hashContent(revision.content) !== revision.hash) throw new Error(`Archive history integrity check failed for ${group.path}.`);
      bytes += actualSize;
      revisions += 1;
    }
  }
  if (bytes !== archive.stats.bytes || archive.stats.documents !== archive.documents.length || archive.stats.directories !== archive.directories.length || archive.stats.revisions !== revisions) {
    throw new Error("Archive statistics do not match its contents.");
  }
  return archive;
}

function transformArchive(archive: PortableMemoryVault, mappings: ReadonlyMap<string, string>) {
  const documents = archive.documents.map((document): MemoryVaultDocument => ({ ...document, path: memoryVaultPathSchema.parse(mapPath(document.path, mappings)) }));
  const seen = new Set<string>();
  for (const document of documents) {
    const folded = document.path.toLocaleLowerCase("en-US");
    if (seen.has(folded)) throw new Error("Workspace mapping creates duplicate or case-colliding Memory paths.");
    seen.add(folded);
  }
  const directories = [...new Set(archive.directories.map((directory) => memoryVaultDirectoryPathSchema.parse(mapPath(directory, mappings))))];
  const workspaceConfigs = archive.workspaceConfigs.map(({ workspaceKey, config }) => {
    const targetWorkspaceKey = memoryWorkspaceKeySchema.parse(mappings.get(workspaceKey));
    const transformed: MemoryVaultConfig = {
      ...config,
      selectedPaths: config.selectedPaths.map((selectedPath) => memoryVaultPathSchema.parse(mapPath(selectedPath, mappings))),
      ...(config.defaultWriteFolder ? { defaultWriteFolder: memoryVaultWriteFolderPathSchema.parse(mapPath(config.defaultWriteFolder, mappings)) } : {}),
    };
    return { workspaceKey: targetWorkspaceKey, config: transformed };
  });
  const history = (archive.history ?? []).map((group) => ({
    path: memoryVaultPathSchema.parse(mapPath(group.path, mappings)),
    revisions: group.revisions.map((revision): MemoryVaultRevision => ({ ...revision, path: memoryVaultPathSchema.parse(mapPath(revision.path, mappings)) })),
  }));
  return { documents, directories, workspaceConfigs, history };
}

export function prepareMemoryVaultArchiveImport(unknownArchive: unknown, workspaceMappings: MemoryArchiveWorkspaceMapping[]) {
  const archive = validateArchive(unknownArchive);
  const sourceWorkspaces = archiveWorkspaceKeys(archive);
  const mappings = mappingTable(sourceWorkspaces, workspaceMappings);
  const transformed = transformArchive(archive, mappings);
  return { archive, sourceWorkspaces, transformed };
}

async function buildPreview(ownerId: string, unknownArchive: unknown, workspaceMappings: MemoryArchiveWorkspaceMapping[]): Promise<{ preview: MemoryArchiveImportPreview; transformed: ReturnType<typeof transformArchive>; archive: PortableMemoryVault }> {
  const { archive, sourceWorkspaces, transformed } = prepareMemoryVaultArchiveImport(unknownArchive, workspaceMappings);
  const currentSummaries = await listMemoryDocuments(ownerId);
  const currentByPath = new Map(currentSummaries.map((summary) => [summary.path, summary]));
  const items: MemoryArchiveImportPreviewItem[] = [];
  for (let index = 0; index < transformed.documents.length; index += 1) {
    const document = transformed.documents[index]!;
    const sourcePath = archive.documents[index]!.path;
    const currentSummary = currentByPath.get(document.path);
    if (!currentSummary) {
      items.push({ sourcePath, targetPath: document.path, status: "create", incomingExcerpt: excerpt(document.content) });
      continue;
    }
    if (currentSummary.hash === document.hash) {
      items.push({ sourcePath, targetPath: document.path, status: "unchanged", currentHash: currentSummary.hash, incomingExcerpt: excerpt(document.content) });
      continue;
    }
    const current = await readMemoryDocument(ownerId, document.path);
    items.push({ sourcePath, targetPath: document.path, status: "update", currentHash: current.hash, currentExcerpt: excerpt(current.content), incomingExcerpt: excerpt(document.content) });
  }
  const counts = { create: 0, update: 0, unchanged: 0 };
  for (const item of items) counts[item.status] += 1;
  const planId = createHash("sha256").update(JSON.stringify({
    ownerId, vaultState: await memoryVaultStateToken(ownerId), archive, workspaceMappings,
    items: items.map(({ targetPath, status, currentHash }) => ({ targetPath, status, currentHash })),
  })).digest("hex");
  return {
    archive,
    transformed,
    preview: {
      planId,
      exportedAt: archive.exportedAt,
      sourceWorkspaces,
      items,
      directories: transformed.directories.length,
      workspaceConfigs: transformed.workspaceConfigs.length,
      historyAvailable: transformed.history.length > 0,
      revisions: transformed.history.reduce((total, group) => total + group.revisions.length, 0),
      bytes: archive.stats.bytes,
      counts,
    },
  };
}

export async function previewMemoryVaultArchiveImport(ownerId: string, input: unknown) {
  const parsed = memoryArchiveImportPreviewRequestSchema.parse(input);
  return withMemoryVaultOwner(ownerId, async () => (await buildPreview(ownerId, parsed.archive, parsed.workspaceMappings)).preview);
}

export async function applyMemoryVaultArchiveImport(ownerId: string, input: unknown): Promise<MemoryArchiveImportResult> {
  const parsed = memoryArchiveImportApplyRequestSchema.parse(input);
  return withMemoryVaultOwner(ownerId, async () => {
    const { preview, transformed } = await buildPreview(ownerId, parsed.archive, parsed.workspaceMappings);
    if (preview.planId !== parsed.planId) throw new MemoryVaultConflictError("The Memory Vault changed after review. Preview the archive again before restoring it.");
    const selected = new Set(parsed.selectedPaths);
    const eligible = new Set(preview.items.filter((item) => item.status === "create" || item.status === "update").map((item) => item.targetPath));
    if ([...selected].some((path) => !eligible.has(path))) throw new Error("The restore selection contains a note that was not reviewed.");
    const documents = transformed.documents.filter((document) => selected.has(document.path));
    const expectedHashes = Object.fromEntries(preview.items.filter((item) => selected.has(item.targetPath) && item.currentHash).map((item) => [item.targetPath, item.currentHash!]));
    const history = parsed.importHistory
      ? transformed.history.filter((group) => selected.has(group.path))
      : [];
    await applyPortableMemoryVaultImport(ownerId, {
      documents,
      directories: transformed.directories,
      workspaceConfigs: parsed.importWorkspaceConfigs ? transformed.workspaceConfigs : [],
      history,
      expectedHashes,
    });
    const created = preview.items.filter((item) => selected.has(item.targetPath) && item.status === "create").length;
    const updated = preview.items.filter((item) => selected.has(item.targetPath) && item.status === "update").length;
    return {
      imported: created + updated,
      created,
      updated,
      directories: transformed.directories.length,
      workspaceConfigs: parsed.importWorkspaceConfigs ? transformed.workspaceConfigs.length : 0,
      revisions: history.reduce((total, group) => total + group.revisions.length, 0),
      skipped: preview.items.length - created - updated,
    };
  });
}
