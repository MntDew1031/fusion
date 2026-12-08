import "server-only";
import { z } from "zod";
import {
  applyVaultSyncBatch, memoryVaultOwnerRoot, MemoryVaultCheckpointError, MemoryVaultConflictError,
  readMemoryDocument, readMemoryVaultAuthority, readVaultSyncFeed, updateMemoryVaultAuthority,
} from "@/lib/memory-vault";
import {
  readVaultOperation, runVaultOperation, vaultAuthoritySchema, VaultCursorError, VaultFeedGapError,
  VaultOperationError, vaultOperationIdSchema, type VaultOperationBinding, type VaultOperationResult,
} from "@/lib/memory-vault-journal";
import { readVaultSyncArchive } from "@/lib/memory-vault-archive-export";
import { VaultCaptureError } from "@/lib/memory-vault-capture";
import { readVaultSyncSnapshot, VaultSnapshotError } from "@/lib/memory-vault-snapshot";
import { MAX_MEMORY_ARCHIVE_IMPORT_BYTES } from "@/lib/memory-vault-archive-import-types";
import {
  applyVaultSyncMigration, previewVaultSyncMigration, undoVaultSyncMigration, VaultMigrationRequestError, vaultSyncMigrationRequestSchema,
} from "@/lib/memory-vault-sync-migration";
import { memoryVaultPathSchema, memoryWorkspaceKeySchema } from "@/lib/memory-vault-types";
import { NativeAuthError } from "./errors";
import { noStoreJson, parseNative, readNativeJsonWithHash } from "./http";

const revision = z.string().regex(/^[a-f0-9]{64}$/);
const notePath = z.string().refine((value) => {
  const parts = value.split("/");
  return value === value.trim()
    && (parts[0] !== "workspaces" || memoryWorkspaceKeySchema.safeParse(parts[1]).success)
    && parts.every((part) => part !== "." && part.toLowerCase() !== ".fusion" && Buffer.byteLength(part) <= 255
      && !/[\x00-\x1f\x7f:<>|"*?]|[. ]$/.test(part)
      && !/^(?:con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³])(?:\.|$)/i.test(part));
}).pipe(memoryVaultPathSchema);
const noteContent = z.string().refine((value) => {
  const bytes = Buffer.from(value);
  return bytes.length <= 100_000 && bytes.toString("utf8") === value;
});
const operations = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("write"), path: notePath, expectedRevision: revision.nullable(), content: noteContent }).strict(),
  z.object({ kind: z.literal("delete"), path: notePath, expectedRevision: revision }).strict(),
  z.object({ kind: z.literal("rename"), path: notePath, expectedRevision: revision, toPath: notePath }).strict(),
]);
const requestSchema = z.union([
  z.object({ action: z.literal("batch"), changes: z.array(operations).min(1).max(100), operationId: vaultOperationIdSchema.optional() }).strict(),
  z.object({
    action: z.literal("setSourceOfTruth"), operationId: vaultOperationIdSchema,
    expectedSourceOfTruth: vaultAuthoritySchema, sourceOfTruth: vaultAuthoritySchema,
  }).strict(),
  vaultSyncMigrationRequestSchema,
]);
const limit = z.string().regex(/^(?:[1-9][0-9]?|100)$/).transform(Number).optional();
const querySchema = z.union([
  z.object({ path: notePath }).strict(),
  z.object({ settings: z.literal("1") }).strict(),
  z.object({ operationId: vaultOperationIdSchema, checkpoint: z.literal("1").optional() }).strict(),
  z.object({ snapshot: z.literal("1"), pageToken: z.string().min(1).max(100).optional(), limit }).strict(),
  z.object({ archive: z.literal("1"), pageToken: z.string().min(1).max(100).optional(), limit }).strict(),
  z.object({
    cursor: z.string().min(1).max(512).optional(),
    limit,
    recovery: z.literal("snapshot").optional(),
  }).strict(),
]);

function vaultError(status: number, code: string, message: string) {
  return noStoreJson({ error: { code, message } }, status);
}

async function readSync(request: Request, ownerId: string) {
  const { searchParams } = new URL(request.url);
  if ([...searchParams.keys()].length !== new Set(searchParams.keys()).size) throw new NativeAuthError("invalid_request");
  const query = parseNative(querySchema, Object.fromEntries(searchParams));
  if ("path" in query) {
    try {
      const { path, content, size, updatedAt, hash } = await readMemoryDocument(ownerId, query.path);
      return noStoreJson({ note: { path, content, size, updatedAt, revision: hash } });
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === "ENOENT") return vaultError(404, "note_not_found", "The note does not exist.");
      throw error;
    }
  }
  if ("settings" in query) return noStoreJson(await readMemoryVaultAuthority(ownerId));
  if ("operationId" in query) {
    const checkpoint = query.checkpoint === "1";
    const receipt = await readVaultOperation(memoryVaultOwnerRoot(ownerId), query.operationId, checkpoint);
    if (receipt) return noStoreJson(receipt);
    return checkpoint ? vaultError(404, "checkpoint_not_found", "The migration checkpoint is unavailable.")
      : vaultError(404, "operation_not_found", "No completed receipt was found for this operation.");
  }
  if ("snapshot" in query) return noStoreJson(await readVaultSyncSnapshot(ownerId, query.pageToken ?? null, query.limit ?? 50));
  if ("archive" in query) return noStoreJson(await readVaultSyncArchive(ownerId, query.pageToken ?? null, query.limit ?? 50));
  try {
    return noStoreJson(await readVaultSyncFeed(ownerId, query.cursor ?? null, query.limit ?? 50));
  } catch (error) {
    if (error instanceof VaultCursorError) return vaultError(409, "cursor_invalid", "The cursor is unavailable. Restart from a null cursor.");
    if (error instanceof VaultFeedGapError && query.recovery === "snapshot") {
      return noStoreJson({ error: { code: "feed_gap", message: "The Vault feed is incomplete. Capture a full snapshot.", recovery: "full_resync" } }, 409);
    }
    throw error;
  }
}

async function mutateSync(ownerId: string, payload: z.infer<typeof requestSchema>, binding?: VaultOperationBinding): Promise<VaultOperationResult> {
  try {
    if (payload.action === "batch") {
      const body = await applyVaultSyncBatch(ownerId, payload.changes, "overwrite", binding);
      return { httpStatus: body.results.every(({ status }) => status === "conflict") ? 409 : 200, body };
    }
    if (payload.action === "setSourceOfTruth") {
      if (!binding) throw new NativeAuthError("invalid_request");
      return await updateMemoryVaultAuthority(ownerId, payload.expectedSourceOfTruth, payload.sourceOfTruth, binding);
    }
    if (payload.action === "previewMigration") return { httpStatus: 200, body: await previewVaultSyncMigration(ownerId, payload) };
    if (payload.action === "applyMigration") return { httpStatus: 200, body: await applyVaultSyncMigration(ownerId, payload, binding) };
    return { httpStatus: 200, body: await undoVaultSyncMigration(ownerId, payload, binding) };
  } catch (error) {
    if (error instanceof MemoryVaultConflictError) return {
      httpStatus: 409,
      body: {
        error: { code: "migration_conflict", message: "The vault changed or the reviewed migration cannot be applied." },
        ...(binding && await readMemoryVaultAuthority(ownerId)),
      },
    };
    if (error instanceof MemoryVaultCheckpointError) return { httpStatus: 404, body: { error: { code: "checkpoint_not_found", message: "The migration checkpoint is unavailable." } } };
    if (error instanceof z.ZodError || error instanceof VaultMigrationRequestError) throw new NativeAuthError("invalid_request");
    throw error;
  }
}

export async function handleVaultSync(request: Request, ownerId: string, issuer: string) {
  try {
    if (request.method === "GET") return await readSync(request, ownerId);
    if (new URL(request.url).search) throw new NativeAuthError("invalid_request");
    const { body, requestHash } = await readNativeJsonWithHash(request, issuer, MAX_MEMORY_ARCHIVE_IMPORT_BYTES);
    const payload = parseNative(requestSchema, body);
    const binding = "operationId" in payload && payload.operationId ? { operationId: payload.operationId, requestHash } : undefined;
    const result = binding
      ? await runVaultOperation(memoryVaultOwnerRoot(ownerId), binding, () => mutateSync(ownerId, payload, binding))
      : await mutateSync(ownerId, payload);
    return noStoreJson(result.body, result.httpStatus);
  } catch (error) {
    if (error instanceof VaultCaptureError) {
      if (error.code === "capture_invalid") return vaultError(409, "archive_invalid", "The archive is unavailable. Capture a new archive.");
      if (error.code === "capture_limit") return vaultError(413, "archive_limit", "The Vault is too large for a full archive.");
      return vaultError(503, "archive_unavailable", "The complete Vault archive could not be read.");
    }
    if (error instanceof VaultSnapshotError) {
      if (error.code === "snapshot_invalid") return vaultError(409, error.code, "The snapshot is unavailable. Capture a new snapshot.");
      if (error.code === "snapshot_limit") return vaultError(413, error.code, "The Vault is too large for a full snapshot.");
    }
    if (error instanceof VaultOperationError) {
      if (error.code === "operation_id_conflict") return vaultError(409, error.code, "This operation ID already belongs to a different request.");
      if (error.code === "operation_expired") return vaultError(410, error.code, "The operation ID is outside its replay window.");
      return vaultError(429, error.code, "The Vault retained-operation limit is full. Retry when a receipt expires.");
    }
    throw error;
  }
}
