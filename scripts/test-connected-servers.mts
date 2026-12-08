import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdtemp, readdir, readFile, rm } from "node:fs/promises";
import * as nodeModule from "node:module";
import os from "node:os";
import path from "node:path";

const { registerHooks } = nodeModule as typeof nodeModule & {
  registerHooks(hooks: { resolve: nodeModule.ResolveHook }): { deregister(): void };
};

const temporary = path.resolve(os.tmpdir());
const root = await mkdtemp(path.join(temporary, "fusion-connected-servers-"));
assert.equal(path.dirname(path.resolve(root)), temporary);
process.env.FUSION_CONNECTION_DATA_ROOT = path.join(root, "connections");
process.env.FUSION_MEMORY_DATA_ROOT = path.join(root, "memory");
process.env.FUSION_CONNECTION_SECRET = "synthetic-connected-servers-test-key";
process.env.FUSION_ENCRYPTION_KEY_ID = "test";
delete process.env.FUSION_ENCRYPTION_PREVIOUS_KEYS;
delete process.env.WORKOS_COOKIE_PASSWORD;
delete process.env.FUSION_WORKSPACE_ROOT;

try {
  const { readConnectedServers, mutateConnectedServers, workspaceCatalog } = await import("../src/lib/connected-servers");
  const { saveServerConnection, listServerConnections } = await import("../src/lib/server-connections");
  const { createMemoryDirectory, loadMemoryVaultContext, writeMemoryDocument, listMemoryDocuments, readMemoryVaultConfig, writeMemoryVaultConfig } = await import("../src/lib/memory-vault");
  const owner = "synthetic-owner";
  const otherOwner = "synthetic-other-owner";
  const input = {
    label: "example-compute-5",
    host: "test.example",
    port: 22,
    username: "test-user",
    rootPath: "/synthetic/private-workspace",
    authType: "privateKey" as const,
    privateKey: "fake-private-key",
    passphrase: "fake-passphrase",
    fingerprint: "SHA256:fake-fingerprint",
  };
  const live = await saveServerConnection(owner, input);
  const old = await saveServerConnection(owner, { ...input, label: "Old example-compute-5" });
  const { deleteServerConnection } = await import("../src/lib/server-connections");
  await deleteServerConnection(owner, old.id);
  const other = await saveServerConnection(otherOwner, input);
  const browser = "browser-browser";
  const liveKey = `server-${live.id}`;
  const oldKey = `server-${old.id}`;
  const local = { host: "web.example", chatCount: 3, canAddServer: false };
  for (const filePath of [
    "shared/local.md", `workspaces/${browser}/local.md`,
    `workspaces/${liveKey}/a.md`, `workspaces/${liveKey}/b.md`,
    `workspaces/${oldKey}/old.md`,
  ]) {
    await writeMemoryDocument(owner, { path: filePath, content: `Fake note for ${filePath}.`, mode: "create" });
  }
  const notesRoot = path.join(process.env.FUSION_MEMORY_DATA_ROOT, createHash("sha256").update(owner).digest("hex"));
  async function noteFiles() {
    const entries = await readdir(notesRoot, { recursive: true, withFileTypes: true });
    return Promise.all(entries.filter((entry) => entry.isFile() && entry.name.endsWith(".md")).map(async (entry) => {
      const file = path.join(entry.parentPath, entry.name);
      return [path.relative(notesRoot, file), createHash("sha256").update(await readFile(file)).digest("hex")];
    })).then((files) => files.sort());
  }

  const before = await noteFiles();
  const initial = await readConnectedServers(owner, browser, local);
  assert.deepEqual(initial.servers.map(({ kind, memoryCount, chatCount }) => ({ kind, memoryCount, chatCount })), [
    { kind: "local", memoryCount: 2, chatCount: 3 },
    { kind: "ssh", memoryCount: 2, chatCount: undefined },
    { kind: "archived", memoryCount: 1, chatCount: undefined },
  ]);
  const [localRow, liveRow, oldRow] = initial.servers;
  assert.equal(initial.selection, localRow.id);
  await mutateConnectedServers(owner, browser, { action: "select", id: liveRow.id });
  assert.equal((await readConnectedServers(owner, browser, local)).selection, liveRow.id);
  assert.notEqual((await readConnectedServers(otherOwner, browser, local)).selection, liveRow.id);
  await assert.rejects(mutateConnectedServers(owner, browser, { action: "select", id: oldRow.id }));
  await mutateConnectedServers(owner, browser, { action: "select", id: "all" });
  assert.equal((await readConnectedServers(owner, browser, local)).selection, "all");
  assert.equal(localRow.label, "web.example");
  assert.equal(liveRow.host, "test-user@test.example");
  assert.equal(liveRow.status, "unknown");
  assert.equal(oldRow.label, "Old example-compute-5 (disconnected)");
  assert.equal(initial.canAddServer, false);
  const forbidden = [live.id, old.id, other.id, "workspaces/", input.rootPath, input.fingerprint, input.privateKey, input.passphrase];
  for (const value of forbidden) assert.ok(!JSON.stringify(initial).includes(value));
  const otherRow = (await readConnectedServers(otherOwner, browser, local)).servers.find((row) => row.kind === "ssh")!;
  await assert.rejects(mutateConnectedServers(owner, browser, { action: "disconnect", id: otherRow.id }));
  assert.equal((await listServerConnections(otherOwner)).length, 1);

  await mutateConnectedServers(owner, browser, { action: "rename", id: oldRow.id, label: "example-compute-5" });
  const catalog = await workspaceCatalog(owner, await listMemoryDocuments(owner));
  const names = catalog.workspaces.filter(({ key }) => key === liveKey || key === oldKey).map(({ label }) => label);
  assert.equal(new Set(names).size, 2);
  assert.ok(names.includes("example-compute-5"));
  assert.ok(names.includes("example-compute-5 (disconnected)"));
  const withNames = await readConnectedServers(owner, browser, local);
  assert.deepEqual(withNames.servers.slice(1).map(({ label }) => label), names);
  await mutateConnectedServers(owner, browser, { action: "rename", id: liveRow.id, label: "Research" });
  assert.deepEqual(await listServerConnections(owner), [live]);
  assert.equal((await readConnectedServers(owner, browser, local)).servers.find(({ id }) => id === liveRow.id)?.label, "Research");
  await writeMemoryVaultConfig(owner, liveKey, { version: 1, includeShared: false, selectedPaths: [] });
  await mutateConnectedServers(owner, browser, { action: "archive", id: liveRow.id });
  assert.equal((await readConnectedServers(owner, browser, local)).servers.find(({ id }) => id === liveRow.id)?.archived, true);
  await mutateConnectedServers(owner, browser, { action: "restore", id: liveRow.id });
  assert.equal((await readConnectedServers(owner, browser, local)).servers.find(({ id }) => id === liveRow.id)?.archived, false);
  assert.deepEqual(await listServerConnections(owner), [live]);
  assert.equal((await readMemoryVaultConfig(owner, liveKey)).includeShared, false);

  await createMemoryDirectory(owner, "shared/Guides");
  await createMemoryDirectory(otherOwner, "handoffs/Other folder");
  const folders = (await readConnectedServers(owner, browser, local)).defaultFolderOptions;
  assert.deepEqual(folders.map(({ label }) => label), ["Handoffs", "Shared", "Shared / Guides"]);
  const nested = folders.find(({ label }) => label === "Shared / Guides")!;
  const otherFolder = (await readConnectedServers(otherOwner, browser, local)).defaultFolderOptions.find(({ label }) => label === "Handoffs / Other folder")!;
  await assert.rejects(mutateConnectedServers(owner, browser, { action: "default", id: otherFolder.id }));
  await mutateConnectedServers(owner, browser, { action: "default", id: nested.id });
  assert.equal((await loadMemoryVaultContext(owner, browser)).defaultWriteFolder, "shared/Guides");
  assert.equal((await readConnectedServers(owner, browser, local)).defaultWorkspaceId, nested.id);

  const legacyOwner = "synthetic-legacy-owner";
  await writeMemoryDocument(legacyOwner, { path: "workspaces/local/old.md", content: "Legacy note.", mode: "create" });
  const legacy = await readConnectedServers(legacyOwner, browser, local);
  assert.notEqual(legacy.servers[0].id, legacy.servers[1].id);
  await mutateConnectedServers(legacyOwner, browser, { action: "default", id: legacy.servers[0].id });
  assert.equal((await loadMemoryVaultContext(legacyOwner, browser)).defaultWriteFolder, `workspaces/${browser}`);

  await mutateConnectedServers(owner, browser, { action: "default", id: liveRow.id });
  assert.equal((await loadMemoryVaultContext(owner, browser)).defaultWriteFolder, `workspaces/${liveKey}`);
  assert.equal((await readConnectedServers(owner, browser, local)).defaultWorkspaceId, liveRow.id);
  assert.equal((await readMemoryVaultConfig(owner, liveKey)).defaultWriteFolder, undefined);
  assert.equal(before.length, 5);
  await mutateConnectedServers(owner, browser, { action: "disconnect", id: liveRow.id });
  assert.equal((await listServerConnections(owner)).length, 0);
  assert.deepEqual(await noteFiles(), before);
  const disconnected = (await readConnectedServers(owner, browser, local)).servers.find(({ id }) => id === liveRow.id);
  assert.ok(disconnected?.deleteState);
  assert.deepEqual({ ...disconnected, deleteState: undefined }, { id: liveRow.id, label: "Research (disconnected)", renameLabel: "Research", kind: "archived", archived: true, canDisconnect: false, memoryCount: 2, deleteState: undefined });
  await mutateConnectedServers(owner, browser, { action: "restore", id: liveRow.id });
  assert.equal((await readConnectedServers(owner, browser, local)).servers.find(({ id }) => id === liveRow.id)?.archived, false);
  assert.equal((await listServerConnections(owner)).length, 0);
  assert.deepEqual(await noteFiles(), before);

  const routeFixture = { owner: null as string | null, chatOwners: [] as string[], sshFailure: false };
  Object.assign(globalThis, { connectedServerRouteFixture: routeFixture });
  const routeModules = new Map([
    ["next/server", "export const NextResponse = Response;"],
    ["@/lib/server-identity", `
      export const serverWorkspaceAccessAllowed = async () => Boolean(globalThis.connectedServerRouteFixture.owner);
      export const getServerResourceId = async () => globalThis.connectedServerRouteFixture.owner;
    `],
    ["@/lib/ssh-client", `
      export function sshConnectionErrorDetails() { return { code: "ssh-handshake-failed" }; }
      export async function testSshConnection(connection) {
        if (globalThis.connectedServerRouteFixture.sshFailure) throw new Error("raw secret from SSH library");
        return { online: true, fingerprint: connection.fingerprint };
      }
    `],
    ["@/lib/chat-server-assignment", `
      export async function readChatServerCounts(ownerId, catalog) {
        globalThis.connectedServerRouteFixture.chatOwners.push(ownerId);
        return { byServerId: new Map([[catalog.local.id, 3]]), notAssigned: 2 };
      }
    `],
  ]);
  const routeHook = registerHooks({
    resolve(specifier, context, next) {
      const source = routeModules.get(specifier);
      return source ? { url: `data:text/javascript,${encodeURIComponent(source)}`, shortCircuit: true } : next(specifier, context);
    },
  });
  try {
    process.env.FUSION_CODE_WORKSPACE = "false";
    process.env.FUSION_PUBLIC_URL = "https://web.example";
    const { GET, POST } = await import("../src/app/api/connected-servers/route");
    const url = "https://web.example/api/connected-servers";
    assert.equal((await GET(new Request(url))).status, 403);
    assert.deepEqual(routeFixture.chatOwners, []);
    routeFixture.owner = owner;
    const get = await GET(new Request(url));
    assert.equal(get.status, 200);
    assert.equal(get.headers.get("cache-control"), "no-store");
    const json = await get.json();
    assert.equal(json.servers[0].chatCount, 3);
    assert.equal(json.notAssignedChatCount, 2);
    for (const value of forbidden) assert.ok(!JSON.stringify(json).includes(value));
    assert.deepEqual(routeFixture.chatOwners, [owner]);

    const post = (body: unknown, origin = "https://web.example") => POST(new Request(url, {
      method: "POST",
      headers: { "content-type": "application/json", origin },
      body: JSON.stringify(body),
    }));
    assert.equal((await post({ action: "delete", id: oldRow.id, confirmation: "delete", expectedState: "a".repeat(64) })).status, 400);
    assert.equal((await post({ action: "delete", id: otherRow.id, confirmation: "DELETE", expectedState: "a".repeat(64) })).status, 404);
    assert.equal((await post({ action: "delete", id: liveRow.id, confirmation: "DELETE", expectedState: "a".repeat(64) })).status, 404);
    assert.equal((await post({ action: "delete", id: oldRow.id, confirmation: "DELETE", expectedState: "a".repeat(64) })).status, 409);
    assert.equal((await post({ action: "export", id: otherRow.id })).status, 404);
    const exported = await post({ action: "export", id: oldRow.id });
    assert.equal(exported.status, 200);
    assert.equal(exported.headers.get("cache-control"), "no-store");
    assert.match(exported.headers.get("content-disposition") ?? "", /attachment/);
    const exportedNotes = await exported.json();
    assert.equal(exportedNotes.documents.length, 1);
    assert.ok(!exportedNotes.documents[0].path.includes(old.id));
    assert.equal((await post({ action: "rename", id: liveRow.id, label: "cross-site rename" }, "https://other.example")).status, 403);
    assert.equal((await post({ action: "rename", id: liveRow.id, label: liveKey })).status, 400);
    assert.equal((await post({ action: "disconnect", id: otherRow.id })).status, 404);
    const rename = await post({ action: "rename", id: liveRow.id, label: "Research" });
    assert.equal(rename.status, 200);
    for (const value of forbidden) assert.ok(!(await rename.clone().text()).includes(value));

    await saveServerConnection(otherOwner, { ...input, username: "test-user:legacy-secret@host.example" });
    routeFixture.owner = otherOwner;
    const otherJson = await (await GET(new Request(url))).text();
    assert.ok(!otherJson.includes("legacy-secret"));
    assert.ok(otherJson.includes("test-user@test.example"));
    assert.ok(!otherJson.includes(liveRow.id));
    const duplicates = JSON.parse(otherJson).servers.filter(({ kind }: { kind: string }) => kind === "ssh");
    assert.equal(duplicates.length, 2);
    assert.ok(duplicates.every(({ label }: { label: string }) => /^example-compute-5 · [a-f0-9]{8}$/.test(label)));
    assert.notEqual(duplicates[0].label, duplicates[1].label);

    const { GET: memoryGet, POST: memoryPost } = await import("../src/app/api/memory-vault/route");
    await writeMemoryDocument(otherOwner, { path: "shared/shared.md", content: "Shared.", mode: "create" });
    await writeMemoryDocument(otherOwner, { path: "workspaces/browser-browser/legacy.md", content: "Legacy browser.", mode: "create" });
    const ownedPath = `workspaces/server-${other.id}/example.md`;
    await writeMemoryDocument(otherOwner, { path: ownedPath, content: "Owned workspace.", mode: "create" });
    const memoryUrl = "https://web.example/api/memory-vault";
    const getScope = async (selection: string) => {
      const response = await memoryGet(new Request(`${memoryUrl}?server=${selection}`));
      assert.equal(response.status, 200);
      return response.json();
    };
    const single = await getScope(otherRow.id);
    assert.equal(single.workspaceKey, otherRow.id);
    assert.equal(single.workspaces.length, 1);
    assert.deepEqual(single.inventory.map(({ path }: { path: string }) => path), ["shared/shared.md", `workspaces/${otherRow.id}/example.md`]);
    assert.ok(!JSON.stringify(single).includes(other.id));
    assert.equal((await memoryGet(new Request(`${memoryUrl}?server=${liveRow.id}`))).status, 403);
    const legacyCitation = await memoryGet(new Request(`${memoryUrl}?server=${otherRow.id}&path=${encodeURIComponent(ownedPath)}&view=provenance`));
    assert.equal(legacyCitation.status, 200);
    const citationData = await legacyCitation.json();
    assert.equal(citationData.document.path, `workspaces/${otherRow.id}/example.md`);
    assert.ok(!JSON.stringify(citationData).includes(other.id));
    assert.equal((await memoryGet(new Request(`${memoryUrl}?server=${otherRow.id}&path=${encodeURIComponent("workspaces/browser-browser/legacy.md")}`))).status, 403);
    const all = await getScope("all");
    assert.ok(all.inventory.some(({ path }: { path: string }) => path.endsWith("/legacy.md")));
    assert.ok(!JSON.stringify(all).includes("browser-browser"));
    const postMemory = (selection: string, body: unknown) => memoryPost(new Request(`${memoryUrl}?server=${selection}`, {
      method: "POST", headers: { "Content-Type": "application/json", origin: "https://web.example" },
      body: JSON.stringify(body),
    }));
    const created = await postMemory(otherRow.id, { action: "write", path: `workspaces/${otherRow.id}/new.md`, mode: "create", content: "New." });
    assert.equal(created.status, 200);
    assert.equal((await created.json()).document.path, `workspaces/${otherRow.id}/new.md`);
    assert.ok((await listMemoryDocuments(otherOwner)).some(({ path }) => path === `workspaces/server-${other.id}/new.md`));
    assert.equal((await postMemory(otherRow.id, { action: "write", path: `workspaces/${localRow.id}/forged.md`, mode: "create", content: "Rejected." })).status, 400);
    assert.equal((await postMemory("all", { action: "configure", config: { version: 1, includeShared: false, selectedPaths: [] } })).status, 400);
    const localScope = await getScope(all.workspaceKey);
    const legacyNote = localScope.inventory.find(({ path }: { path: string }) => path.endsWith("/legacy.md"));
    assert.ok(legacyNote);
    await mutateConnectedServers(otherOwner, browser, { action: "select", id: otherRow.id });
    assert.equal((await postMemory(all.workspaceKey, { action: "configure", config: { version: 1, includeShared: true, selectedPaths: [legacyNote.path] } })).status, 200);
    assert.equal((await loadMemoryVaultContext(otherOwner, "server-mounted", { scopeServer: true })).loaded[0].path, "workspaces/browser-browser/legacy.md");
    const legacyContext = await loadMemoryVaultContext(otherOwner, browser, { scopeServer: true });
    assert.equal(legacyContext.workspaceKey, browser);
    assert.equal(legacyContext.loaded[0].path, "workspaces/browser-browser/legacy.md");
    assert.equal(legacyContext.defaultWriteFolder, "workspaces/server-mounted");
    const visiblePins = Array.from({ length: 15 }, (_, index) => `workspaces/${all.workspaceKey}/pin-${index}.md`);
    await writeMemoryVaultConfig(otherOwner, "server-mounted", { version: 1, includeShared: true, selectedPaths: ["handoffs/legacy.md"] });
    assert.equal((await getScope(all.workspaceKey)).pinnedLimit, 15);
    const pinResponse = await postMemory(all.workspaceKey, { action: "configure", config: { version: 1, includeShared: true, selectedPaths: [...visiblePins, visiblePins[0]] } });
    assert.equal(pinResponse.status, 200);
    assert.deepEqual((await pinResponse.json()).config.selectedPaths, visiblePins);
    const savedPins = (await readMemoryVaultConfig(otherOwner, "server-mounted")).selectedPaths;
    assert.equal(savedPins.length, 16);
    assert.ok(savedPins.includes("handoffs/legacy.md"));
    const otherKey = `server-${other.id}`;
    await writeMemoryVaultConfig(otherOwner, otherKey, { version: 1, includeShared: true, selectedPaths: [ownedPath], defaultWriteFolder: `workspaces/${otherKey}/team` });
    const legacySsh = await loadMemoryVaultContext(otherOwner, `${otherKey}-project`, { scopeServer: true });
    assert.equal(legacySsh.workspaceKey, `${otherKey}-project`);
    assert.equal(legacySsh.loaded[0].path, ownedPath);
    assert.equal(legacySsh.defaultWriteFolder, `workspaces/${otherKey}/team`);
    assert.equal((await readConnectedServers(otherOwner, browser, local)).selection, otherRow.id);
    const graph = await memoryGet(new Request(`${memoryUrl}?server=${otherRow.id}&view=graph`));
    assert.equal(graph.status, 200);
    assert.ok(!(await graph.text()).includes(other.id));
    const { POST: memoryImport } = await import("../src/app/api/memory-vault/import/route");
    const importScope = (body: unknown) => memoryImport(new Request(`${memoryUrl}/import?server=${otherRow.id}`, {
      method: "POST", headers: { "Content-Type": "application/json", origin: "https://web.example" }, body: JSON.stringify(body),
    }));
    const destination = `workspaces/${otherRow.id}`;
    const preview = await importScope({ action: "previewImport", sourceLabel: "Fixture", destination,
      entries: [{ relativePath: "imported.md", content: "Imported.", sourceSize: 9 }] });
    assert.equal(preview.status, 200);
    assert.equal((await preview.json()).items[0].targetPath, `${destination}/imported.md`);
    const imported = await importScope({ action: "applyImport", sourceLabel: "Fixture", destination,
      entries: [{ targetPath: `${destination}/imported.md`, content: "Imported.", action: "create" }] });
    assert.equal(imported.status, 200);
    assert.equal((await imported.json()).results[0].status, "created");
    assert.ok((await listMemoryDocuments(otherOwner)).some(({ path }) => path === `workspaces/server-${other.id}/imported.md`));

    const { POST: archiveImport } = await import("../src/app/api/memory-vault/archive-import/route");
    const { exportMemoryVault } = await import("../src/lib/memory-vault-portability");
    const sourceOwner = "synthetic-archive-owner";
    await writeMemoryDocument(sourceOwner, { path: `workspaces/${liveKey}/archived-source.md`, content: "Archived source.", mode: "create" });
    const archive = await exportMemoryVault(sourceOwner, { includeHistory: false });
    const workspaceMappings = [{ sourceWorkspaceKey: liveKey, targetWorkspaceKey: otherRow.id }];
    const archiveScope = (body: unknown) => archiveImport(new Request(`${memoryUrl}/archive-import?server=${otherRow.id}`, {
      method: "POST", headers: { "Content-Type": "application/json", origin: "https://web.example" }, body: JSON.stringify(body),
    }));
    const previewArchive = await archiveScope({ action: "previewArchive", archive, workspaceMappings });
    assert.equal(previewArchive.status, 200);
    const reviewed = await previewArchive.json();
    assert.equal(reviewed.items[0].targetPath, `${destination}/archived-source.md`);
    assert.ok(!JSON.stringify(reviewed).includes(live.id) && !JSON.stringify(reviewed).includes(other.id));
    const appliedArchive = await archiveScope({ action: "applyArchive", archive, workspaceMappings,
      planId: reviewed.planId, selectedPaths: [reviewed.items[0].targetPath], importWorkspaceConfigs: false, importHistory: false });
    assert.equal(appliedArchive.status, 200);
    assert.equal((await appliedArchive.json()).created, 1);
    assert.ok((await listMemoryDocuments(otherOwner)).some(({ path }) => path === `workspaces/server-${other.id}/archived-source.md`));

    process.env.FUSION_WEB_CODE_WORKSPACE = "true";
    const { POST: connectionsPost } = await import("../src/app/api/connections/route");
    const connectionAction = (action: "health" | "delete") => connectionsPost(new Request("https://web.example/api/connections", {
      method: "POST",
      headers: { "content-type": "application/json", origin: "https://web.example" },
      body: JSON.stringify({ action, connectionId: other.id }),
    }));
    assert.equal((await connectionAction("health")).status, 200);
    const checked = async () => (await readConnectedServers(otherOwner, browser, local)).servers.find(({ id }) => id === otherRow.id);
    assert.equal((await checked())?.status, "connected");
    routeFixture.sshFailure = true;
    const failed = await connectionAction("health");
    assert.equal(failed.status, 400);
    assert.ok(!(await failed.text()).includes("raw secret from SSH library"));
    assert.equal((await checked())?.status, "unavailable");
    assert.equal((await checked())?.statusReason, "The SSH handshake failed.");
    assert.equal((await connectionAction("delete")).status, 200);
    assert.equal((await checked())?.kind, "archived");
    assert.match((await checked())?.label ?? "", /^example-compute-5/);

    const deleteOwner = "synthetic-http-delete-owner";
    const archivedNote = `workspaces/${oldKey}/old.md`;
    await writeMemoryDocument(deleteOwner, { path: archivedNote, content: "Disposable archived note.", mode: "create" });
    const archivedRow = (await readConnectedServers(deleteOwner, browser, local)).servers.find((row) => row.kind === "archived")!;
    assert.ok(archivedRow.deleteState);
    const deletion = { action: "delete", id: archivedRow.id, confirmation: "DELETE", expectedState: archivedRow.deleteState };
    assert.equal((await post(deletion)).status, 404, "Another owner cannot delete the archive.");
    routeFixture.owner = null;
    assert.equal((await post(deletion)).status, 403, "Deleting an archive requires an authorized owner.");
    routeFixture.owner = deleteOwner;
    assert.equal((await post(deletion, "https://other.example")).status, 403);
    assert.equal((await post({ action: "export", id: archivedRow.id }, "https://other.example")).status, 403);
    assert.equal((await post({ action: "export", id: archivedRow.id })).status, 200);
    const deleted = await post(deletion);
    assert.equal(deleted.status, 200);
    const afterDelete = await deleted.json();
    assert.ok(!afterDelete.servers.some(({ id }: { id: string }) => id === archivedRow.id));
    assert.deepEqual(await listMemoryDocuments(deleteOwner), []);
    assert.ok((await listMemoryDocuments(owner)).some(({ path }) => path === archivedNote));
    const retry = await post(deletion);
    assert.equal(retry.status, 200);
    assert.deepEqual(await retry.json(), afterDelete);
    routeFixture.owner = otherOwner;
    assert.equal((await post(deletion)).status, 404, "Another owner cannot replay the completed deletion.");
  } finally {
    routeHook.deregister();
    Reflect.deleteProperty(globalThis, "connectedServerRouteFixture");
  }

  const unreadable = await saveServerConnection(owner, input);
  process.env.FUSION_CONNECTION_SECRET = "different-synthetic-test-key";
  const fallback = await readConnectedServers(owner, browser, local);
  assert.equal(fallback.connectionsUnavailable, true);
  assert.deepEqual(fallback.servers.map(({ kind, label, memoryCount }) => [kind, label, memoryCount]), [
    ["local", "web.example", 2], ["archived", "Research (disconnected)", 2], ["archived", "example-compute-5 (disconnected)", 1],
  ]);
  for (const value of [...forbidden, unreadable.id]) assert.ok(!JSON.stringify(fallback).includes(value));
  assert.deepEqual(await noteFiles(), before);
  console.log("connected servers owner scoping, friendly labels, defaults, and note preservation: ok");
} finally {
  await rm(root, { recursive: true, force: true });
}
