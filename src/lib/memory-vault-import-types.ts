import { z } from "zod";
import { memoryVaultPathSchema, memoryVaultWriteFolderPathSchema } from "@/lib/memory-vault-types";

export const MAX_MEMORY_IMPORT_ENTRIES = 100;
export const MAX_MEMORY_IMPORT_TOTAL_BYTES = 2_000_000;
export const MAX_MEMORY_IMPORT_FILE_BYTES = 100_000;

export const memoryImportSourceLabelSchema = z.string().trim().min(1).max(80);

export const memoryImportEntrySchema = z.object({
  relativePath: z.string().trim().min(1).max(260),
  content: z.string().max(MAX_MEMORY_IMPORT_FILE_BYTES),
  sourceSize: z.number().int().nonnegative().max(50_000_000),
  sourceModifiedAt: z.number().int().nonnegative().optional(),
});

export const memoryImportPreviewRequestSchema = z.object({
  action: z.literal("previewImport"),
  sourceLabel: memoryImportSourceLabelSchema,
  destination: memoryVaultWriteFolderPathSchema,
  entries: z.array(memoryImportEntrySchema).min(1).max(MAX_MEMORY_IMPORT_ENTRIES),
});

export const memoryImportApplyEntrySchema = z.object({
  targetPath: memoryVaultPathSchema,
  content: z.string().max(MAX_MEMORY_IMPORT_FILE_BYTES),
  action: z.enum(["create", "update"]),
  expectedHash: z.string().regex(/^[a-f0-9]{64}$/).optional(),
});

export const memoryImportApplyRequestSchema = z.object({
  action: z.literal("applyImport"),
  sourceLabel: memoryImportSourceLabelSchema,
  destination: memoryVaultWriteFolderPathSchema,
  entries: z.array(memoryImportApplyEntrySchema).min(1).max(MAX_MEMORY_IMPORT_ENTRIES),
});

export const memoryImportRequestSchema = z.discriminatedUnion("action", [
  memoryImportPreviewRequestSchema,
  memoryImportApplyRequestSchema,
]);

export type MemoryImportEntry = z.infer<typeof memoryImportEntrySchema>;
export type MemoryImportPreviewRequest = z.infer<typeof memoryImportPreviewRequestSchema>;
export type MemoryImportApplyEntry = z.infer<typeof memoryImportApplyEntrySchema>;
export type MemoryImportApplyRequest = z.infer<typeof memoryImportApplyRequestSchema>;

export type MemoryImportPreviewStatus = "create" | "update" | "unchanged" | "rejected";

export interface MemoryImportPreviewItem {
  readonly relativePath: string;
  readonly targetPath?: string;
  readonly status: MemoryImportPreviewStatus;
  readonly reason?: string;
  readonly incomingHash?: string;
  readonly currentHash?: string;
  readonly currentExcerpt?: string;
  readonly incomingExcerpt?: string;
  readonly size: number;
}

export interface MemoryImportPreview {
  readonly sourceLabel: string;
  readonly destination: string;
  readonly items: MemoryImportPreviewItem[];
  readonly counts: Record<MemoryImportPreviewStatus, number>;
  readonly totalBytes: number;
}

export interface MemoryImportApplyResultItem {
  readonly targetPath: string;
  readonly status: "created" | "updated" | "conflict" | "failed";
  readonly hash?: string;
  readonly error?: string;
}

export interface MemoryImportApplyResult {
  readonly sourceLabel: string;
  readonly destination: string;
  readonly results: MemoryImportApplyResultItem[];
}
