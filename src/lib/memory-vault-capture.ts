import "server-only";

import { createHmac, randomBytes, randomUUID, timingSafeEqual } from "node:crypto";
import { constants, type Dirent } from "node:fs";
import { lstat, open, opendir, rename, unlink, type FileHandle } from "node:fs/promises";
import { z } from "zod";
import { safeVaultTarget, syncDirectory } from "@/lib/memory-vault-journal";
import { memoryVaultPathSchema } from "@/lib/memory-vault-types";

export const MAX_VAULT_CAPTURE_NOTES = 10_000;
export const MAX_VAULT_CAPTURE_BYTES = 256_000_000;
const MAX_TREE_ENTRIES = 40_000;
const MAX_PAGE_BYTES = 1_000_000;
const PAGE_ENVELOPE_BYTES = 8_192;
const MAX_HEADER_BYTES = 4_096;
const CAPTURE_TTL = 15 * 60_000;
const MAGIC = "FVC1";
const FOOTER_BYTES = 8;
const INDEX_ENTRY_BYTES = 4;
const tokenPattern = /^([a-f0-9-]{36}):([1-9][0-9]{0,5}):([a-f0-9]{32})$/;
const headerFields = {
  snapshotId: z.string().uuid(),
  capturedAt: z.number().int().nonnegative(),
  expiresAt: z.number().int().nonnegative(),
  cursor: z.string().regex(/^[0-9a-f-]{36}:(0|[1-9][0-9]{0,15})$/),
  key: z.string().regex(/^[a-f0-9]{64}$/),
};
type CaptureHeader = z.infer<z.ZodObject<typeof headerFields>>;
type CaptureOptions<Row, Metadata> = {
  row: z.ZodType<Row>;
  metadata: z.ZodType<Metadata>;
  maxRows: number;
  maxBytes: number;
  capture: (append: (row: Row) => Promise<void>) => Promise<{ cursor: string; metadata: Metadata }>;
};
const captureHeaderSchema = <Row, Metadata>(options: CaptureOptions<Row, Metadata>) => z.object({
  ...headerFields, rows: z.number().int().min(0).max(options.maxRows), metadata: options.metadata,
}).strict();

export class VaultCaptureError extends Error {
  readonly code: "capture_invalid" | "capture_limit" | "capture_unavailable";
  constructor(code: VaultCaptureError["code"], message: string) {
    super(message);
    this.code = code;
  }
}

const invalid = () => new VaultCaptureError("capture_invalid", "This Memory Vault capture is invalid or expired. Start a new capture.");
const tooLarge = () => new VaultCaptureError("capture_limit", "This Memory Vault capture exceeds its size limit.");
const unsafe = () => new VaultCaptureError("capture_unavailable", "The complete Memory Vault capture could not be read safely.");
const missing = (error: unknown) => (error as NodeJS.ErrnoException).code === "ENOENT";

export async function walkVaultCaptureTree(root: string, visit: (relative: string, entry: Dirent) => Promise<void>) {
  let count = 0;
  async function walk(relative: string, optional = false) {
    const target = await safeVaultTarget(root, relative);
    let stat;
    try { stat = await lstat(target); }
    catch (error) { if (optional && missing(error)) return; throw error; }
    if (!stat.isDirectory()) throw unsafe();
    const entries: { entry: Dirent; sortKey: string }[] = [];
    for await (const entry of await opendir(target)) {
      if (++count > MAX_TREE_ENTRIES) throw tooLarge();
      if (entry.name.toLowerCase() === ".fusion") continue;
      if (entry.isSymbolicLink()) throw unsafe();
      entries.push({ entry, sortKey: entry.isDirectory() ? entry.name + "/" : entry.name });
    }
    entries.sort((a, b) => a.sortKey < b.sortKey ? -1 : a.sortKey > b.sortKey ? 1 : 0);
    for (const { entry } of entries) {
      const child = relative + "/" + entry.name;
      if (entry.isDirectory() && child.length > 240) throw unsafe();
      await visit(child, entry);
      if (entry.isDirectory()) await walk(child);
    }
  }
  for (const namespace of ["handoffs", "shared", "workspaces"]) await walk(namespace, true);
}

export function isVaultCaptureNote(relative: string, entry: Dirent) {
  if (entry.isDirectory() || !/\.(md|txt|json|ya?ml)$/i.test(entry.name)) return false;
  const parsed = memoryVaultPathSchema.safeParse(relative);
  if (!entry.isFile() || !parsed.success || parsed.data !== relative) throw unsafe();
  return true;
}

async function removeCaptureFile(target: string) {
  try { await unlink(target); }
  catch (error) { if (!missing(error)) throw error; }
}

function pageMac(header: CaptureHeader, kind: string, offset: number) {
  return createHmac("sha256", Buffer.from(header.key, "hex"))
    .update(`${kind}:${header.snapshotId}:${offset}`).digest().subarray(0, 16);
}

async function readAt(handle: FileHandle, offset: number, length: number) {
  if (offset < 0 || length < 0) throw invalid();
  const buffer = Buffer.alloc(length);
  let read = 0;
  while (read < length) {
    const { bytesRead } = await handle.read(buffer, read, length - read, offset + read);
    if (bytesRead === 0) throw invalid();
    read += bytesRead;
  }
  return buffer;
}

const decoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });
function parseStored<T>(schema: z.ZodType<T>, buffer: Buffer) {
  try { return schema.parse(JSON.parse(decoder.decode(buffer))); }
  catch { throw invalid(); }
}

async function stageCapture<Row, Metadata>(
  ledger: string, target: string, pending: string, options: CaptureOptions<Row, Metadata>,
) {
  const offsets = [0];
  const handle = await open(pending, "wx", 0o600);
  try {
    try {
      const { cursor, metadata: rawMetadata } = await options.capture(async (row) => {
        const data = Buffer.from(JSON.stringify(options.row.parse(row)));
        const end = offsets.at(-1)! + data.length;
        if (offsets.length > options.maxRows || end > options.maxBytes || data.length + 1 > MAX_PAGE_BYTES - PAGE_ENVELOPE_BYTES) throw tooLarge();
        await handle.writeFile(data);
        offsets.push(end);
      });
      const capturedAt = Date.now();
      const header = Buffer.from(JSON.stringify(captureHeaderSchema(options).parse({
        snapshotId: randomUUID(), capturedAt, expiresAt: capturedAt + CAPTURE_TTL, cursor,
        key: randomBytes(32).toString("hex"), rows: offsets.length - 1, metadata: rawMetadata,
      })));
      if (header.length > MAX_HEADER_BYTES) throw tooLarge();
      const index = Buffer.alloc(offsets.length * INDEX_ENTRY_BYTES);
      for (const [row, offset] of offsets.entries()) index.writeUInt32LE(offset, row * INDEX_ENTRY_BYTES);
      const footer = Buffer.alloc(FOOTER_BYTES);
      footer.writeUInt32LE(header.length);
      footer.write(MAGIC, INDEX_ENTRY_BYTES, "ascii");
      // The fixed footer locates the small header and row index without reading staged note contents.
      await handle.writeFile(index);
      await handle.writeFile(header);
      await handle.writeFile(footer);
      await handle.sync();
    } finally { await handle.close(); }
    await rename(pending, target);
    await syncDirectory(ledger);
  } finally { await removeCaptureFile(pending); }
}

export async function readVaultCapture<Row, Metadata>(
  ledger: string, kind: "snapshot" | "archive", pageToken: string | null, limit: number,
  options: CaptureOptions<Row, Metadata>,
) {
  if (!Number.isInteger(limit) || limit < 1 || limit > 100) throw invalid();
  const token = pageToken === null ? null : tokenPattern.exec(pageToken);
  if (pageToken !== null && !token) throw invalid();
  const target = await safeVaultTarget(ledger, `${kind}.json`, token === null);
  const pending = await safeVaultTarget(ledger, `${kind}.json.pending`);
  // A terminated writer can leave only this one unpublished file per capture kind.
  await removeCaptureFile(pending);
  if (!token) await stageCapture(ledger, target, pending, options);
  let stat;
  try { stat = await lstat(target); }
  catch (error) { if (missing(error)) throw invalid(); throw error; }
  if (!stat.isFile() || stat.nlink !== 1 || stat.size > options.maxBytes + (options.maxRows + 1) * INDEX_ENTRY_BYTES + MAX_HEADER_BYTES + FOOTER_BYTES) throw invalid();
  const handle = await open(target, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0));
  let expired = false;
  try {
    const actual = await handle.stat();
    if (!actual.isFile() || actual.nlink !== 1 || actual.ino !== stat.ino || actual.dev !== stat.dev || actual.size !== stat.size) throw invalid();
    const footer = await readAt(handle, stat.size - FOOTER_BYTES, FOOTER_BYTES);
    const headerLength = footer.readUInt32LE();
    if (footer.toString("ascii", INDEX_ENTRY_BYTES) !== MAGIC || !headerLength || headerLength > MAX_HEADER_BYTES) throw invalid();
    const headerOffset = stat.size - FOOTER_BYTES - headerLength;
    const header = parseStored(captureHeaderSchema(options), await readAt(handle, headerOffset, headerLength));
    const offset = token ? Number(token[2]) : 0;
    if (token && (token[1] !== header.snapshotId || offset >= header.rows || !timingSafeEqual(Buffer.from(token[3], "hex"), pageMac(header, kind, offset)))) throw invalid();
    if (header.expiresAt <= Date.now()) { expired = true; throw invalid(); }
    const index = headerOffset - (header.rows + 1) * INDEX_ENTRY_BYTES;
    if (index < 0 || index > options.maxBytes) throw invalid();
    const length = Math.min(limit, header.rows - offset);
    const boundaries = await readAt(handle, index + offset * INDEX_ENTRY_BYTES, (length + 1) * INDEX_ENTRY_BYTES);
    const first = boundaries.readUInt32LE();
    if (first > index || (offset === 0 && first !== 0)) throw invalid();
    let size = 0;
    let count = 0;
    for (; count < length; count++) {
      const next = boundaries.readUInt32LE((count + 1) * INDEX_ENTRY_BYTES);
      if (next <= first + size || next > index) throw invalid();
      const dataSize = next - first;
      if (dataSize + count + 1 > MAX_PAGE_BYTES - PAGE_ENVELOPE_BYTES) break;
      size = dataSize;
    }
    if ((length > 0 && count === 0) || (offset + count === header.rows && first + size !== index)) throw invalid();
    const data = await readAt(handle, first, size);
    const items = Array.from({ length: count }, (_, row) => parseStored(options.row, data.subarray(
      boundaries.readUInt32LE(row * INDEX_ENTRY_BYTES) - first,
      boundaries.readUInt32LE((row + 1) * INDEX_ENTRY_BYTES) - first,
    )));
    const next = offset + count;
    const hasMore = next < header.rows;
    return {
      snapshotId: header.snapshotId, capturedAt: header.capturedAt, expiresAt: header.expiresAt, items,
      metadata: header.metadata, hasMore,
      nextPageToken: hasMore ? `${header.snapshotId}:${next}:${pageMac(header, kind, next).toString("hex")}` : null,
      cursor: hasMore ? null : header.cursor,
    };
  } finally {
    await handle.close();
    if (expired) { await removeCaptureFile(target); await syncDirectory(ledger); }
  }
}
