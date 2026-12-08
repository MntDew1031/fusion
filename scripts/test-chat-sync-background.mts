import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { mock } from "node:test";
import { pathToFileURL } from "node:url";
import { createClient } from "@libsql/client";
import { LibSQLStore } from "@mastra/libsql";
import { handleChatSync } from "../src/lib/native-auth/chat-sync";
import { seedChatSyncFixture } from "./chat-sync-synthetic-fixture";

const root = await mkdtemp(path.join(tmpdir(), "fusion-chat-background-"));
const url = pathToFileURL(path.join(root, "synthetic.db"));
const client = createClient({ url: url.href });
const store = new LibSQLStore({ id: "synthetic-chat-background", client });
const issuer = "https://synthetic-background.example.test";
const owners = ["synthetic-background-a", "synthetic-background-b", "synthetic-background-third"];
const now = 1_800_000_000_000;
const pending: Array<() => Promise<void>> = [];
const call = (owner: string, query = "?snapshot=1&limit=2") => handleChatSync(
  new Request(issuer + "/api/native/v1/chat-sync" + query), owner, issuer,
  undefined, Date.now(), { url, schedule: (work) => { pending.push(work); } },
);
const count = async (table: string, owner: string) => Number((await client.execute({
  sql: `SELECT COUNT(*) AS count FROM ${table} WHERE owner=?`, args: [owner],
})).rows[0].count);
const busy = async (response: Response) => {
  assert.equal(response.status, 503);
  assert.equal(response.headers.get("retry-after"), "5");
  const body = await response.json();
  assert.equal(body.error.code, "snapshot_busy");
};

try {
  const memory = await store.getStore("memory");
  assert.ok(memory); await memory.init();
  for (const owner of owners.slice(0, 2)) {
    const chats = Array.from({ length: 3 }, (_, i) => ({ kind: "chat" as const,
      chatId: `${owner}-chat-${i}`, revision: "0".repeat(64), title: `Synthetic ${i}`,
      createdAt: now, updatedAt: now, pinned: false, archived: false }));
    await seedChatSyncFixture(client, owner, chats, 3, (i) => ({ kind: "message", chatId: chats[i].chatId,
      messageId: `${owner}-message-${i}`, createdAt: now, role: "user", text: `Synthetic message ${i}` }));
  }
  const tables = await client.execute({ sql: "SELECT name FROM sqlite_master WHERE type='table' AND name LIKE 'fusion_chat_sync_%'", args: [] });
  assert.equal(tables.rows.length, 0, "These probes must run before sync tables exist");
  const missingReceipt = await call(owners[0], `?operationId=${Date.now()}:${randomUUID()}`);
  assert.equal(missingReceipt.status, 404);
  assert.equal((await missingReceipt.json()).error.code, "operation_not_found");
  const missingSnapshot = await call(owners[0], `?snapshot=1&pageToken=${randomUUID()}:0`);
  assert.equal(missingSnapshot.status, 409);
  assert.equal((await missingSnapshot.json()).error.code, "snapshot_invalid");
  assert.equal(pending.length, 0, "missing reads must not schedule captures");
  mock.timers.enable({ apis: ["setTimeout", "Date"], now });
  await busy(await call(owners[0]));
  await busy(await call(owners[1]));
  assert.equal(pending.length, 2);
  await busy(await call(owners[0]));
  await busy(await call(owners[2]));
  assert.equal(pending.length, 2, "busy retries must not schedule extra captures");

  await pending[0]();
  const response = await call(owners[0]);
  assert.equal(response.status, 200, "completed capture must serve on retry");
  const first = await response.json();
  assert.equal(first.entries.length, 2);
  assert.equal(await count("fusion_chat_sync_snapshot_rows", owners[0]), 6);
  const repeat = await call(owners[0], `?snapshot=1&limit=2&pageToken=${first.snapshotId}:0`);
  assert.equal(repeat.status, 200);
  assert.deepEqual(await repeat.json(), first);
  const next = await call(owners[0], `?snapshot=1&limit=2&pageToken=${first.nextPageToken}`);
  assert.equal(next.status, 200);
  const second = await next.json();
  assert.equal(second.entries.length, 2);
  assert.deepEqual(await (await call(owners[0], `?snapshot=1&limit=2&pageToken=${first.nextPageToken}`)).json(), second);
  const last = await call(owners[0], `?snapshot=1&limit=2&pageToken=${second.nextPageToken}`);
  assert.equal(last.status, 200);
  const third = await last.json();
  assert.equal(third.entries.length, 2);
  assert.equal(third.nextPageToken, null);
  assert.ok(third.cursor);
  await client.execute({ sql: 'UPDATE mastra_threads SET title=? WHERE id=?', args: ["Changed after capture", `${owners[0]}-chat-0`] });
  assert.deepEqual(await (await call(owners[0], `?snapshot=1&limit=2&pageToken=${first.snapshotId}:0`)).json(), first,
    "lease rows must remain immutable after source changes");

  await pending[1]();
  assert.equal(await count("fusion_chat_sync_snapshot_rows", owners[1]), 6);
  mock.timers.tick(15 * 60 * 1_000);
  for (let attempt = 0; attempt < 200 &&
       (await count("fusion_chat_sync_snapshot_rows", owners[0])) +
       (await count("fusion_chat_sync_snapshot_rows", owners[1])) !== 0; attempt++) {
    await new Promise<void>((resolve) => setImmediate(resolve));
  }
  assert.equal(await count("fusion_chat_sync_snapshot_rows", owners[0]), 0);
  assert.equal(await count("fusion_chat_sync_snapshot_rows", owners[1]), 0,
    "abandoned completed capture must be physically reclaimed at lease expiry");
  assert.equal(await count("fusion_chat_sync_snapshots", owners[1]), 0);
  const expired = await call(owners[0], `?snapshot=1&limit=2&pageToken=${first.snapshotId}:0`);
  assert.equal(expired.status, 409);
  assert.equal((await expired.json()).error.code, "snapshot_invalid");
  console.log("Background chat sync admission, immutable paging, and 15-minute cleanup passed.");
} finally {
  mock.timers.reset();
  await store.close(); client.close();
  await rm(root, { recursive: true, force: true });
}
