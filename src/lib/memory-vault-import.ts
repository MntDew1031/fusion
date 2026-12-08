import "server-only";

import { createHash } from "node:crypto";
import {
  MAX_MEMORY_IMPORT_FILE_BYTES,
  MAX_MEMORY_IMPORT_TOTAL_BYTES,
  memoryImportApplyRequestSchema,
  memoryImportPreviewRequestSchema,
  type MemoryImportApplyResult,
  type MemoryImportPreview,
  type MemoryImportPreviewItem,
} from "@/lib/memory-vault-import-types";
import { memoryVaultPathSchema } from "@/lib/memory-vault-types";
import {
  listMemoryDocuments,
  MemoryVaultConflictError,
  readMemoryDocument,
  writeMemoryDocument,
} from "@/lib/memory-vault";

function hashContent(content: string) {
  return createHash("sha256").update(content).digest("hex");
}

function excerpt(content: string) {
  return content.slice(0, 1_600);
}

function resolveImportTarget(destination: string, relativePath: string) {
  const normalized = relativePath.replaceAll("\\", "/");
  const parts = normalized.split("/");
  if (
    normalized !== relativePath
    || normalized.startsWith("/")
    || parts.includes("")
    || parts.includes(".")
    || parts.includes("..")
    || parts.some((part) => part === ".fusion")
  ) throw new Error("The source path is not a contained relative path.");
  if (!/\.md$/i.test(normalized)) throw new Error("Only Markdown files ending in .md can be imported.");
  return memoryVaultPathSchema.parse(`${destination}/${normalized}`);
}

export async function previewMemoryImport(ownerId: string, input: unknown): Promise<MemoryImportPreview> {
  const parsed = memoryImportPreviewRequestSchema.parse(input);
  const totalBytes = parsed.entries.reduce((total, entry) => total + Math.max(entry.sourceSize, Buffer.byteLength(entry.content)), 0);
  if (totalBytes > MAX_MEMORY_IMPORT_TOTAL_BYTES) throw new Error("A Memory import is limited to 2 MB at a time.");

  const inventory = await listMemoryDocuments(ownerId);
  const currentByPath = new Map(inventory.map((item) => [item.path, item]));
  const seenTargets = new Set<string>();
  let remainingCreates = Math.max(0, 500 - inventory.length);
  const items: MemoryImportPreviewItem[] = [];

  for (const entry of parsed.entries) {
    let targetPath: string;
    try {
      if (entry.sourceSize > MAX_MEMORY_IMPORT_FILE_BYTES) throw new Error("The file exceeds the 100 KB Memory note limit.");
      targetPath = resolveImportTarget(parsed.destination, entry.relativePath);
      const collisionKey = targetPath.toLocaleLowerCase("en-US");
      if (seenTargets.has(collisionKey)) throw new Error("Another selected file resolves to the same Memory path.");
      seenTargets.add(collisionKey);
    } catch (error) {
      items.push({ relativePath: entry.relativePath, status: "rejected", reason: error instanceof Error ? error.message : "The file cannot be imported.", size: entry.sourceSize });
      continue;
    }

    const incomingHash = hashContent(entry.content);
    const current = currentByPath.get(targetPath);
    if (!current) {
      if (remainingCreates <= 0) {
        items.push({ relativePath: entry.relativePath, targetPath, status: "rejected", reason: "The Memory Vault has reached its 500-file limit.", incomingHash, incomingExcerpt: excerpt(entry.content), size: entry.sourceSize });
        continue;
      }
      remainingCreates -= 1;
      items.push({ relativePath: entry.relativePath, targetPath, status: "create", incomingHash, incomingExcerpt: excerpt(entry.content), size: entry.sourceSize });
      continue;
    }
    if (current.hash === incomingHash) {
      items.push({ relativePath: entry.relativePath, targetPath, status: "unchanged", currentHash: current.hash, incomingHash, size: entry.sourceSize });
      continue;
    }
    const currentDocument = await readMemoryDocument(ownerId, targetPath);
    items.push({
      relativePath: entry.relativePath,
      targetPath,
      status: "update",
      currentHash: current.hash,
      incomingHash,
      currentExcerpt: excerpt(currentDocument.content),
      incomingExcerpt: excerpt(entry.content),
      size: entry.sourceSize,
    });
  }

  const counts = { create: 0, update: 0, unchanged: 0, rejected: 0 };
  for (const item of items) counts[item.status] += 1;
  return { sourceLabel: parsed.sourceLabel, destination: parsed.destination, items, counts, totalBytes };
}

export async function applyMemoryImport(ownerId: string, input: unknown): Promise<MemoryImportApplyResult> {
  const parsed = memoryImportApplyRequestSchema.parse(input);
  const totalBytes = parsed.entries.reduce((total, entry) => total + Buffer.byteLength(entry.content), 0);
  if (totalBytes > MAX_MEMORY_IMPORT_TOTAL_BYTES) throw new Error("A Memory import is limited to 2 MB at a time.");
  const destinationPrefix = `${parsed.destination}/`;
  const seenTargets = new Set<string>();
  const results: MemoryImportApplyResult["results"][number][] = [];

  for (const entry of parsed.entries) {
    try {
      if (!entry.targetPath.startsWith(destinationPrefix)) throw new Error("The import target moved outside the reviewed destination.");
      const collisionKey = entry.targetPath.toLocaleLowerCase("en-US");
      if (seenTargets.has(collisionKey)) throw new Error("The apply request contains a duplicate target.");
      seenTargets.add(collisionKey);
      if (entry.action === "update" && !entry.expectedHash) throw new MemoryVaultConflictError("Review the current note before applying this update.");
      const document = await writeMemoryDocument(ownerId, {
        path: entry.targetPath,
        content: entry.content,
        mode: entry.action === "create" ? "create" : "overwrite",
        expectedHash: entry.expectedHash,
      });
      results.push({ targetPath: document.path, status: entry.action === "create" ? "created" : "updated", hash: document.hash });
    } catch (error) {
      results.push({
        targetPath: entry.targetPath,
        status: error instanceof MemoryVaultConflictError ? "conflict" : "failed",
        error: error instanceof Error ? error.message : "The note could not be imported.",
      });
    }
  }
  return { sourceLabel: parsed.sourceLabel, destination: parsed.destination, results };
}
