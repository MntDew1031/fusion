import "server-only";

import { z } from "zod";
import {
  listMemoryDirectories,
  listMemoryDocumentHistory,
  listMemoryDocuments,
  listMemoryVaultConfigs,
  readMemoryDocument,
  readMemoryDocumentRevision,
  withMemoryVaultOwner,
} from "@/lib/memory-vault";
import {
  memoryVaultConfigSchema,
  memoryVaultDirectoryPathSchema,
  memoryVaultDocumentSchema,
  memoryVaultRevisionSchema,
  memoryWorkspaceKeySchema,
} from "@/lib/memory-vault-types";

export const MAX_MEMORY_EXPORT_BYTES = 12_000_000;
export const MAX_MEMORY_EXPORT_REVISIONS = 1_000;

export const memoryVaultExportRequestSchema = z.object({
  includeHistory: z.boolean().default(false),
}).strict();

export const portableMemoryVaultSchema = z.object({
  kind: z.literal("fusion.memory-vault"),
  version: z.literal(1),
  exportedAt: z.string().datetime(),
  directories: z.array(memoryVaultDirectoryPathSchema).max(500),
  documents: z.array(memoryVaultDocumentSchema).max(500),
  workspaceConfigs: z.array(z.object({
    workspaceKey: memoryWorkspaceKeySchema,
    config: memoryVaultConfigSchema.omit({ serverSelection: true }),
  })).max(500),
  history: z.array(z.object({
    path: memoryVaultDocumentSchema.shape.path,
    revisions: z.array(memoryVaultRevisionSchema).max(20),
  })).max(500).optional(),
  stats: z.object({
    directories: z.number().int().nonnegative(),
    documents: z.number().int().nonnegative(),
    revisions: z.number().int().nonnegative(),
    bytes: z.number().int().nonnegative(),
  }),
}).strict();

export type PortableMemoryVault = z.infer<typeof portableMemoryVaultSchema>;

function enforceBudget(bytes: number) {
  if (bytes > MAX_MEMORY_EXPORT_BYTES) {
    throw new Error("This Memory Vault export exceeds the 12 MB portable export limit. Export again without version history.");
  }
}

export async function exportMemoryVault(ownerId: string, options: z.infer<typeof memoryVaultExportRequestSchema>): Promise<PortableMemoryVault> {
  return withMemoryVaultOwner(ownerId, () => readPortableMemoryVault(ownerId, options));
}

async function readPortableMemoryVault(ownerId: string, options: z.infer<typeof memoryVaultExportRequestSchema>): Promise<PortableMemoryVault> {
  const directories = await listMemoryDirectories(ownerId);
  const summaries = await listMemoryDocuments(ownerId);
  const documents = [];
  let bytes = 0;
  for (const summary of summaries) {
    const document = await readMemoryDocument(ownerId, summary.path);
    bytes += document.size;
    enforceBudget(bytes);
    documents.push(document);
  }

  const workspaceConfigs = await listMemoryVaultConfigs(ownerId);
  const history: NonNullable<PortableMemoryVault["history"]> = [];
  let revisionCount = 0;
  if (options.includeHistory) {
    for (const document of documents) {
      const summariesForDocument = await listMemoryDocumentHistory(ownerId, document.path);
      const revisions = [];
      for (const summary of summariesForDocument) {
        revisionCount += 1;
        if (revisionCount > MAX_MEMORY_EXPORT_REVISIONS) throw new Error("This Memory Vault has more than 1,000 saved revisions. Export without version history.");
        const revision = await readMemoryDocumentRevision(ownerId, document.path, summary.id);
        bytes += revision.size;
        enforceBudget(bytes);
        revisions.push(revision);
      }
      if (revisions.length) history.push({ path: document.path, revisions });
    }
  }

  return portableMemoryVaultSchema.parse({
    kind: "fusion.memory-vault",
    version: 1,
    exportedAt: new Date().toISOString(),
    directories,
    documents,
    workspaceConfigs,
    ...(options.includeHistory ? { history } : {}),
    stats: { directories: directories.length, documents: documents.length, revisions: revisionCount, bytes },
  });
}
