import { z } from "zod";
import { memoryVaultPathSchema, memoryWorkspaceKeySchema } from "@/lib/memory-vault-types";

export const MAX_MEMORY_ARCHIVE_IMPORT_BYTES = 12_500_000;

export const memoryArchiveWorkspaceMappingSchema = z.object({
  sourceWorkspaceKey: memoryWorkspaceKeySchema,
  targetWorkspaceKey: memoryWorkspaceKeySchema,
}).strict();

export const memoryArchiveImportPreviewRequestSchema = z.object({
  action: z.literal("previewArchive"),
  archive: z.unknown(),
  workspaceMappings: z.array(memoryArchiveWorkspaceMappingSchema).max(500),
}).strict();

export const memoryArchiveImportApplyRequestSchema = z.object({
  action: z.literal("applyArchive"),
  archive: z.unknown(),
  workspaceMappings: z.array(memoryArchiveWorkspaceMappingSchema).max(500),
  planId: z.string().regex(/^[a-f0-9]{64}$/),
  selectedPaths: z.array(memoryVaultPathSchema).max(500),
  importWorkspaceConfigs: z.boolean(),
  importHistory: z.boolean(),
}).strict();

export const memoryArchiveImportRequestSchema = z.discriminatedUnion("action", [
  memoryArchiveImportPreviewRequestSchema,
  memoryArchiveImportApplyRequestSchema,
]);

export type MemoryArchiveWorkspaceMapping = z.infer<typeof memoryArchiveWorkspaceMappingSchema>;
export type MemoryArchiveImportStatus = "create" | "update" | "unchanged";

export interface MemoryArchiveImportPreviewItem {
  readonly sourcePath: string;
  readonly targetPath: string;
  readonly status: MemoryArchiveImportStatus;
  readonly currentHash?: string;
  readonly currentExcerpt?: string;
  readonly incomingExcerpt: string;
}

export interface MemoryArchiveImportPreview {
  readonly planId: string;
  readonly exportedAt: string;
  readonly sourceWorkspaces: string[];
  readonly items: MemoryArchiveImportPreviewItem[];
  readonly directories: number;
  readonly workspaceConfigs: number;
  readonly historyAvailable: boolean;
  readonly revisions: number;
  readonly bytes: number;
  readonly counts: Record<MemoryArchiveImportStatus, number>;
}

export interface MemoryArchiveImportResult {
  readonly imported: number;
  readonly created: number;
  readonly updated: number;
  readonly directories: number;
  readonly workspaceConfigs: number;
  readonly revisions: number;
  readonly skipped: number;
}
