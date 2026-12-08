import "server-only";

import { createHash } from "node:crypto";
import { lstat, opendir } from "node:fs/promises";
import path from "node:path";
import { z } from "zod";
import {
  isVaultCaptureNote, MAX_VAULT_CAPTURE_BYTES, MAX_VAULT_CAPTURE_NOTES, readVaultCapture,
  VaultCaptureError, walkVaultCaptureTree,
} from "@/lib/memory-vault-capture";
import {
  captureMemoryVaultFeedCursor, memoryVaultOwnerRoot, readMemoryDocument, withMemoryVaultOwner,
} from "@/lib/memory-vault";
import { readVaultFile, safeVaultTarget, vaultJournalRoot } from "@/lib/memory-vault-journal";
import { portableMemoryVaultSchema, type PortableMemoryVault } from "@/lib/memory-vault-portability";
import { memoryVaultDirectoryPathSchema, memoryVaultRevisionIdSchema, memoryWorkspaceKeySchema } from "@/lib/memory-vault-types";

const MAX_DIRECTORIES = 10_000;
const MAX_CONFIGS = 2_000;
const MAX_REVISIONS = 40_000;
const MAX_REVISIONS_PER_NOTE = 20;
const fields = portableMemoryVaultSchema.shape;
const revision = fields.history.unwrap().element.shape.revisions.element;
const row = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("directory"), value: fields.directories.element }),
  z.object({ kind: z.literal("document"), value: fields.documents.element }),
  z.object({ kind: z.literal("workspaceConfig"), value: fields.workspaceConfigs.element }),
  z.object({ kind: z.literal("history"), value: z.object({ path: fields.documents.element.shape.path, revisions: z.tuple([revision]) }) }),
]);
type ArchiveRow = z.infer<typeof row>;
type Append = (item: ArchiveRow) => Promise<void>;

function archiveLimit() {
  return new VaultCaptureError("capture_limit", "The complete Memory Vault archive exceeds its limits.");
}

async function* jsonEntries(root: string, relative: string) {
  const target = await safeVaultTarget(root, relative);
  let directory;
  try {
    if (!(await lstat(target)).isDirectory()) throw new Error("Unsafe portable archive metadata folder.");
    directory = await opendir(target);
  }
  catch (error) {
    if ((error as NodeJS.ErrnoException).code === "ENOENT") return;
    throw error;
  }
  for await (const entry of directory) {
    if (!entry.name.endsWith(".json")) continue;
    if (!entry.isFile()) throw new Error("Unsafe portable archive metadata.");
    yield { name: entry.name.slice(0, -5), target: path.join(target, entry.name) };
  }
}

async function readJson(target: string, maxBytes: number): Promise<unknown> {
  if ((await lstat(target)).size > maxBytes) throw archiveLimit();
  const contents = await readVaultFile(target);
  if (contents === null) throw new Error("Portable archive metadata disappeared.");
  return JSON.parse(contents);
}

function assertPortablePath(relative: string, maxBytes: number) {
  const parts = relative.split("/");
  if (Buffer.byteLength(relative) > maxBytes || relative !== relative.trim() || /[\p{Cc}\p{Cf}]/u.test(relative)
    || parts.some((part) => /^\.fusion(?:-native-vault)?$/i.test(part))
    || (parts[0] === "workspaces" && memoryWorkspaceKeySchema.parse(parts[1]) !== parts[1])) {
    throw new Error("The vault contains paths that cannot be restored portably.");
  }
}

function rememberPortablePath(paths: Set<string>, relative: string) {
  const key = relative.normalize("NFC").toLocaleLowerCase("en-US");
  if (paths.has(key)) throw new Error("The vault contains colliding portable paths.");
  paths.add(key);
}

async function captureArchive(ownerId: string, root: string, append: Append) {
  const stats = { directories: 0, documents: 0, revisions: 0, bytes: 0 };
  const paths = new Set<string>();
  await walkVaultCaptureTree(root, async (relative, entry) => {
    if (entry.isDirectory()) {
      assertPortablePath(relative, 220);
      rememberPortablePath(paths, relative);
      if (/^workspaces\/[^/]+$/.test(relative)) return;
      if (memoryVaultDirectoryPathSchema.parse(relative) !== relative) throw new Error("Invalid portable folder.");
      if (++stats.directories > MAX_DIRECTORIES) throw archiveLimit();
      await append({ kind: "directory", value: relative });
      return;
    }
    if (!isVaultCaptureNote(relative, entry)) return;
    assertPortablePath(relative, 240);
    rememberPortablePath(paths, relative);
    if (++stats.documents > MAX_VAULT_CAPTURE_NOTES) throw archiveLimit();
    const document = await readMemoryDocument(ownerId, relative);
    stats.bytes += document.size;
    await append({ kind: "document", value: document });

    const prefix = createHash("sha256").update(relative).digest("hex");
    let noteRevisions = 0;
    for await (const item of jsonEntries(root, `.fusion/history/${prefix}`)) {
      if (++noteRevisions > MAX_REVISIONS_PER_NOTE || ++stats.revisions > MAX_REVISIONS) throw archiveLimit();
      const id = memoryVaultRevisionIdSchema.parse(item.name);
      const saved = revision.parse(await readJson(item.target, 640_000));
      if (saved.id !== id || saved.path !== relative || Buffer.byteLength(saved.content) !== saved.size
        || createHash("sha256").update(saved.content).digest("hex") !== saved.hash) {
        throw new Error("The vault contains invalid revision data.");
      }
      stats.bytes += saved.size;
      await append({ kind: "history", value: { path: relative, revisions: [saved] } });
    }
  });

  paths.clear();
  for await (const item of jsonEntries(root, ".fusion/workspaces")) {
    if (paths.size === MAX_CONFIGS) throw archiveLimit();
    if (memoryWorkspaceKeySchema.parse(item.name) !== item.name) throw new Error("Invalid portable workspace key.");
    rememberPortablePath(paths, item.name);
    const value = fields.workspaceConfigs.element.parse({ workspaceKey: item.name, config: await readJson(item.target, 32_000) });
    for (const selected of value.config.selectedPaths) assertPortablePath(selected, 240);
    if (value.config.defaultWriteFolder) assertPortablePath(value.config.defaultWriteFolder, 220);
    await append({ kind: "workspaceConfig", value });
  }
  return { cursor: await captureMemoryVaultFeedCursor(ownerId), metadata: stats };
}

export function readVaultSyncArchive(ownerId: string, pageToken: string | null, limit: number) {
  return withMemoryVaultOwner(ownerId, async () => {
    const root = memoryVaultOwnerRoot(ownerId);
    const { items, metadata, ...page } = await readVaultCapture(vaultJournalRoot(root), "archive", pageToken, limit, {
      row,
      metadata: fields.stats,
      maxRows: MAX_VAULT_CAPTURE_NOTES + MAX_DIRECTORIES + MAX_CONFIGS + MAX_REVISIONS,
      maxBytes: MAX_VAULT_CAPTURE_BYTES,
      capture: (append) => captureArchive(ownerId, root, append),
    }).catch((error: unknown) => {
      if (error instanceof VaultCaptureError) throw error;
      throw new VaultCaptureError("capture_unavailable", "The complete Memory Vault archive could not be read.");
    });
    const archive: PortableMemoryVault = {
      kind: "fusion.memory-vault", version: 1, exportedAt: new Date(page.capturedAt).toISOString(),
      directories: [], documents: [], workspaceConfigs: [], history: [], stats: metadata,
    };
    const history = new Map<string, z.infer<typeof revision>[]>();
    for (const item of items) {
      if (item.kind === "directory") archive.directories.push(item.value);
      if (item.kind === "document") archive.documents.push(item.value);
      if (item.kind === "workspaceConfig") archive.workspaceConfigs.push(item.value);
      if (item.kind === "history") {
        const previous = history.get(item.value.path) ?? [];
        previous.push(item.value.revisions[0]);
        history.set(item.value.path, previous);
      }
    }
    archive.history = [...history].map(([path, revisions]) => ({ path, revisions }));
    return { ...page, archive };
  });
}
