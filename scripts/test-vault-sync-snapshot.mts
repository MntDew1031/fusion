import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { createHash } from "node:crypto";
import { link, mkdir, mkdtemp, readFile, rm, unlink, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { promisify } from "node:util";
import { z } from "zod";
import { applyVaultSyncBatch, purgeMemoryWorkspaces, readVaultSyncFeed, writeMemoryDocument } from "../src/lib/memory-vault";
import { readVaultCapture, VaultCaptureError } from "../src/lib/memory-vault-capture";
import { VaultFeedGapError, vaultJournalRoot } from "../src/lib/memory-vault-journal";
import { readVaultSyncSnapshot, VaultSnapshotError } from "../src/lib/memory-vault-snapshot";

const temporary = await mkdtemp(path.join(os.tmpdir(), "fusion-vault-snapshot-"));
const prior = process.env.FUSION_MEMORY_DATA_ROOT;
process.env.FUSION_MEMORY_DATA_ROOT = temporary;
const hash = (text: string) => createHash("sha256").update(text).digest("hex");
const owner = "snapshot-owner";
const root = path.join(temporary, hash(owner));
const ledger = vaultJournalRoot(root);
const run = promisify(execFile);
const snapshotError = (code: VaultSnapshotError["code"]) => (error: unknown) => error instanceof VaultSnapshotError && error.code === code;

try {
  const a = await writeMemoryDocument(owner, { path: "shared/a.md", content: "first", mode: "create" });
  const b = await writeMemoryDocument(owner, { path: "shared/b.md", content: "second", mode: "create" });
  await writeMemoryDocument(owner, { path: "workspaces/test/c.md", content: "third", mode: "create" });
  const oldFeed = await readVaultSyncFeed(owner, null, 100);
  await unlink(path.join(ledger, "event-1.json"));
  await assert.rejects(() => readVaultSyncFeed(owner, null, 100), VaultFeedGapError);

  const first = await readVaultSyncSnapshot(owner, null, 1);
  assert.deepEqual(first.notes.map((note) => note.path), ["shared/a.md"]);
  assert.equal(first.cursor, null);
  assert.equal(first.hasMore, true);
  assert.ok(first.nextPageToken);
  await assert.rejects(() => readVaultSyncSnapshot("foreign-owner", first.nextPageToken, 1), snapshotError("snapshot_invalid"));
  await assert.rejects(() => readVaultSyncSnapshot(owner, "../../snapshot.json", 1), snapshotError("snapshot_invalid"));
  const alteredToken = first.nextPageToken.replace(":1:", ":2:");
  assert.notEqual(alteredToken, first.nextPageToken);
  await assert.rejects(() => readVaultSyncSnapshot(owner, alteredToken, 1), snapshotError("snapshot_invalid"));

  await applyVaultSyncBatch(owner, [
    { kind: "write", path: a.path, content: "after capture", expectedRevision: a.hash },
    { kind: "delete", path: b.path, expectedRevision: b.hash },
    { kind: "write", path: "handoffs/new.md", content: "new", expectedRevision: null },
  ]);
  const moduleUrl = new URL("../src/lib/memory-vault-snapshot.ts", import.meta.url).href;
  const program = `import { readVaultSyncSnapshot } from ${JSON.stringify(moduleUrl)}; console.log(JSON.stringify(await readVaultSyncSnapshot(${JSON.stringify(owner)}, ${JSON.stringify(first.nextPageToken)}, 100)));`;
  const abandoned = path.join(ledger, "snapshot.json.pending");
  await writeFile(abandoned, "unpublished capture");
  const restarted = await run(process.execPath, [
    "--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", "--experimental-strip-types", "--import=./scripts/register-ts-test-loader.mjs",
    "--input-type=module", "-e", program,
  ]);
  const last = JSON.parse(restarted.stdout) as Awaited<ReturnType<typeof readVaultSyncSnapshot>>;
  assert.equal(last.snapshotId, first.snapshotId);
  assert.equal(last.cursor, oldFeed.cursor);
  assert.equal(last.hasMore, false);
  assert.equal(last.nextPageToken, null);
  await assert.rejects(() => readFile(abandoned), { code: "ENOENT" });
  assert.deepEqual(last.notes.map((note) => [note.path, note.content]), [["shared/b.md", "second"], ["workspaces/test/c.md", "third"]]);
  const after = await readVaultSyncFeed(owner, last.cursor, 100);
  assert.deepEqual(after.changes.map((change) => change.kind), ["update", "delete", "create"]);
  const tombstone = after.changes.find((change) => change.kind === "delete")!;
  const tombstonePath = path.join(ledger, `event-${tombstone.sequence}.json`);
  const preserved = await readFile(tombstonePath, "utf8");

  const current = await readVaultSyncSnapshot(owner, null, 100);
  assert.equal(current.cursor, after.cursor);
  assert.deepEqual(current.notes.map((note) => note.path), ["handoffs/new.md", "shared/a.md", "workspaces/test/c.md"]);
  assert.equal(await readFile(tombstonePath, "utf8"), preserved);
  await assert.rejects(() => readVaultSyncSnapshot(owner, first.nextPageToken, 100), snapshotError("snapshot_invalid"));
  const expiring = await readVaultSyncSnapshot(owner, null, 1);
  const now = Date.now;
  try {
    Date.now = () => expiring.expiresAt;
    await assert.rejects(() => readVaultSyncSnapshot(owner, expiring.nextPageToken, 100), snapshotError("snapshot_invalid"));
  } finally { Date.now = now; }
  await assert.rejects(() => readFile(path.join(ledger, "snapshot.json")), { code: "ENOENT" });

  const beforePurge = await readVaultSyncSnapshot(owner, null, 1);
  await writeFile(abandoned, "abandoned archived contents");
  await purgeMemoryWorkspaces(owner, ["test"]);
  await assert.rejects(() => readFile(path.join(ledger, "snapshot.json")), { code: "ENOENT" });
  await assert.rejects(() => readFile(abandoned), { code: "ENOENT" });
  await assert.rejects(() => readVaultSyncSnapshot(owner, beforePurge.nextPageToken, 100), snapshotError("snapshot_invalid"));
  const afterPurge = await readVaultSyncSnapshot(owner, null, 100);
  assert.deepEqual(afterPurge.notes.map((note) => note.path), ["handoffs/new.md", "shared/a.md"]);
  assert.deepEqual((await readVaultSyncFeed(owner, after.cursor, 100)).changes.map((change) => [change.kind, change.path]), [["delete", "workspaces/test/c.md"]]);
  await assert.rejects(() => readVaultSyncFeed(owner, null, 100), VaultFeedGapError);

  for (const corrupt of ["{", JSON.stringify({ sequence: 1, kind: "delete" })]) {
    await writeFile(path.join(ledger, "event-1.json"), corrupt);
    await assert.rejects(() => readVaultSyncFeed(owner, null, 100), VaultFeedGapError);
  }
  const empty = await readVaultSyncSnapshot("empty-owner", null, 100);
  assert.deepEqual(empty.notes, []);
  assert.equal(empty.hasMore, false);
  assert.ok(empty.cursor);
  assert.deepEqual((await readVaultSyncFeed("empty-owner", empty.cursor, 100)).changes, []);

  const manyRoot = path.join(temporary, hash("large-vault"), "shared");
  const manyCount = 2501;
  await mkdir(manyRoot, { recursive: true });
  for (let start = 0; start < manyCount; start += 100) {
    await Promise.all(Array.from({ length: Math.min(100, manyCount - start) }, (_, offset) => {
      const number = (start + offset).toString().padStart(5, "0");
      return writeFile(path.join(manyRoot, `${number}.md`), `note ${number}`);
    }));
  }
  let manyToken: string | null = null;
  let seen = 0;
  let manyId: string | undefined;
  do {
    const page = await readVaultSyncSnapshot("large-vault", manyToken, 100);
    manyId ??= page.snapshotId;
    assert.equal(page.snapshotId, manyId);
    assert.equal(page.notes.length, Math.min(100, manyCount - seen));
    assert.ok(Buffer.byteLength(JSON.stringify(page)) <= 1_000_000);
    for (const note of page.notes) {
      const number = (seen++).toString().padStart(5, "0");
      assert.equal(note.path, `shared/${number}.md`);
      assert.equal(note.content, `note ${number}`);
      assert.equal(note.revision, hash(note.content));
    }
    assert.equal(page.cursor === null, page.hasMore);
    if (page.cursor) assert.deepEqual((await readVaultSyncFeed("large-vault", page.cursor, 100)).changes, []);
    manyToken = page.nextPageToken;
  } while (manyToken);
  assert.equal(seen, manyCount);
  const badRoot = path.join(temporary, hash("too-large"), "shared");
  await mkdir(badRoot, { recursive: true });
  await writeFile(path.join(badRoot, "large.md"), "x".repeat(100_001));
  await assert.rejects(() => readVaultSyncSnapshot("too-large", null, 100), snapshotError("snapshot_unavailable"));
  const linkedRoot = path.join(temporary, hash("linked-note"), "shared");
  await mkdir(linkedRoot, { recursive: true });
  await writeFile(path.join(linkedRoot, "note.md"), "fixture hard link");
  await link(path.join(linkedRoot, "note.md"), path.join(linkedRoot, "alias.md"));
  await assert.rejects(() => readVaultSyncSnapshot("linked-note", null, 100), snapshotError("snapshot_unavailable"));

  const byteRoot = path.join(temporary, hash("byte-pages"), "shared");
  await mkdir(byteRoot, { recursive: true });
  await Promise.all(Array.from({ length: 3 }, (_, index) => writeFile(path.join(byteRoot, `${index}.md`), "\u0000".repeat(100_000))));
  const bytePage = await readVaultSyncSnapshot("byte-pages", null, 100);
  assert.equal(bytePage.notes.length, 1, "Escaped JSON bytes, not character count, bound each page.");
  assert.ok(Buffer.byteLength(JSON.stringify(bytePage)) <= 1_000_000);
  assert.equal(bytePage.cursor, null);
  const boundedLedger = vaultJournalRoot(path.join(temporary, hash("bounded-capture")));
  let rows = ["small", "next"];
  const readBounded = (token: string | null) => readVaultCapture(boundedLedger, "snapshot", token, 1, {
    row: z.string(), metadata: z.null(), maxRows: 2, maxBytes: 100,
    async capture(append) {
      for (const row of rows) await append(row);
      return { cursor: "00000000-0000-4000-8000-000000000000:0", metadata: null };
    },
  });
  const bounded = await readBounded(null);
  for (const oversized of [["small", "\u0000".repeat(20)], ["a", "b", "c"]]) {
    rows = oversized;
    await assert.rejects(() => readBounded(null), (error) => error instanceof VaultCaptureError && error.code === "capture_limit");
    assert.equal((await readBounded(bounded.nextPageToken)).snapshotId, bounded.snapshotId,
      "An oversized capture must preserve the previously verified snapshot.");
  }
  await writeFile(path.join(vaultJournalRoot(path.dirname(byteRoot)), "snapshot.json"), "{");
  await assert.rejects(() => readVaultSyncSnapshot("byte-pages", bytePage.nextPageToken, 100), snapshotError("snapshot_invalid"));
  console.log("Vault snapshots passed missing/corrupt feed repair, immutable pagination across restart and writes, owner isolation, signed tokens, purge, TTL, 2,501 notes, unsafe files and JSON byte bounds.");
} finally {
  if (prior === undefined) delete process.env.FUSION_MEMORY_DATA_ROOT;
  else process.env.FUSION_MEMORY_DATA_ROOT = prior;
  const resolvedTemporary = path.resolve(temporary);
  assert.ok(resolvedTemporary.startsWith(path.resolve(os.tmpdir()) + path.sep));
  assert.ok(path.basename(resolvedTemporary).startsWith("fusion-vault-snapshot-"));
  await rm(resolvedTemporary, { recursive: true, force: true });
}
