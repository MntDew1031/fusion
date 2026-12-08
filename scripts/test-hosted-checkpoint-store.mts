import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { link, mkdir, mkdtemp, readFile, readdir, realpath, rename, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { test } from "node:test";
import {
  HOSTED_CHECKPOINT_DIRECTORY, HostedCheckpointStore, HostedWorkspaceConflict,
  type HostedCheckpointScope, type HostedFileState,
} from "../src/lib/hosted-checkpoint-store";

const missing: HostedFileState = { kind: "missing" };
const directory: HostedFileState = { kind: "directory" };
const fileMode = process.platform === "win32" ? 0o666 : 0o640;
const file = (value: string | Buffer): HostedFileState => ({ kind: "file", bytes: Buffer.from(value), mode: fileMode });
const owner = "test-owner-a";
const otherOwner = "test-owner-b";
const hash = (value: string) => createHash("sha256").update(value).digest("hex");

async function withFixture(action: (root: string, store: HostedCheckpointStore) => Promise<void>) {
  const temp = await realpath(tmpdir());
  const root = await mkdtemp(path.join(temp, "fusion-hosted-checkpoint-"));
  try { await action(root, new HostedCheckpointStore(root)); }
  finally { await rm(root, { recursive: true, force: true }); }
}

async function writeText(scope: HostedCheckpointScope, name: string, text: string) {
  return scope.commit("Save", [{ path: name, before: await scope.read(name), after: file(text) }]);
}

test("exact byte rollback removes files and folders created by the original change, and Undo restores them", async () => {
  await withFixture(async (_root, store) => {
    await store.run(owner, ".", async (scope) => {
      const original = Buffer.from([0xef, 0xbb, 0xbf, 0xff, 0x0d, 0x0a, 0x00]);
      await writeFile(path.join(scope.root, "original.dat"), original, { mode: fileMode });
      const before = await scope.read("original.dat");
      const saved = await scope.commit("Apply two files", [
        { path: "new/child.dat", before: await scope.read("new/child.dat"), after: file("created") },
        { path: "original.dat", before, after: file("replacement") },
        { path: "new", before: missing, after: directory },
      ]);
      assert.equal(saved.fileCount, 2);
      assert.deepEqual(await scope.read("new/child.dat"), file("created"));
      assert.deepEqual(await scope.list(), [saved]);
      assert.deepEqual(Object.keys(saved).sort(), ["createdAt", "fileCount", "id", "label", "undo"]);

      const undo = await scope.restore(saved.id);
      assert.ok(undo?.undo);
      assert.deepEqual(await scope.read("original.dat"), file(original));
      assert.deepEqual(await scope.read("new/child.dat"), missing);
      assert.deepEqual(await scope.read("new"), missing);

      await scope.restore(undo.id);
      assert.deepEqual(await scope.read("new/child.dat"), file("created"));
      assert.deepEqual(await scope.read("original.dat"), file("replacement"));
    });
  });
});

test("later edits refuse the whole restore before changing any tracked file or journal", async () => {
  await withFixture(async (_root, store) => {
    await store.run(owner, ".", async (scope) => {
      const saved = await scope.commit("Apply two files", [
        { path: "one", before: missing, after: file("one") },
        { path: "two", before: missing, after: file("two") },
      ]);
      await writeFile(path.join(scope.root, "two"), "later");
      await assert.rejects(scope.restore(saved.id), HostedWorkspaceConflict);
      assert.deepEqual(await scope.read("one"), file("one"));
      assert.deepEqual(await scope.read("two"), file("later"));
      assert.deepEqual(await scope.list(), [saved]);
    });
  });
});

test("an unrelated file inside a newly created directory blocks restore before deleting planned files", async () => {
  await withFixture(async (_root, store) => {
    await store.run(owner, ".", async (scope) => {
      const saved = await scope.commit("Create folder and files", [
        { path: "new", before: missing, after: directory },
        { path: "new/known", before: missing, after: file("planned") },
        { path: "elsewhere", before: missing, after: file("planned") },
      ]);
      await writeFile(path.join(scope.root, "new", "later"), "untouched");
      await assert.rejects(scope.restore(saved.id), HostedWorkspaceConflict);
      assert.deepEqual(await scope.read("new/known"), file("planned"));
      assert.deepEqual(await scope.read("elsewhere"), file("planned"));
      assert.equal(await readFile(path.join(scope.root, "new", "later"), "utf8"), "untouched");
      assert.deepEqual(await scope.list(), [saved]);
    });
  });
});

test("retains at most sixteen complete checkpoints per owner and workspace", async () => {
  await withFixture(async (_root, store) => {
    const firstA = await store.run(owner, ".", (scope) => writeText(scope, "shared.txt", "first A"));
    const firstB = await store.run(otherOwner, ".", (scope) => writeText(scope, "shared.txt", "first B"));
    let latestA = firstA;
    for (let i = 0; i < 16; i += 1) latestA = await store.run(owner, ".", (scope) => writeText(scope, "shared.txt", `write ${i}`));

    await store.run(owner, ".", async (scope) => {
      const records = await scope.list();
      assert.equal(records.length, 16);
      assert.deepEqual(records[0], latestA);
      assert.equal(await scope.restore(firstA.id), null);
      assert.equal(await scope.restore(firstB.id), null);
      await mkdir(path.join(scope.root, "child"));
    });
    await store.run(owner, "child", async (scope) => {
      assert.deepEqual(await scope.list(), []);
      assert.equal(await scope.restore(latestA.id), null);
    });
    await store.run(otherOwner, ".", async (scope) => {
      assert.deepEqual(await scope.list(), [firstB]);
      assert.equal(await scope.restore(latestA.id), null);
      assert.deepEqual(await scope.read("shared.txt"), file("first B"));
    });
  });
});

test("startup reconciles interrupted operations from their durable on-disk journal", async () => {
  await withFixture(async (root, store) => {
    const folder = path.join(root, HOSTED_CHECKPOINT_DIRECTORY, "checkpoints", hash(owner), hash("."));
    let workspace = "";
    const saved = await store.run(owner, ".", async (scope) => {
      workspace = scope.root;
      await writeFile(path.join(workspace, "original"), "original", { mode: fileMode });
      return scope.commit("Apply two files", [
        { path: "original", before: file("original"), after: file("updated") },
        { path: "added", before: missing, after: file("created") },
      ]);
    });
    const record = path.join(folder, `${saved.id}.json`);
    const next = path.join(folder, "next.json");
    const payload = await readFile(record);

    // Freeze a real published journal in the same state as a stopped process just after saving it.
    await rename(record, next);
    await writeFile(path.join(workspace, "original"), "original");
    await rm(path.join(workspace, "added"));
    await writeFile(path.join(folder, "file.tmp"), "interrupted stage");
    await new HostedCheckpointStore(root).reconcile();
    assert.deepEqual(await readdir(folder), []);
    assert.equal(await readFile(path.join(workspace, "original"), "utf8"), "original");

    await writeFile(next, payload);
    await writeFile(path.join(workspace, "original"), "updated");
    await new HostedCheckpointStore(root).reconcile();
    assert.equal(await readFile(path.join(workspace, "original"), "utf8"), "original");
    assert.deepEqual(await readdir(folder), []);

    await writeFile(next, payload);
    await writeFile(path.join(workspace, "original"), "updated");
    await writeFile(path.join(workspace, "added"), "created", { mode: fileMode });
    const completed = new HostedCheckpointStore(root);
    await completed.reconcile();
    assert.deepEqual(await completed.run(owner, ".", (scope) => scope.list()), [saved]);

    await rename(record, next);
    await writeFile(path.join(workspace, "original"), "later");
    assert.equal(await completed.reconcile(), 1);
    await assert.rejects(completed.run(owner, ".", (scope) => scope.list()), HostedWorkspaceConflict);
    assert.equal(await readFile(path.join(workspace, "original"), "utf8"), "later");
    assert.equal(await readFile(path.join(workspace, "added"), "utf8"), "created");
    assert.deepEqual(await completed.run(otherOwner, ".", (scope) => scope.list()), []);
    assert.deepEqual(await readFile(next), payload);
  });
});

test("separate store instances serialize overlapping workspaces and refuse link aliases", async () => {
  await withFixture(async (root, store) => {
    await store.run(owner, ".", async (scope) => {
      const child = path.join(scope.root, "child");
      await mkdir(child);
      await writeFile(path.join(scope.root, "linked"), "existing");
      await link(path.join(scope.root, "linked"), path.join(child, "hard-link"));
      await symlink(child, path.join(scope.root, "alias"), process.platform === "win32" ? "junction" : "dir");
      await assert.rejects(scope.read("child/hard-link"), /regular, unlinked/);
      await assert.rejects(scope.read("alias/other"), /unsupported path/);
      await assert.rejects(scope.read("../outside"), /must be relative/);
    });
    const held = Promise.withResolvers<void>();
    const entered = Promise.withResolvers<void>();
    const order: string[] = [];
    const first = store.run(owner, ".", async () => { order.push("base"); entered.resolve(); await held.promise; });
    await entered.promise;
    const second = new HostedCheckpointStore(root).run(owner, "child", async () => { order.push("child"); });
    await new Promise((resolve) => setImmediate(resolve));
    assert.deepEqual(order, ["base"]);
    held.resolve();
    await Promise.all([first, second]);
    assert.deepEqual(order, ["base", "child"]);
  });
});
