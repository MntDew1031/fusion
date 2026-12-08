import "server-only";

import { z } from "zod";
import {
  captureMemoryVaultFeedCursor, memoryVaultOwnerRoot, readMemoryDocument, withMemoryVaultOwner,
} from "@/lib/memory-vault";
import {
  isVaultCaptureNote, MAX_VAULT_CAPTURE_BYTES, MAX_VAULT_CAPTURE_NOTES, readVaultCapture,
  VaultCaptureError, walkVaultCaptureTree,
} from "@/lib/memory-vault-capture";
import { vaultJournalRoot } from "@/lib/memory-vault-journal";
import { memoryVaultPathSchema } from "@/lib/memory-vault-types";

const noteSchema = z.object({
  path: memoryVaultPathSchema,
  content: z.string().max(100_000),
  size: z.number().int().min(0).max(100_000),
  updatedAt: z.number().int().nonnegative(),
  revision: z.string().regex(/^[a-f0-9]{64}$/),
});

export class VaultSnapshotError extends Error {
  readonly code: "snapshot_invalid" | "snapshot_limit" | "snapshot_unavailable";
  constructor(code: VaultSnapshotError["code"], message: string) {
    super(message);
    this.code = code;
  }
}

export function readVaultSyncSnapshot(ownerId: string, pageToken: string | null, limit: number) {
  return withMemoryVaultOwner(ownerId, async () => {
    const root = memoryVaultOwnerRoot(ownerId);
    try {
      const { items, snapshotId, capturedAt, expiresAt, hasMore, nextPageToken, cursor } = await readVaultCapture(
        vaultJournalRoot(root), "snapshot", pageToken, limit, {
          row: noteSchema,
          metadata: z.null(),
          maxRows: MAX_VAULT_CAPTURE_NOTES,
          maxBytes: MAX_VAULT_CAPTURE_BYTES,
          async capture(append) {
            await walkVaultCaptureTree(root, async (relative, entry) => {
              if (!isVaultCaptureNote(relative, entry)) return;
              const { hash: revision, ...document } = await readMemoryDocument(ownerId, relative);
              await append({ ...document, revision });
            });
            return { cursor: await captureMemoryVaultFeedCursor(ownerId), metadata: null };
          },
        },
      );
      return { snapshotId, capturedAt, expiresAt, notes: items, hasMore, nextPageToken, cursor };
    } catch (error) {
      if (error instanceof VaultCaptureError) {
        if (error.code === "capture_invalid") throw new VaultSnapshotError("snapshot_invalid", error.message);
        if (error.code === "capture_limit") throw new VaultSnapshotError("snapshot_limit", error.message);
      }
      throw new VaultSnapshotError("snapshot_unavailable", "The complete Memory Vault snapshot could not be read.");
    }
  });
}
