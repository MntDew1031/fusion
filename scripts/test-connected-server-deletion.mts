import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { createHash } from "node:crypto";
import { link, mkdir, mkdtemp, readFile, readdir, rm, unlink, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { promisify } from "node:util";

const temporary = path.resolve(os.tmpdir());
const root = await mkdtemp(path.join(temporary, "fusion-workspace-deletion-"));
assert.equal(path.dirname(root), temporary);
process.env.FUSION_MEMORY_DATA_ROOT = path.join(root, "memory");
process.env.FUSION_CONNECTION_DATA_ROOT = path.join(root, "connections");
process.env.FUSION_CONNECTION_SECRET = "synthetic-workspace-deletion-key";
process.env.FUSION_ENCRYPTION_KEY_ID = "test";
delete process.env.FUSION_ENCRYPTION_PREVIOUS_KEYS;
delete process.env.WORKOS_COOKIE_PASSWORD;
delete process.env.FUSION_WORKSPACE_ROOT;

try {
  const { readConnectedServers, mutateConnectedServers, exportConnectedServerNotes, connectedServerMutationSchema,
    ConnectedServerChangedError, ConnectedServerUnavailableError } = await import("../src/lib/connected-servers");
  const { writeMemoryDocument, readMemoryDocument, deleteMemoryDocument, listMemoryDocuments, listMemoryVaultConfigs, readMemoryVaultConfig,
    writeMemoryVaultConfig, withMemoryVaultOwner, readVaultSyncFeed, memoryVaultStateToken, applyPortableMemoryVaultImport, undoPortableMemoryVaultImport } = await import("../src/lib/memory-vault");
  const { saveServerConnection } = await import("../src/lib/server-connections");
  const owner = "fixture-deletion-owner";
  const other = "fixture-other-owner";
  const key = "server-ssh-11111111-1111-4111-8111-111111111111";
  const nested = `${key}-project`;
  const configOnly = `${key}-configonly`;
  const note = `workspaces/${key}/brief.md`;
  const removed = `workspaces/${key}/removed.md`;
  const shared = "shared/keep.md";
  const local = { host: "fixture.example", canAddServer: false };
  for (const target of [owner, other]) {
    for (const file of [note, removed, `workspaces/${nested}/nested.md`, shared, `workspaces/${key}-unrelatedx/child.md`, "workspaces/unrelated/keep.md"]) {
      await writeMemoryDocument(target, { path: file, content: `${target}: ${file}`, mode: "create" });
    }
  }
  const deleted = await readMemoryDocument(owner, removed);
  await deleteMemoryDocument(owner, removed, deleted.hash);
  await writeMemoryVaultConfig(owner, "browser-browser", { version: 1, includeShared: true, selectedPaths: [], defaultWriteFolder: `workspaces/${nested}` });
  await writeMemoryVaultConfig(owner, configOnly, { version: 1, includeShared: true, selectedPaths: [] });
  const snapshot = () => readConnectedServers(owner, "browser-browser", local);
  const row = (await snapshot()).servers.find((server) => server.kind === "archived" && server.memoryCount === 3)!;
  assert.ok(row?.deleteState);
  const deletion = (expectedState = row.deleteState!) => ({ action: "delete" as const, id: row.id, confirmation: "DELETE" as const, expectedState });
  assert.equal(connectedServerMutationSchema.safeParse({ ...deletion(), confirmation: "delete" }).success, false);
  assert.equal(connectedServerMutationSchema.safeParse({ ...deletion(), id: "../escape" }).success, false);
  await assert.rejects(mutateConnectedServers(other, "browser-browser", deletion()));
  await assert.rejects(mutateConnectedServers(owner, key, deletion()));
  await assert.rejects(mutateConnectedServers(owner, "browser-browser", deletion(), row.id));
  await assert.rejects(mutateConnectedServers(owner, "browser-browser", { ...deletion(), id: (await snapshot()).servers[0].id }));
  const archive = await exportConnectedServerNotes(owner, row.id);
  assert.equal(archive.documents.length, 3);
  assert.ok(archive.documents.every((doc) => !doc.path.includes(key)));
  assert.ok(!archive.documents.some((doc) => doc.path === shared || doc.content.includes(other)));
  await mutateConnectedServers(owner, "browser-browser", { action: "restore", id: row.id });
  assert.equal((await snapshot()).servers.find((server) => server.id === row.id)?.deleteState, undefined);
  await assert.rejects(mutateConnectedServers(owner, "browser-browser", deletion()));
  await mutateConnectedServers(owner, "browser-browser", { action: "archive", id: row.id });
  await assert.rejects(mutateConnectedServers(owner, "browser-browser", deletion()), /changed/);
  const live = await saveServerConnection(owner, { label: "Live", host: "fixture.example", port: 22, username: "fixture", rootPath: "/fixture", authType: "privateKey", privateKey: "fixture-secret", fingerprint: "fixture" });
  const liveRow = (await snapshot()).servers.find((server) => server.kind === "ssh")!;
  await mutateConnectedServers(owner, "browser-browser", { action: "archive", id: liveRow.id });
  assert.equal((await snapshot()).servers.find((server) => server.id === liveRow.id)?.deleteState, undefined);
  await assert.rejects(mutateConnectedServers(owner, "browser-browser", { ...deletion(), id: liveRow.id }));
  assert.ok(live.id);

  // A migration backup must not preserve deleted workspace content or revive it on undo.
  const checkpoint = await applyPortableMemoryVaultImport(owner, { directories: [], documents: [], workspaceConfigs: [], history: [], expectedHashes: {} }, { checkpoint: true });
  const beforeOther = await listMemoryDocuments(other);
  const ownerHash = createHash("sha256").update(owner).digest("hex");
  const ownerTree = path.join(process.env.FUSION_MEMORY_DATA_ROOT!, ownerHash);
  const { scrubMemoryWorkspaceTree } = await import("../src/lib/memory-vault-workspace-purge");
  await assert.rejects(scrubMemoryWorkspaceTree(ownerTree, ["../escape"]));
  await assert.rejects(scrubMemoryWorkspaceTree(ownerTree, ["BROWSER-BROWSER"]));
  const alias = path.join(ownerTree, "shared", "alias.md");
  await link(path.join(ownerTree, ...note.split("/")), alias);
  await assert.rejects(scrubMemoryWorkspaceTree(ownerTree, [key]), /unsafe/);
  await unlink(alias);
  assert.ok((await readMemoryDocument(owner, note)).content);
  const hidden = path.join(ownerTree, "workspaces", key, "unlisted.bin");
  await writeFile(hidden, "Unlisted fixture data");
  await assert.rejects(exportConnectedServerNotes(owner, row.id), /cannot be safely/);
  await assert.rejects(mutateConnectedServers(owner, "browser-browser", deletion(await memoryVaultStateToken(owner))), /cannot be safely/);
  await unlink(hidden);
  const beforeFeed = await readVaultSyncFeed(owner, null, 100);
  const currentState = await memoryVaultStateToken(owner);
  let release!: () => void;
  let entered!: () => void;
  const ready = new Promise<void>((resolve) => { entered = resolve; });
  const lock = withMemoryVaultOwner(owner, async () => {
    entered();
    await new Promise<void>((resolve) => { release = resolve; });
    await writeMemoryDocument(owner, { path: note, content: "Concurrent update", mode: "overwrite", expectedHash: (await readMemoryDocument(owner, note)).hash });
  });
  await ready;
  const staleDeletion = mutateConnectedServers(owner, "browser-browser", deletion(currentState));
  release();
  await lock;
  await assert.rejects(staleDeletion, /changed/);
  assert.equal((await readMemoryDocument(owner, note)).content, "Concurrent update");
  const fresh = (await snapshot()).servers.find((server) => server.id === row.id)!;
  assert.ok(checkpoint.checkpointId);
  const backup = (await readdir(process.env.FUSION_MEMORY_DATA_ROOT!)).find((name) => name.startsWith(`${ownerHash}.vault-before-`));
  assert.ok(backup);
  const backupConfigs = path.join(process.env.FUSION_MEMORY_DATA_ROOT!, backup, ".fusion", "workspaces");
  await mkdir(backupConfigs, { recursive: true });
  const corruptConfig = path.join(backupConfigs, "unsafe-fixture.json");
  await writeFile(corruptConfig, "{");
  await assert.rejects(mutateConnectedServers(owner, "browser-browser", deletion(fresh.deleteState!)));
  assert.equal((await readMemoryDocument(owner, note)).content, "Concurrent update");
  assert.equal(await memoryVaultStateToken(owner), fresh.deleteState);
  await unlink(corruptConfig);
  const { readVaultSyncArchive } = await import("../src/lib/memory-vault-archive-export");
  const { VaultCaptureError } = await import("../src/lib/memory-vault-capture");
  const oldArchive = await readVaultSyncArchive(owner, null, 1);
  assert.ok(oldArchive.nextPageToken);
  const confirmedDelete = deletion(fresh.deleteState!);
  await Promise.all([
    mutateConnectedServers(owner, "browser-browser", confirmedDelete),
    mutateConnectedServers(owner, "browser-browser", confirmedDelete),
  ]);
  await assert.rejects(readVaultSyncArchive(owner, oldArchive.nextPageToken, 1),
    (error) => error instanceof VaultCaptureError && error.code === "capture_invalid");
  assert.ok(!(await snapshot()).servers.some((server) => server.id === row.id));
  assert.deepEqual(await listMemoryDocuments(other), beforeOther);
  assert.deepEqual((await listMemoryDocuments(owner)).map((doc) => doc.path).sort(), [shared, "workspaces/unrelated/keep.md"]);
  assert.equal((await readMemoryVaultConfig(owner, "browser-browser")).defaultWriteFolder, undefined);
  assert.ok(!(await listMemoryVaultConfigs(owner)).some(({ workspaceKey }) => [key, configOnly].includes(workspaceKey)));
  const afterFeed = await readVaultSyncFeed(owner, beforeFeed.cursor, 100);
  assert.equal(afterFeed.changes.filter((event) => event.kind === "delete").length, 3);
  const afterDeleteState = await memoryVaultStateToken(owner);
  const serverModule = new URL("../src/lib/connected-servers.ts", import.meta.url).href;
  const replay = `import { mutateConnectedServers } from ${JSON.stringify(serverModule)};
    await mutateConnectedServers(${JSON.stringify(owner)}, "browser-browser", ${JSON.stringify(confirmedDelete)});`;
  await promisify(execFile)(process.execPath, ["--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", "--experimental-strip-types",
    "--import=./scripts/register-ts-test-loader.mjs", "--input-type=module", "-e", replay]);
  assert.equal(await memoryVaultStateToken(owner), afterDeleteState);
  assert.deepEqual(await readVaultSyncFeed(owner, afterFeed.cursor, 100), { changes: [], cursor: afterFeed.cursor, hasMore: false });
  await assert.rejects(mutateConnectedServers(other, "browser-browser", confirmedDelete), ConnectedServerUnavailableError);
  await assert.rejects(mutateConnectedServers(owner, "browser-browser", deletion()), ConnectedServerUnavailableError);
  await assert.rejects(mutateConnectedServers(owner, "server-mounted", confirmedDelete), ConnectedServerUnavailableError);
  if (checkpoint.checkpointId) await assert.rejects(undoPortableMemoryVaultImport(owner, checkpoint.checkpointId));
  const trees = (await readdir(process.env.FUSION_MEMORY_DATA_ROOT!)).filter((name) => name === ownerHash || name.startsWith(`${ownerHash}.vault-before-`));
  for (const tree of trees) {
    const directory = path.join(process.env.FUSION_MEMORY_DATA_ROOT!, tree);
    const entries = await readdir(directory, { recursive: true, withFileTypes: true });
    for (const entry of entries) {
      if (!entry.isFile()) continue;
      const content = await readFile(path.join(entry.parentPath, entry.name), "utf8");
      assert.ok(!content.includes(`${owner}: ${removed}`), "Deleted-note history remains in a retained tree");
    }
    assert.ok(!entries.some((entry) => [key, nested, `${configOnly}.json`].includes(entry.name)));
  }
  await writeMemoryVaultConfig(owner, key, { version: 1, includeShared: true, selectedPaths: [] });
  await assert.rejects(mutateConnectedServers(owner, "browser-browser", confirmedDelete), ConnectedServerUnavailableError);

  const recreatedOwner = "fixture-recreated-owner";
  const recreateNote = () => writeMemoryDocument(recreatedOwner, { path: note, content: "Same content", mode: "create" });
  const recreatedSnapshot = () => readConnectedServers(recreatedOwner, "browser-browser", local);
  await recreateNote();
  const originalRow = (await recreatedSnapshot()).servers.find((server) => server.kind === "archived")!;
  const originalDelete = { ...deletion(originalRow.deleteState!), id: originalRow.id };
  await mutateConnectedServers(recreatedOwner, "browser-browser", originalDelete);
  await recreateNote();
  await assert.rejects(mutateConnectedServers(recreatedOwner, "browser-browser", originalDelete), ConnectedServerChangedError);
  assert.equal((await readMemoryDocument(recreatedOwner, note)).content, "Same content");
  await mutateConnectedServers(recreatedOwner, "browser-browser", { action: "restore", id: originalRow.id });
  await assert.rejects(mutateConnectedServers(recreatedOwner, "browser-browser", originalDelete), ConnectedServerUnavailableError);
  await mutateConnectedServers(recreatedOwner, "browser-browser", { action: "archive", id: originalRow.id });
  const reviewedAgain = (await recreatedSnapshot()).servers.find(({ id }) => id === originalRow.id)?.deleteState;
  assert.ok(reviewedAgain && reviewedAgain !== originalDelete.expectedState);
  await mutateConnectedServers(recreatedOwner, "browser-browser", { ...originalDelete, expectedState: reviewedAgain });
  assert.ok(!(await recreatedSnapshot()).servers.some(({ id }) => id === originalRow.id));
  console.log("archived workspace deletion: owner bounds, live/restored rejection, export, concurrent and durable replay, recreation protection, tombstones and backup purge: ok");
} finally {
  await rm(root, { recursive: true, force: true });
}
