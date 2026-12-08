import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import { execFile } from "node:child_process";
import { mkdir, mkdtemp, readFile, rename, rm, stat, utimes, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { promisify } from "node:util";
import {
  applyVaultSyncBatch, deleteMemoryDocument, MemoryVaultConflictError, readMemoryDocument,
  readVaultSyncFeed, reconcileMemoryVaults, writeMemoryDocument,
} from "../src/lib/memory-vault";
import { VaultCursorError, vaultJournalRoot, vaultStage, withVaultAccess } from "../src/lib/memory-vault-journal";
import { handleVaultSync } from "../src/lib/native-auth/vault-sync";
import { nativeErrorResponse } from "../src/lib/native-auth/errors";

const temporary = await mkdtemp(path.join(os.tmpdir(), "fusion-vault-journal-"));
const prior = process.env.FUSION_MEMORY_DATA_ROOT;
process.env.FUSION_MEMORY_DATA_ROOT = temporary;
const owner = "fixture-owner-a";
const foreign = "fixture-owner-b";
const hash = (text: string) => createHash("sha256").update(text).digest("hex");
const root = path.join(temporary, hash(owner));
const ledger = vaultJournalRoot(root);
const run = promisify(execFile);

type Feed = Awaited<ReturnType<typeof readVaultSyncFeed>>;
async function allChanges(cursor: string | null = null) {
  const changes: Feed["changes"] = [];
  let page: Feed;
  do {
    page = await readVaultSyncFeed(owner, cursor, 2);
    changes.push(...page.changes);
    cursor = page.cursor;
  } while (page.hasMore);
  return { changes, cursor: page.cursor };
}

async function restart() {
  const storeModule = new URL("../src/lib/memory-vault.ts", import.meta.url).href;
  const program = `import { reconcileMemoryVaults } from ${JSON.stringify(storeModule)}; if (await reconcileMemoryVaults()) process.exitCode = 1;`;
  await run(process.execPath, [
    "--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", "--experimental-strip-types", "--import=./scripts/register-ts-test-loader.mjs",
    "--input-type=module", "-e", program,
  ]);
}

async function testFeedRetention() {
  const ownerId = "fixture-retention-owner";
  const feedRoot = vaultJournalRoot(path.join(temporary, hash(ownerId)));
  const generation = randomUUID();
  const now = Date.now();
  const oldest = now - 31 * 86_400_000;
  const newest = now - 29 * 86_400_000;
  const row = (sequence: number) => path.join(feedRoot, `event-${sequence}.json`);
  const writeEvent = (sequence: number) => writeFile(row(sequence), JSON.stringify({
    kind: "delete", path: "shared/retention.md", revision: null, previousRevision: hash("before"),
    sequence, occurredAt: sequence < 520 ? oldest : newest,
  }));
  await mkdir(feedRoot, { recursive: true });
  await writeFile(path.join(feedRoot, "head.json"), JSON.stringify({ generation, sequence: 521 }));
  await writeFile(row(1), "{");
  await utimes(row(1), oldest / 1_000, oldest / 1_000);
  // Sequence 2 models a missing row ahead of expired events from a prior release.
  for (let sequence = 3; sequence <= 521; sequence += 1) await writeEvent(sequence);

  const issuer = "https://vault-fixture.example.test";
  const endpoint = `${issuer}/api/native/v1/vault-sync`;
  const request = (query: string) => new Request(endpoint + query);
  const expired = await handleVaultSync(request(`?recovery=snapshot&cursor=${generation}:512`), ownerId, issuer);
  assert.equal(expired.status, 409, "An expired cursor must fail even when a time-bounded sweep still has more rows to remove.");
  const body = await expired.json();
  assert.equal(body.error.code, "feed_gap");
  assert.equal(body.error.recovery, "full_resync");
  await assert.rejects(stat(row(1)), { code: "ENOENT" });
  await assert.rejects(stat(row(512)), { code: "ENOENT" });
  await stat(row(513));

  // Interrupted cleanup may leave some expired rows behind after publishing the floor.
  const state = path.join(feedRoot, "retention.json");
  await writeFile(state, JSON.stringify({ generation, retainedAfter: 512, pendingFrom: 510 }));
  await writeEvent(511);
  const storeModule = new URL("../src/lib/memory-vault.ts", import.meta.url).href;
  const program = `import { readVaultSyncFeed } from ${JSON.stringify(storeModule)};
    const result = await readVaultSyncFeed(${JSON.stringify(ownerId)}, ${JSON.stringify(`${generation}:519`)}, 100);
    console.log(JSON.stringify(result));`;
  const { stdout } = await run(process.execPath, [
    "--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", "--experimental-strip-types", "--import=./scripts/register-ts-test-loader.mjs",
    "--input-type=module", "-e", program,
  ]);
  const remaining: Feed = JSON.parse(stdout);
  assert.deepEqual(remaining.changes.map(({ kind, sequence }) => [kind, sequence]), [["delete", 520], ["delete", 521]]);
  assert.equal(remaining.cursor, `${generation}:521`);
  await assert.rejects(stat(row(511)), { code: "ENOENT" });
  await assert.rejects(stat(row(519)), { code: "ENOENT" });
  await stat(row(520));
  assert.deepEqual(JSON.parse(await readFile(state, "utf8")), { generation, retainedAfter: 519 });

  const legacy = await handleVaultSync(request(""), ownerId, issuer).catch(nativeErrorResponse);
  assert.equal(legacy.status, 503);
  assert.equal((await legacy.json()).error.code, "backend_unavailable");
  await assert.rejects(() => readVaultSyncFeed(foreign, remaining.cursor, 10), VaultCursorError);
}

try {
  await mkdir(path.join(root, "shared"), { recursive: true });
  await writeFile(path.join(root, "shared", "preexisting.md"), "older web release");
  const baseline = await allChanges();
  assert.deepEqual(baseline.changes.map(({ kind, path, revision }) => ({ kind, path, revision })), [
    { kind: "create", path: "shared/preexisting.md", revision: hash("older web release") },
  ]);
  let release!: () => void;
  let entered!: () => void;
  const held = withVaultAccess(root, async () => {
    entered();
    await new Promise<void>((resolve) => { release = resolve; });
  });
  await new Promise<void>((resolve) => { entered = resolve; });
  try {
    assert.equal(await Promise.race([
      reconcileMemoryVaults(),
      new Promise<number>((resolve) => setTimeout(() => resolve(-1), 1_000)),
    ]), 0, "Clean startup must not wait for an owner lock.");
  } finally { release(); await held; }
  const original = await writeMemoryDocument(owner, { path: "shared/a.md", content: "base", mode: "create" });
  const writers = await Promise.allSettled(["first writer", "second writer"].map((content) => writeMemoryDocument(owner, {
    path: original.path, content, mode: "overwrite", expectedHash: original.hash,
  })));
  assert.equal(writers.filter(({ status }) => status === "fulfilled").length, 1);
  const winner = await readMemoryDocument(owner, original.path);
  const loser = writers.find((result) => result.status === "rejected");
  assert.ok(loser?.reason instanceof MemoryVaultConflictError);
  assert.ok(loser.reason.conflict);
  assert.equal(loser.reason.conflict.currentRevision, winner.hash);
  assert.equal(loser.reason.conflict.currentContent, winner.content);
  assert.equal(loser.reason.conflict.expectedRevision, original.hash);

  const simultaneous = await applyVaultSyncBatch(owner, [
    { kind: "rename", path: winner.path, toPath: "handoffs/renamed.md", expectedRevision: winner.hash },
    { kind: "write", path: "shared/preexisting.md", content: "stale update", expectedRevision: hash("stale") },
    { kind: "write", path: "shared/other.txt", content: "kept", expectedRevision: null },
    { kind: "write", path: "shared/other.txt/hidden.md", content: "must not strand the batch", expectedRevision: null },
  ]);
  assert.deepEqual(simultaneous.results.map(({ status }) => status), ["applied", "conflict", "applied", "conflict"]);
  assert.equal((await readMemoryDocument(owner, "handoffs/renamed.md")).content, winner.content);
  await assert.rejects(() => readMemoryDocument(owner, winner.path), { code: "ENOENT" });
  const unicode = await applyVaultSyncBatch(owner, [
    { kind: "write", path: "shared/é.md", content: "composed", expectedRevision: null },
    { kind: "write", path: "shared/e\u0301.md", content: "alias", expectedRevision: null },
  ]);
  assert.deepEqual(unicode.results.map(({ status }) => status), ["applied", "conflict"]);
  const folderAlias = await applyVaultSyncBatch(owner, [
    { kind: "write", path: "shared/SharedCase/first.md", content: "one", expectedRevision: null },
    { kind: "write", path: "shared/sharedcase/second.md", content: "two", expectedRevision: null },
  ]);
  assert.deepEqual(folderAlias.results.map(({ status }) => status), ["applied", "conflict"]);
  await assert.rejects(() => applyVaultSyncBatch(owner, [
    { kind: "write", path: "shared/\ud800.md", content: "blocked", expectedRevision: null },
  ]));

  const clock = Date.now;
  const days = 86_400_000;
  try {
    Date.now = () => clock() - 31 * days;
    await deleteMemoryDocument(owner, "handoffs/renamed.md", winner.hash);
  } finally { Date.now = clock; }
  const feed = await allChanges(baseline.cursor);
  assert.ok(feed.changes.some((change) => change.kind === "rename" && change.fromPath === winner.path && change.path === "handoffs/renamed.md"));
  const tombstone = feed.changes.find((change) => change.kind === "delete");
  assert.equal(tombstone?.previousRevision, winner.hash);
  assert.equal(tombstone?.revision, null);
  assert.ok(tombstone && clock() - tombstone.occurredAt >= 30 * days);
  await assert.rejects(() => readVaultSyncFeed(foreign, feed.cursor, 2), VaultCursorError);
  await assert.rejects(() => readMemoryDocument(foreign, "shared/preexisting.md"), { code: "ENOENT" });
  assert.deepEqual((await readVaultSyncFeed(foreign, null, 2)).changes, []);

  const head = JSON.parse(await readFile(path.join(ledger, "head.json"), "utf8"));
  const files = [
    { path: "shared/preexisting.md", before: "older web release", after: "first journal item" },
    { path: "shared/other.txt", before: "kept", after: "second journal item" },
  ];
  const events = files.map(({ path, before, after }) => ({ kind: "update", path, previousRevision: hash(before), revision: hash(after) }));
  const interrupted = { kind: "files", head, files, events, occurredAt: clock() };
  await writeFile(path.join(ledger, "next.json"), JSON.stringify(interrupted));
  await writeFile(path.join(root, "shared", "preexisting.md"), files[0].after);
  await restart();
  await restart();
  for (const file of files) assert.equal((await readMemoryDocument(owner, file.path)).content, file.after);
  assert.deepEqual((await allChanges(feed.cursor)).changes.map(({ sequence, path }) => ({ sequence, path })), [
    { sequence: head.sequence + 1, path: files[0].path },
    { sequence: head.sequence + 2, path: files[1].path },
  ]);
  await assert.rejects(() => readFile(path.join(ledger, "next.json")), { code: "ENOENT" });

  const staged = randomUUID();
  const id = randomUUID();
  const stage = vaultStage(root, staged);
  await mkdir(path.join(stage, "shared"), { recursive: true });
  await writeFile(path.join(stage, "shared", "after.md"), "staged snapshot");
  const nextHead = JSON.parse(await readFile(path.join(ledger, "head.json"), "utf8"));
  await writeFile(path.join(ledger, "next.json"), JSON.stringify({
    kind: "tree", head: nextHead, staged, id, previousTree: true,
    events: [{ kind: "create", path: "shared/after.md", previousRevision: null, revision: hash("staged snapshot") }], occurredAt: clock(),
  }));
  await rename(root, path.join(temporary, `${hash(owner)}.vault-before-${id}`));
  await restart();
  assert.equal((await readMemoryDocument(owner, "shared/after.md")).content, "staged snapshot");
  await testFeedRetention();
  console.log("Vault sync passed concurrent writers, mixed batch, path collisions, pagination, retention gaps, tombstones, two owners and fresh process recovery.");
} finally {
  if (prior === undefined) delete process.env.FUSION_MEMORY_DATA_ROOT;
  else process.env.FUSION_MEMORY_DATA_ROOT = prior;
  await rm(temporary, { recursive: true, force: true });
}
