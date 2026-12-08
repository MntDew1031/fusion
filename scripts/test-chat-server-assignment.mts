import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { MessageList } from "@mastra/core/agent/message-list";
import { LibSQLStore } from "@mastra/libsql";
import { Memory } from "@mastra/memory";
import { createArtifactCitationEvidence, readRecordedChatWorkspaces } from "../src/lib/artifact-citations";
import { authorizeChatServer, backfillChatServer, chatServerPresentation, moveChatServer, readThreadServer, resolveBrowserChatWorkspace } from "../src/lib/chat-server-assignment";

const fixture = await mkdtemp(path.join(os.tmpdir(), "fusion-chat-server-test-"));
assert.equal(path.dirname(path.resolve(fixture)), path.resolve(os.tmpdir()));
process.env.FUSION_CITATION_DATA_ROOT = fixture;
process.env.FUSION_CONNECTION_SECRET = "fixture-only-fusion-chat-assignment-encryption";

const storage = new LibSQLStore({ id: "chat-server-test", url: ":memory:" });
await storage.init();
const memory = new Memory({ storage });
const ownerId = "fixture-owner";
const local = { id: "a".repeat(64), label: "This server", workspaceKey: "server-mounted" };
const ssh = { id: "b".repeat(64), label: "example-compute-5", workspaceKey: "server-ssh-12345678-1234-1234-1234-123456789abc" };
const activeById = new Map([[local.id, local], [ssh.id, ssh]]);
const catalog = (selectedId: string) => ({ selectedId, activeById, local, describeWorkspace(key: string) {
  const server = [...activeById.values()].find(({ workspaceKey }) => workspaceKey === key);
  return server ? { id: server.id, label: server.label, disconnected: false } : { id: "d".repeat(64), label: "Server (disconnected)", disconnected: true };
} });
const evidence = new Map<string, string | null>();

try {
  const target = (threadId: string, selectedId = local.id, request = {}, codeWorkspaceEnabled = false) =>
    authorizeChatServer(memory, { ownerId, threadId, request, codeWorkspaceEnabled, catalog: async () => catalog(selectedId), evidence: async () => evidence });
  await assert.rejects(authorizeChatServer(memory, {
    ownerId, threadId: "admission-denied", request: {}, codeWorkspaceEnabled: false,
    catalog: async () => catalog(local.id), admit: async () => { throw Error("budget denied"); },
  }), /budget denied/);
  assert.equal(await memory.getThreadById({ threadId: "admission-denied" }), null);
  assert.equal((await target("new-chat", ssh.id)).workspaceKey, ssh.workspaceKey);
  assert.equal((await target("new-chat")).workspaceKey, ssh.workspaceKey, "the picker cannot retarget an existing chat");
  await assert.rejects(target("new-chat", local.id, { workspaceConnectionId: "ssh-forged" }), { code: "server_mismatch" });
  await assert.rejects(target("new-chat", local.id, { workspaceConnectionId: "mounted" }), { code: "server_mismatch" });
  await assert.rejects(target("new-chat", local.id, { serverId: local.id }), { code: "server_mismatch" });
  await assert.rejects(authorizeChatServer(memory, { ownerId: "other", threadId: "new-chat", request: {}, codeWorkspaceEnabled: false, catalog: async () => { throw Error("catalog must not be read"); } }), { code: "thread_owner_mismatch" });
  const messages = new MessageList({ threadId: "new-chat", resourceId: ownerId })
    .add([{ id: "stored-user", role: "user", parts: [{ type: "text", text: "First message" }] }], "input")
    .get.all.db();
  await memory.saveMessages({ messages });
  const moved = await moveChatServer(memory, ownerId, "new-chat", local.id, catalog(local.id));
  const presentation = chatServerPresentation(moved, catalog(local.id));
  assert.equal(presentation.serverId, local.id);
  assert.deepEqual(presentation.serverNotices.map(({ label }) => label), ["This server"]);
  assert.doesNotMatch(JSON.stringify(presentation), /server-ssh|12345678-/);
  assert.equal((await memory.recall({ threadId: "new-chat", resourceId: ownerId })).messages[0]?.id, "stored-user");
  assert.equal((await target("new-chat", ssh.id)).workspaceKey, local.workspaceKey);
  const repeatedMove = await moveChatServer(memory, ownerId, "new-chat", local.id, catalog(local.id));
  assert.equal(chatServerPresentation(repeatedMove, catalog(local.id)).serverNotices.length, 1);
  await assert.rejects(moveChatServer(memory, ownerId, "new-chat", "d".repeat(64), catalog(local.id)), { code: "server_unavailable" });
  await memory.createThread({ threadId: "legacy-evidence", resourceId: ownerId });
  await memory.createThread({ threadId: "legacy-empty", resourceId: ownerId });
  await createArtifactCitationEvidence({ ownerId, threadId: "legacy-evidence", workspaceKey: ssh.workspaceKey });
  await createArtifactCitationEvidence({ ownerId: "other", threadId: "legacy-empty", workspaceKey: ssh.workspaceKey });
  await createArtifactCitationEvidence({ ownerId, threadId: "legacy-conflict", workspaceKey: ssh.workspaceKey });
  await createArtifactCitationEvidence({ ownerId, threadId: "legacy-conflict", workspaceKey: local.workspaceKey });
  for (const [threadId, key] of await readRecordedChatWorkspaces(ownerId)) evidence.set(threadId, key);
  assert.equal(evidence.has("legacy-empty"), false);
  assert.equal(evidence.get("legacy-conflict"), null);
  assert.equal((await target("legacy-evidence")).workspaceKey, ssh.workspaceKey);
  assert.equal(readThreadServer((await memory.getThreadById({ threadId: "legacy-evidence" }))?.metadata)?.backfilled, true);
  const old = await memory.createThread({ threadId: "list-legacy", resourceId: ownerId });
  const migrated = await backfillChatServer(memory, ownerId, old, new Map([[old.id, ssh.workspaceKey]]));
  assert.equal(migrated?.updatedAt.getTime(), old.updatedAt.getTime());
  await memory.createThread({ threadId: "browser-legacy", resourceId: ownerId });
  const browserFixture = { memory, catalog: async () => catalog(local.id), evidence: async () => new Map([["browser-legacy", ssh.workspaceKey]]) };
  assert.equal(await resolveBrowserChatWorkspace(ownerId, "browser-legacy", "browser-browser", browserFixture), ssh.workspaceKey);
  await assert.rejects(resolveBrowserChatWorkspace(ownerId, "browser-legacy", local.id, browserFixture), { code: "server_mismatch" });
  assert.equal(chatServerPresentation(await memory.getThreadById({ threadId: "legacy-empty" }), catalog(local.id)).serverId, null);
  await assert.rejects(target("legacy-empty", ssh.id), { code: "server_assignment_required" });
  assert.equal((await target("legacy-empty", ssh.id, { confirmServerAssignment: true })).workspaceKey, ssh.workspaceKey);
  assert.equal((await target("new-all", "all")).workspaceKey, local.workspaceKey);
  const oldBrowser = { workspaceMode: "browser", workspaceConnectionId: "mounted", workspaceRoot: "." };
  assert.equal((await target("ide-browser", ssh.id, oldBrowser, true)).workspaceKey, "browser-browser");
  assert.equal((await target("ide-browser", local.id, oldBrowser, true)).workspaceMode, "browser");
  console.log("Chat server persistence, owner checks, moves and evidence-only backfill passed.");
} finally {
  await storage.close();
  await rm(fixture, { recursive: true, force: true });
}
