import assert from "node:assert/strict";
import { mkdtemp, mkdir, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import {
  createMemoryDirectory, memoryVaultOwnerRoot, updateMemoryVaultConfig, writeMemoryDocument,
} from "../src/lib/memory-vault";
import { exportMemoryVault, portableMemoryVaultSchema, type PortableMemoryVault } from "../src/lib/memory-vault-portability";
import { handleVaultSync } from "../src/lib/native-auth/vault-sync";

const root = await mkdtemp(path.join(tmpdir(), "fusion-vault-archive-"));
process.env.FUSION_MEMORY_DATA_ROOT = root;
const issuer = "https://archive-fixture.example.test";
const endpoint = issuer + "/api/native/v1/vault-sync";
const owner = "fixture-archive-owner";
const second = "fixture-archive-other";
const large = "fixture-archive-large";

async function read(ownerId: string, query = "?archive=1") {
  const response = await handleVaultSync(new Request(endpoint + query), ownerId, issuer);
  return { status: response.status, body: await response.json() };
}
const continuation = (token: string, limit: number) => "?archive=1&limit=" + limit + "&pageToken=" + encodeURIComponent(token);

try {
  await createMemoryDirectory(owner, "handoffs/empty");
  await createMemoryDirectory(owner, "workspaces/browser-browser/empty");
  const currentPath = "shared/review.md";
  const earlier = await writeMemoryDocument(owner, { path: currentPath, content: "Earlier", mode: "create" });
  const previous = await writeMemoryDocument(owner, { path: currentPath, content: "Previous", mode: "overwrite", expectedHash: earlier.hash });
  const current = await writeMemoryDocument(owner, { path: currentPath, content: "Current", mode: "overwrite", expectedHash: previous.hash });
  await updateMemoryVaultConfig(owner, "browser-browser", (previous) => ({
    ...previous, defaultWriteFolder: "workspaces/browser-browser/empty", selectedPaths: [currentPath], serverSelection: "all",
  }));
  await writeMemoryDocument(second, { path: "shared/other.md", content: "Foreign fixture", mode: "create" });
  const expected = await exportMemoryVault(owner, { includeHistory: true });
  const first = await read(owner, "?archive=1&limit=1");
  assert.equal(first.status, 200);
  assert.equal(first.body.hasMore, true);
  const firstToken = first.body.nextPageToken;
  assert.equal((await read(second, continuation(firstToken, 1))).body.error.code, "archive_invalid");
  assert.equal((await read(owner, continuation(firstToken.replace(/:[1-9]\d*:/, ":999:"), 1))).body.error.code, "archive_invalid");
  assert.equal((await read(owner, "?snapshot=1&pageToken=" + encodeURIComponent(firstToken))).body.error.code, "snapshot_invalid");

  await writeMemoryDocument(owner, { path: currentPath, content: "After capture", mode: "overwrite", expectedHash: current.hash });
  const merged: PortableMemoryVault = { ...first.body.archive, directories: [], documents: [], workspaceConfigs: [], history: [] };
  let page = first.body;
  for (;;) {
    assert.equal(page.snapshotId, first.body.snapshotId);
    assert.equal(page.archive.exportedAt, first.body.archive.exportedAt);
    assert.deepEqual(page.archive.stats, expected.stats);
    merged.directories.push(...page.archive.directories);
    merged.documents.push(...page.archive.documents);
    merged.workspaceConfigs.push(...page.archive.workspaceConfigs);
    for (const group of page.archive.history) {
      const prior = merged.history!.find((entry) => entry.path === group.path);
      if (prior) prior.revisions.push(...group.revisions);
      else merged.history!.push(group);
    }
    if (!page.hasMore) break;
    assert.equal(page.cursor, null);
    const next = await read(owner, continuation(page.nextPageToken, 1));
    assert.equal(next.status, 200);
    page = next.body;
  }
  portableMemoryVaultSchema.parse(merged);
  merged.history![0].revisions.sort((first, second) => second.createdAt - first.createdAt);
  assert.deepEqual(merged, { ...expected, exportedAt: merged.exportedAt });
  assert.equal("serverSelection" in merged.workspaceConfigs[0].config, false);
  assert.deepEqual((await read(owner, "?recovery=snapshot&cursor=" + encodeURIComponent(page.cursor))).body.changes.map(
    ({ kind, path }: { kind: string; path: string }) => [kind, path],
  ), [["update", currentPath]]);
  const dateNow = Date.now;
  try {
    Date.now = () => first.body.expiresAt;
    assert.equal((await read(owner, continuation(firstToken, 1))).body.error.code, "archive_invalid");
  } finally { Date.now = dateNow; }
  const configPath = path.join(memoryVaultOwnerRoot(owner), ".fusion", "workspaces", "browser-browser.json");
  await writeFile(configPath, "{");
  const unsafe = await read(owner);
  assert.equal(unsafe.status, 503);
  assert.equal(unsafe.body.error.code, "archive_unavailable");
  await writeFile(configPath, " ".repeat(32_001));
  const oversized = await read(owner);
  assert.equal(oversized.status, 413);
  assert.equal(oversized.body.error.code, "archive_limit");
  await updateMemoryVaultConfig(second, "browser-browser", (prior) => ({ ...prior, selectedPaths: ["shared/other.md"] }));
  const linkedOwner = "fixture-archive-linked";
  const linkedRoot = path.join(memoryVaultOwnerRoot(linkedOwner), ".fusion");
  await mkdir(linkedRoot, { recursive: true });
  await symlink(path.join(memoryVaultOwnerRoot(second), ".fusion", "workspaces"), path.join(linkedRoot, "workspaces"),
    process.platform === "win32" ? "junction" : "dir");
  const linked = await read(linkedOwner);
  assert.equal(linked.status, 503);
  assert.equal(linked.body.error.code, "archive_unavailable");
  await updateMemoryVaultConfig(second, "browser-browser", (prior) => ({
    ...prior, selectedPaths: ["shared/.fusion-native-vault/hidden.md"],
  }));
  assert.equal((await read(second)).body.error.code, "archive_unavailable");
  const unportable = "fixture-archive-byte-path";
  const longPath = path.join(memoryVaultOwnerRoot(unportable), "shared");
  await mkdir(longPath, { recursive: true });
  await writeFile(path.join(longPath, "é".repeat(120) + ".md"), "Long UTF-8 path fixture.");
  assert.equal((await read(unportable)).body.error.code, "archive_unavailable");

  const noteCount = 2_501;
  const largeFolder = path.join(memoryVaultOwnerRoot(large), "shared");
  await mkdir(largeFolder, { recursive: true });
  const escaped = "\u0001".repeat(100_000);
  for (let index = 0; index < noteCount; index++) {
    await writeFile(path.join(largeFolder, `note-${String(index).padStart(4, "0")}.md`), index < 3 ? escaped : `fixture ${index}`);
  }
  const seen = new Set<string>();
  let totalPages = 0;
  let next = await read(large, "?archive=1&limit=100");
  const captureId = next.body.snapshotId;
  for (;;) {
    assert.equal(next.status, 200);
    assert.equal(next.body.snapshotId, captureId);
    assert.equal(next.body.archive.stats.documents, noteCount);
    assert.ok(Buffer.byteLength(JSON.stringify(next.body)) <= 1_000_000);
    for (const note of next.body.archive.documents) {
      assert.ok(!seen.has(note.path));
      seen.add(note.path);
    }
    totalPages++;
    if (!next.body.hasMore) break;
    assert.ok(totalPages < 40);
    next = await read(large, continuation(next.body.nextPageToken, 100));
  }
  assert.equal(seen.size, noteCount);
  assert.deepEqual((await read(large, "?recovery=snapshot&cursor=" + encodeURIComponent(next.body.cursor))).body.changes, []);
  console.log("Native archive passed portable reconstruction, frozen pages, all 2,501 notes, exact page bytes, fresh feed, owner isolation, tamper, expiry, and typed failures.");
} finally { await rm(root, { force: true, recursive: true, maxRetries: 3 }); }
