import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { lstat, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import * as nodeModule from "node:module";
import os from "node:os";
import path from "node:path";

const root = await mkdtemp(path.join(os.tmpdir(), "fusion-hosted-workspace-"));
const { registerHooks } = nodeModule as typeof nodeModule & {
  registerHooks(hooks: { resolve: nodeModule.ResolveHook }): { deregister(): void };
};
const fixture = { owner: "" };
Object.assign(globalThis, { hostedWorkspaceTest: fixture });
const modules = new Map([
  ["next/server", "export const NextResponse = Response"],
  ["@/lib/workos", "export const workosConfigured = () => true"],
  ["@/lib/server-identity", `
    export const serverWorkspaceAccessAllowed = async () => !!globalThis.hostedWorkspaceTest.owner;
    export const getServerResourceId = async () => globalThis.hostedWorkspaceTest.owner;
  `],
]);
const hook = registerHooks({
  resolve(specifier, context, nextResolve) {
    const source = modules.get(specifier);
    return source ? { url: `data:text/javascript,${encodeURIComponent(source)}`, shortCircuit: true } : nextResolve(specifier, context);
  },
});
process.env.FUSION_WORKSPACE_ROOT = root;
const url = "https://workspace.test/api/workspace";

function file(path: string, content = "safe text") {
  return { path, content, language: "plaintext", version: 1 };
}

try {
  const { GET, POST } = await import("../src/app/api/workspace/route");
  const { GET: previewStatus, POST: startPreview } = await import("../src/app/api/previews/route");
  const { POST: runTerminal } = await import("../src/app/api/terminal/route");
  const { POST: terminalTicket } = await import("../src/app/api/terminal/session/route");
  const { HOSTED_CHECKPOINT_DIRECTORY } = await import("../src/lib/hosted-checkpoint-store");
  const get = async (suffix = "") => await GET(new Request(url + suffix));
  const post = async (action: string, fields: Record<string, unknown> = {}) => await POST(new Request(url, {
    method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ action, ...fields }),
  }));

  delete process.env.FUSION_WEB_CODE_WORKSPACE;
  assert.equal((await get()).status, 404);
  process.env.FUSION_WEB_CODE_WORKSPACE = "true";
  assert.equal((await get()).status, 403);
  fixture.owner = "test-owner-a";
  const ownerRoot = path.join(root, HOSTED_CHECKPOINT_DIRECTORY, "worktrees", createHash("sha256").update(fixture.owner).digest("hex"));
  const initial = await get();
  assert.equal(initial.status, 200);
  assert.equal(initial.headers.get("cache-control"), "no-store");
  assert.deepEqual((await initial.json()).hostedCheckpoints, []);
  // A binary fixture models a file whose bytes cannot round-trip through the editor.
  const originalBytes = Buffer.from([0x31, 0x0d, 0x0a, 0x00, 0xff]);
  await writeFile(path.join(ownerRoot, "original.bin"), originalBytes);
  const originalMode = (await lstat(path.join(ownerRoot, "original.bin"))).mode & 0o777;
  const edited = await post("write-bundle", { changes: [
    { file: file("original.bin", "replacement text"), overwrite: true },
    { file: file("new/nested.txt"), overwrite: false },
  ] });
  assert.equal(edited.status, 200);
  const editId = (await edited.json()).checkpoint.id;
  assert.equal(await readFile(path.join(ownerRoot, "new", "nested.txt"), "utf8"), "safe text");
  const listed = (await (await get()).json()).hostedCheckpoints;
  assert.equal(listed.length, 1);
  assert.deepEqual(Object.keys(listed[0]).sort(), ["createdAt", "fileCount", "id", "label", "undo"]);

  fixture.owner = "test-owner-b";
  const otherOwner = await (await get()).json();
  assert.deepEqual(otherOwner.hostedCheckpoints, []);
  assert.deepEqual(otherOwner.files, []);
  assert.equal((await post("restore", { checkpointId: editId, owner: "test-owner-a" })).status, 404);
  assert.equal((await post("purge", { checkpointId: editId })).status, 400);
  assert.equal((await post("write", { file: file(`../${HOSTED_CHECKPOINT_DIRECTORY}/private`), overwrite: false })).status, 400);
  assert.equal((await get("?connectionId=unrecognized")).status, 400);

  fixture.owner = "test-owner-a";
  await mkdir(path.join(ownerRoot, ".git", "fusion-worktrees", "other"), { recursive: true });
  assert.equal((await post("restore", { checkpointId: editId, workspaceRoot: ".git/fusion-worktrees/other" })).status, 404);
  const newPath = path.join(ownerRoot, "new", "nested.txt");
  await writeFile(newPath, "later edit");
  const conflict = await post("restore", { checkpointId: editId });
  assert.equal(conflict.status, 409);
  assert.match((await conflict.json()).error, /changed|conflict/i);
  assert.equal(await readFile(path.join(ownerRoot, "original.bin"), "utf8"), "replacement text");
  assert.equal(await readFile(newPath, "utf8"), "later edit");
  await writeFile(newPath, "safe text");
  await writeFile(path.join(ownerRoot, "new", "later.txt"), "later sibling");
  assert.equal((await post("restore", { checkpointId: editId })).status, 409);
  assert.equal(await readFile(newPath, "utf8"), "safe text");
  await rm(path.join(ownerRoot, "new", "later.txt"));

  const restore = await post("restore", { checkpointId: editId });
  assert.equal(restore.status, 200);
  assert.deepEqual(await readFile(path.join(ownerRoot, "original.bin")), originalBytes);
  assert.equal((await lstat(path.join(ownerRoot, "original.bin"))).mode & 0o777, originalMode);
  await assert.rejects(lstat(newPath), { code: "ENOENT" });
  const restored = (await restore.json()).checkpoint;
  assert.equal(restored.undo, true);
  assert.equal((await post("restore", { checkpointId: restored.id })).status, 200);
  assert.equal(await readFile(newPath, "utf8"), "safe text");

  const folder = await post("mkdir", { path: "empty/nested" });
  assert.equal(folder.status, 200);
  const renamed = await post("rename", { path: "new", newPath: "empty/renamed" });
  assert.equal(renamed.status, 200);
  const deleteResult = await post("delete", { path: "empty", kind: "directory", recursive: true });
  assert.equal(deleteResult.status, 200);
  await assert.rejects(lstat(path.join(ownerRoot, "empty")), { code: "ENOENT" });
  assert.equal((await post("restore", { checkpointId: (await deleteResult.json()).checkpoint.id })).status, 200);
  assert.equal(await readFile(path.join(ownerRoot, "empty", "renamed", "nested.txt"), "utf8"), "safe text");

  const stale = await post("write-bundle", { changes: [{ file: file("original.bin"), overwrite: true, expectedContent: "outdated" }] });
  assert.equal(stale.status, 409);
  assert.equal((await stale.json()).conflicts[0].currentContent, "replacement text");
  const protectedFile = path.join(ownerRoot, ".env.fixture");
  await writeFile(protectedFile, "synthetic content");
  const protectedBody = "Authorization: Bearer fixture-only-opaque-value";
  await writeFile(path.join(ownerRoot, "marker.txt"), protectedBody);
  const count = (await (await get()).json()).hostedCheckpoints.length;
  for (const invalid of [
    { file: file(".env.fixture"), overwrite: true },
    { file: file("marker.txt"), overwrite: true },
    { file: file("incoming.txt", protectedBody), overwrite: false },
    { file: file(`${HOSTED_CHECKPOINT_DIRECTORY}/next.json`), overwrite: false },
  ]) assert.equal((await post("write", invalid)).status, 400);
  const final = await (await get()).json();
  assert.equal(final.hostedCheckpoints.length, count);
  assert.ok(!JSON.stringify(final).includes(protectedBody));
  assert.ok(!final.files.some((value: { path: string }) => value.path === ".env.fixture" || value.path === "marker.txt"));
  assert.equal(await readFile(protectedFile, "utf8"), "synthetic content");
  const jsonRequest = (suffix: string, body: Record<string, unknown>) => new Request(`https://workspace.test/api/${suffix}`, {
    method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body),
  });
  assert.equal((await previewStatus(new Request("https://workspace.test/api/previews?workspaceKey=server-mounted"))).status, 503);
  assert.equal((await startPreview(jsonRequest("previews", { action: "start", workspaceKey: "server-mounted", packageManager: "npm", script: "preview" }))).status, 503);
  assert.equal((await runTerminal(jsonRequest("terminal", { connectionId: "mounted", command: "node fixture" }))).status, 503);
  assert.equal((await terminalTicket(jsonRequest("terminal/session", { connectionId: "mounted" }))).status, 503);
  console.log("Hosted workspace route passed two-owner, private root, exact restore, Undo, conflict, recursive tree, credential denial, and disabled execution fixtures.");
} finally {
  hook.deregister();
  await rm(root, { recursive: true, force: true });
}
