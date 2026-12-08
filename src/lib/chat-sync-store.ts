import "server-only";

import { createHash, randomUUID } from "node:crypto";
import { setImmediate } from "node:timers/promises";
import { fileURLToPath } from "node:url";
import type { Client, Transaction } from "@libsql/client";
import LibSQLDatabase from "libsql/promise";
import { MessageList } from "@mastra/core/agent/message-list";
import { CHAT_SYNC_MAX_CHATS, CHAT_SYNC_MAX_MESSAGES, CHAT_SYNC_MAX_MESSAGE_BYTES, CHAT_SYNC_MAX_OWNER_BYTES, ChatSyncError, chatSyncEntry, type ChatSyncEntry, type ChatSyncChange, type ChatSyncApplyResult, type ChatSyncOwnerUsage } from "./chat-sync-contract";
import { chatThreadPresentation, withChatThreadPresentation } from "./chat-threads";
import { stripHiddenModelReasoning } from "./chat-message-safety";
import { persistedChatTimestamp } from "./chat-ui-types";

const RETENTION_MS = 30 * 24 * 60 * 60 * 1000;
const PAGE_SIZE = 64;
const RAW_MESSAGE_PAGE_BYTES = 8 * 1024 * 1024;
const SNAPSHOT_KIND_ORDER = "CASE kind WHEN 'message' THEN 1 ELSE 0 END";
const SNAPSHOT_ORDER = `chat_id,${SNAPSHOT_KIND_ORDER},position,entry_key`;
type Statement = Parameters<Transaction["execute"]>[0];
type SyncRow = Record<string, unknown>;
type LocalExecute = (statement: Statement | string) => Promise<{ rows: SyncRow[] }>;
type ChatSyncQueries = { execute(statement: Statement): ReturnType<LocalExecute>; batch(statements: Statement[]): Promise<unknown> };
type ChatEntry = Extract<ChatSyncEntry, { kind: "chat" }>;
type MessageEntry = Extract<ChatSyncEntry, { kind: "message" }>;
type SyncMetadata = { deletedAt?: number; summary?: ChatEntry["summary"] };

export class ChatSyncStoreError extends ChatSyncError {
  constructor(code: string, status = 409, actual?: ChatSyncOwnerUsage) { super(status, code, "Chat synchronization could not complete.", code === "feed_gap" ? "full_resync" : undefined, actual); }
}

export function chatSyncDeleted(metadata?: Record<string, unknown>) {
  return typeof (metadata?.fusionChatSync as SyncMetadata | undefined)?.deletedAt === "number";
}

function object(value: unknown): Record<string, unknown> {
  if (typeof value === "string") { try { value = JSON.parse(value); } catch { return {}; } }
  return value && typeof value === "object" && !Array.isArray(value) ? value as Record<string, unknown> : {};
}
function timestamp(value: unknown) {
  const time = persistedChatTimestamp(value);
  if (!time) throw new ChatSyncStoreError("invalid_stored_timestamp", 503);
  return Date.parse(time);
}
function key(entry: ChatSyncEntry) { return entry.kind === "message" ? `message:${entry.messageId}` : `chat:${entry.chatId}`; }
function comparable(entry: ChatSyncEntry) {
  entry = chatSyncEntry.parse(entry);
  if (entry.kind === "message" && entry.status === "completed") { const { status, ...legacy } = entry; entry = legacy; }
  return JSON.stringify(entry.kind === "chat" || entry.kind === "tombstone" ? { ...entry, revision: "" } : entry);
}
function messageProjection(row: SyncRow): MessageEntry | null {
  if (row.role !== "user" && row.role !== "assistant") return null;
  const content = object(row.content);
  const metadata = object(content.metadata);
  if (metadata.status === "streaming") return null;
  const safe = object(metadata.fusionChatSync);
  const parts = Array.isArray(content.parts) ? content.parts.map(object) : [];
  let text = parts.filter((part) => part.type === "text" && typeof part.text === "string")
    .map((part) => String(part.text)).filter((text) => !text.startsWith("[Fusion attachment:")).join("\n");
  if (!parts.length && typeof content.content === "string") text = content.content;
  if (row.role === "assistant") text = stripHiddenModelReasoning(text);
  const attachmentReferences = parts.filter((part) => part.type === "data-fusion-attachment").map((part) => {
    const data = object(part.data);
    return { fileName: String(data.name ?? ""), size: typeof data.bytes === "number" ? data.bytes : 0 };
  });
  // Only explicit safe sync summaries cross this boundary, never raw reasoning or tool payloads.
  const entry: MessageEntry = {
    kind: "message", chatId: String(row.thread_id), messageId: String(row.id),
    createdAt: timestamp(row.createdAt), role: row.role, text,
    ...(metadata.status === "error" ? { status: "failed" as const } : metadata.status === "cancelled" ? { status: "partial" as const } : safe.status === "completed" ? { status: "completed" as const } : {}),
    ...(typeof safe.reasoningSummary === "string" ? { reasoningSummary: safe.reasoningSummary } : {}),
    ...(Array.isArray(safe.citations) ? { citations: safe.citations as MessageEntry["citations"] } : {}),
    ...(Array.isArray(safe.toolSummaries) ? { toolSummaries: safe.toolSummaries as string[] } : {}),
    ...(safe.attachmentDetailsUnavailable === true ? { attachmentDetailsUnavailable: true as const } : {}),
    ...(Array.isArray(safe.attachments) ? { attachments: safe.attachments as MessageEntry["attachments"] } : attachmentReferences.length ? { attachments: attachmentReferences } : {}),
  };
  if (Buffer.byteLength(JSON.stringify(entry)) > CHAT_SYNC_MAX_MESSAGE_BYTES) throw new ChatSyncStoreError("message_too_large", 413);
  return entry;
}
function chatProjection(row: SyncRow, revision = createHash("sha256").update(randomUUID()).digest("hex")): ChatSyncEntry {
  const metadata = object(row.metadata);
  const sync = object(metadata.fusionChatSync) as SyncMetadata;
  if (sync.deletedAt) return { kind: "tombstone", chatId: String(row.id), revision, deletedAt: sync.deletedAt };
  const presentation = chatThreadPresentation(metadata);
  return {
    kind: "chat", chatId: String(row.id), revision, title: String(row.title || "Fusion session"),
    createdAt: timestamp(row.createdAt), updatedAt: timestamp(row.updatedAt),
    pinned: presentation.pinned, archived: presentation.archived,
    ...(sync.summary ? { summary: sync.summary } : {}),
  };
}

const schema = [
  `CREATE TABLE IF NOT EXISTS fusion_chat_sync_generations (owner TEXT PRIMARY KEY, generation TEXT NOT NULL)`,
  `CREATE TABLE IF NOT EXISTS fusion_chat_sync_current (owner TEXT NOT NULL, entry_key TEXT NOT NULL, chat_id TEXT NOT NULL, kind TEXT NOT NULL, entry TEXT NOT NULL, position INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(owner, entry_key))`,
  `CREATE TABLE IF NOT EXISTS fusion_chat_sync_journal (sequence INTEGER NOT NULL, owner TEXT NOT NULL, entry TEXT NOT NULL, recorded_at INTEGER NOT NULL, PRIMARY KEY(owner,sequence))`,
  `CREATE INDEX IF NOT EXISTS fusion_chat_sync_journal_owner ON fusion_chat_sync_journal(owner, sequence)`,
  `CREATE INDEX IF NOT EXISTS fusion_chat_sync_current_chat ON fusion_chat_sync_current(owner, chat_id)`,
  `CREATE INDEX IF NOT EXISTS fusion_chat_sync_current_identity ON fusion_chat_sync_current(entry_key)`,
  `CREATE INDEX IF NOT EXISTS fusion_chat_sync_current_chat_identity ON fusion_chat_sync_current(chat_id, kind)`,
  `CREATE INDEX IF NOT EXISTS fusion_chat_sync_snapshot_order ON fusion_chat_sync_current(owner,${SNAPSHOT_ORDER})`,
  `CREATE TABLE IF NOT EXISTS fusion_chat_sync_heads (owner TEXT PRIMARY KEY, sequence INTEGER NOT NULL, floor INTEGER NOT NULL DEFAULT 0)`,
  `CREATE TABLE IF NOT EXISTS fusion_chat_sync_receipts (owner TEXT NOT NULL, operation_id TEXT NOT NULL, fingerprint TEXT NOT NULL, receipt TEXT NOT NULL, PRIMARY KEY(owner, operation_id))`,
  `CREATE TABLE IF NOT EXISTS fusion_chat_sync_snapshots (owner TEXT PRIMARY KEY, id TEXT NOT NULL, value TEXT NOT NULL, expires_at INTEGER NOT NULL)`,
  `CREATE INDEX IF NOT EXISTS fusion_chat_sync_snapshot_expiry ON fusion_chat_sync_snapshots(expires_at)`,
  `CREATE TABLE IF NOT EXISTS fusion_chat_sync_thread_writes (thread_id TEXT PRIMARY KEY)`,
  `CREATE TRIGGER IF NOT EXISTS fusion_chat_sync_metadata_update BEFORE UPDATE ON mastra_threads WHEN NOT EXISTS(SELECT 1 FROM fusion_chat_sync_thread_writes WHERE thread_id=OLD.id) AND (json_extract(OLD.metadata,'$.fusionChatSync') IS NOT json_extract(NEW.metadata,'$.fusionChatSync') OR json_extract(OLD.metadata,'$.fusionPresentation') IS NOT json_extract(NEW.metadata,'$.fusionPresentation')) BEGIN SELECT RAISE(ABORT, 'chat_metadata_conflict'); END`,
  `CREATE TRIGGER IF NOT EXISTS fusion_chat_sync_metadata_replace BEFORE INSERT ON mastra_threads WHEN NOT EXISTS(SELECT 1 FROM fusion_chat_sync_thread_writes WHERE thread_id=NEW.id) AND EXISTS(SELECT 1 FROM mastra_threads t WHERE t.id=NEW.id AND (json_extract(t.metadata,'$.fusionChatSync') IS NOT json_extract(NEW.metadata,'$.fusionChatSync') OR json_extract(t.metadata,'$.fusionPresentation') IS NOT json_extract(NEW.metadata,'$.fusionPresentation'))) BEGIN SELECT RAISE(ABORT, 'chat_metadata_conflict'); END`,
  `CREATE TRIGGER IF NOT EXISTS fusion_chat_sync_no_chat_reuse BEFORE INSERT ON mastra_threads WHEN EXISTS(SELECT 1 FROM fusion_chat_sync_current WHERE chat_id=NEW.id AND kind='tombstone') BEGIN SELECT RAISE(ABORT, 'chat_deleted'); END`,
  `CREATE TRIGGER IF NOT EXISTS fusion_chat_sync_no_message_reuse BEFORE INSERT ON mastra_messages WHEN NOT EXISTS(SELECT 1 FROM mastra_messages WHERE id=NEW.id) AND EXISTS(SELECT 1 FROM fusion_chat_sync_current WHERE entry_key='message:'||NEW.id) BEGIN SELECT RAISE(ABORT, 'message_id_conflict'); END`,
  `CREATE TRIGGER IF NOT EXISTS fusion_chat_sync_message_identity BEFORE UPDATE ON mastra_messages WHEN NEW.id!=OLD.id OR NEW.thread_id!=OLD.thread_id OR NEW."resourceId" IS NOT OLD."resourceId" BEGIN SELECT RAISE(ABORT, 'message_id_conflict'); END`,
  `CREATE TRIGGER IF NOT EXISTS fusion_chat_sync_keep_tombstone BEFORE UPDATE ON mastra_threads WHEN json_extract(NEW.metadata,'$.fusionChatSync.deletedAt') IS NULL AND EXISTS(SELECT 1 FROM fusion_chat_sync_current c WHERE c.owner=OLD."resourceId" AND c.chat_id=OLD.id AND c.kind='tombstone') BEGIN SELECT RAISE(ABORT, 'chat_deleted'); END`,
  `CREATE TABLE IF NOT EXISTS fusion_chat_sync_snapshot_rows (owner TEXT NOT NULL, position INTEGER NOT NULL, entry TEXT NOT NULL, PRIMARY KEY(owner, position))`,
  `CREATE TABLE IF NOT EXISTS fusion_chat_sync_reconciled (owner TEXT PRIMARY KEY)`,
  `CREATE TABLE IF NOT EXISTS fusion_chat_sync_dirty_chats (owner TEXT NOT NULL, chat_id TEXT NOT NULL, PRIMARY KEY(owner,chat_id))`,
  `CREATE TRIGGER IF NOT EXISTS fusion_chat_sync_dirty_thread_replace BEFORE INSERT ON mastra_threads
    BEGIN INSERT INTO fusion_chat_sync_dirty_chats(owner,chat_id)
    SELECT t."resourceId",t.id FROM mastra_threads t JOIN fusion_chat_sync_reconciled r ON r.owner=t."resourceId"
    WHERE t.id=NEW.id AND t."resourceId" IS NOT NEW."resourceId"
    AND NOT EXISTS(SELECT 1 FROM fusion_chat_sync_dirty_chats d WHERE d.owner=t."resourceId" AND d.chat_id=t.id); END`,
  ...["mastra_threads", "mastra_messages"].flatMap((table) => {
    const chat = table === "mastra_threads" ? "id" : "thread_id";
    return ["INSERT", "UPDATE", "DELETE"].map((change) => {
      const rows = change === "UPDATE" ? ["OLD", "NEW"] : [change === "DELETE" ? "OLD" : "NEW"];
      const changes = rows.map((row) => `INSERT INTO fusion_chat_sync_dirty_chats(owner,chat_id)
        SELECT ${row}."resourceId",${row}.${chat} WHERE ${row}.${chat} IS NOT NULL
        AND EXISTS(SELECT 1 FROM fusion_chat_sync_reconciled WHERE owner=${row}."resourceId")
        AND NOT EXISTS(SELECT 1 FROM fusion_chat_sync_dirty_chats d WHERE d.owner=${row}."resourceId" AND d.chat_id=${row}.${chat});`);
      return `CREATE TRIGGER IF NOT EXISTS fusion_chat_sync_dirty_${table}_${change}
        AFTER ${change} ON ${table} BEGIN ${changes.join(" ")} END`;
    });
  }),
];

export class ChatSyncTransaction {
  private readonly tx: ChatSyncQueries;
  private readonly owner: string;
  private published = false;
  constructor(tx: ChatSyncQueries, owner: string) { this.tx = tx; this.owner = owner; }

  async generation() {
    await this.tx.execute({ sql: "INSERT OR IGNORE INTO fusion_chat_sync_generations(owner,generation) VALUES(?,?)", args: [this.owner, randomUUID()] });
    const { rows } = await this.tx.execute({ sql: "SELECT generation FROM fusion_chat_sync_generations WHERE owner=?", args: [this.owner] });
    return String(rows[0].generation);
  }
  async current(entryKey: string): Promise<ChatSyncEntry | null> {
    const { rows } = await this.tx.execute({ sql: "SELECT entry FROM fusion_chat_sync_current WHERE owner=? AND entry_key=?", args: [this.owner, entryKey] });
    return rows[0] ? JSON.parse(String(rows[0].entry)) as ChatSyncEntry : null;
  }
  private async publish(entry: ChatSyncEntry) {
    const position = entry.kind === "message" ? Number((await this.tx.execute({ sql: "SELECT rowid AS position FROM mastra_messages WHERE id=?", args: [entry.messageId] })).rows[0]?.position ?? 0) : 0;
    return (await this.publishPage([{ entry, position }]))[0];
  }
  private async publishPage(page: { entry: ChatSyncEntry; position: number }[]) {
    if (!page.length) return [];
    const { rows } = await this.tx.execute({ sql: `SELECT entry_key,entry FROM fusion_chat_sync_current WHERE owner=? AND entry_key IN (${page.map(() => "?").join(",")})`, args: [this.owner, ...page.map(({ entry }) => key(entry))] });
    const currentByKey = new Map(rows.map((row) => [String(row.entry_key), JSON.parse(String(row.entry)) as ChatSyncEntry]));
    const writes: [string, string, string, string, string, number][] = [];
    const journal: [string, number, string, number][] = [];
    let sequence = await this.head();
    const result: ChatSyncEntry[] = [];
    for (const item of page) {
      let { entry } = item;
      if (!chatSyncEntry.safeParse(entry).success) throw new ChatSyncStoreError("invalid_stored_entry", 503);
      const current = currentByKey.get(key(entry));
      if (current && comparable(current) === comparable(entry)) { result.push(current); continue; }
      if (current?.kind === "chat" && entry.kind === "chat" && comparable({ ...current, updatedAt: 0 }) === comparable({ ...entry, updatedAt: 0 })) entry = { ...entry, revision: current.revision };
      if (current?.kind === "message" && entry.kind === "message") throw new ChatSyncStoreError("message_id_conflict");
      const serialized = JSON.stringify(entry);
      writes.push([this.owner, key(entry), entry.chatId, entry.kind, serialized, item.position]);
      journal.push([this.owner, ++sequence, serialized, Date.now()]);
      currentByKey.set(key(entry), entry);
      result.push(entry);
    }
    if (writes.length) {
      await this.tx.batch([
        { sql: `INSERT INTO fusion_chat_sync_current(owner,entry_key,chat_id,kind,entry,position)
          VALUES ${writes.map(() => "(?,?,?,?,?,?)").join(",")}
          ON CONFLICT(owner,entry_key) DO UPDATE SET kind=excluded.kind,entry=excluded.entry,position=excluded.position`, args: writes.flat() },
        { sql: `INSERT INTO fusion_chat_sync_journal(owner,sequence,entry,recorded_at)
          VALUES ${journal.map(() => "(?,?,?,?)").join(",")}`, args: journal.flat() },
        { sql: "INSERT INTO fusion_chat_sync_heads(owner,sequence) VALUES(?,?) ON CONFLICT(owner) DO UPDATE SET sequence=excluded.sequence", args: [this.owner, sequence] },
      ]);
      this.published = true;
    }
    return result;
  }
  async head() {
    const { rows } = await this.tx.execute({ sql: "SELECT sequence FROM fusion_chat_sync_heads WHERE owner=?", args: [this.owner] });
    return Number(rows[0]?.sequence ?? 0);
  }
  private async thread(id: string) {
    const { rows } = await this.tx.execute({ sql: `SELECT id,"resourceId",title,json(metadata) AS metadata,"createdAt","updatedAt" FROM mastra_threads WHERE id=?`, args: [id] });
    return rows[0];
  }
  private async writeThread(chatId: string, statement: Parameters<Transaction["execute"]>[0]) {
    await this.tx.execute({ sql: "INSERT INTO fusion_chat_sync_thread_writes(thread_id) VALUES(?)", args: [chatId] });
    try { return await this.tx.execute(statement); }
    finally { await this.tx.execute({ sql: "DELETE FROM fusion_chat_sync_thread_writes WHERE thread_id=?", args: [chatId] }); }
  }
  async patchPresentation(chatId: string, patch: { title?: string; pinned?: boolean; archived?: boolean }) {
    const current = await this.reconcileChat(chatId);
    if (!current || current.kind !== "chat") throw new ChatSyncStoreError("chat_unavailable", 404);
    const existing = (await this.thread(chatId))!;
    const metadata = withChatThreadPresentation(object(existing.metadata), {
      ...(patch.pinned === undefined ? {} : { pinned: patch.pinned }),
      ...(patch.archived === undefined ? {} : { archived: patch.archived }),
      ...(patch.title === undefined ? {} : { renamed: true }),
    });
    await this.writeThread(chatId, { sql: `UPDATE mastra_threads SET title=?,metadata=jsonb(?),"updatedAt"=? WHERE id=? AND "resourceId"=?`, args: [patch.title ?? String(existing.title), JSON.stringify(metadata), new Date().toISOString(), chatId, this.owner] });
    const row = (await this.thread(chatId))!;
    await this.publish(chatProjection(row));
    return { id: chatId, resourceId: this.owner, title: String(row.title), metadata: object(row.metadata), createdAt: new Date(timestamp(row.createdAt)), updatedAt: new Date(timestamp(row.updatedAt)) };
  }
  async reconcileChat(chatId: string) {
    const row = await this.thread(chatId);
    if (!row) return null;
    if (row.resourceId !== this.owner) throw new ChatSyncStoreError("chat_unavailable", 404);
    return this.publish(chatProjection(row));
  }
  async validateCommit() {
    if (this.published) await this.assertOwnerLimits();
  }
  async assertOwnerLimits() {
    const { rows } = await this.tx.execute({ sql: `SELECT SUM(CASE WHEN kind!='message' THEN 1 ELSE 0 END) AS chats,SUM(CASE WHEN kind='message' THEN 1 ELSE 0 END) AS messages,COALESCE(SUM(octet_length(entry)),0) AS bytes FROM fusion_chat_sync_current WHERE owner=?`, args: [this.owner] });
    if (Number(rows[0].chats) > CHAT_SYNC_MAX_CHATS || Number(rows[0].messages) > CHAT_SYNC_MAX_MESSAGES || Number(rows[0].bytes) > CHAT_SYNC_MAX_OWNER_BYTES) throw new ChatSyncStoreError("owner_limit", 413, { chats: Number(rows[0].chats), messages: Number(rows[0].messages), bytes: Number(rows[0].bytes) });
  }
  private async assertRawOwnerCounts(addedChats = 0, addedMessages = 0) {
    const counts = await this.tx.execute({ sql: `SELECT (SELECT COUNT(*) FROM mastra_threads WHERE "resourceId"=?) AS chats,(SELECT COUNT(*) FROM mastra_messages WHERE "resourceId"=?) AS messages`, args: [this.owner, this.owner] });
    const actual = { chats: Number(counts.rows[0].chats) + addedChats, messages: Number(counts.rows[0].messages) + addedMessages };
    if (actual.chats > CHAT_SYNC_MAX_CHATS || actual.messages > CHAT_SYNC_MAX_MESSAGES) throw new ChatSyncStoreError("owner_limit", 413, actual);
  }
  private async browserMessagePage(after: number, chatId?: string) {
    // Raw browser rows may include tool payloads discarded by the portable projection.
    const scope = chatId === undefined
      ? "AND json_extract(t.metadata,'$.fusionChatSync.deletedAt') IS NULL"
      : "AND m.thread_id=?";
    const args = [this.owner, this.owner, after, ...(chatId === undefined ? [] : [chatId]), PAGE_SIZE, RAW_MESSAGE_PAGE_BYTES];
    return this.tx.execute({ sql: `WITH keys AS (
      SELECT m.rowid AS id,COALESCE(octet_length(m.content),0) AS bytes
      FROM mastra_messages m JOIN mastra_threads t ON t.id=m.thread_id
      WHERE m."resourceId"=? AND t."resourceId"=? AND m.rowid>? ${scope}
      ORDER BY m.rowid LIMIT ?
    ), prefix AS (
      SELECT id,SUM(bytes) OVER (ORDER BY id ROWS UNBOUNDED PRECEDING) AS page_bytes,ROW_NUMBER() OVER (ORDER BY id) AS ordinal
      FROM keys
    )
    SELECT p.id AS sync_order,m.id,m.thread_id,m.content,m.role,m."createdAt"
    FROM prefix p JOIN mastra_messages m ON m.rowid=p.id
    WHERE p.page_bytes<=? OR p.ordinal=1 ORDER BY p.id`, args });
  }
  async reconcile() {
    await this.assertRawOwnerCounts();
    const { rows } = await this.tx.execute({ sql: "SELECT 1 FROM fusion_chat_sync_reconciled WHERE owner=?", args: [this.owner] });
    if (rows.length) await this.reconcileDirtyChats();
    else {
      await this.reconcileInventory();
      await this.tx.execute({ sql: "INSERT INTO fusion_chat_sync_reconciled(owner) VALUES(?)", args: [this.owner] });
      await this.tx.execute({ sql: "DELETE FROM fusion_chat_sync_dirty_chats WHERE owner=?", args: [this.owner] });
    }
    await this.assertOwnerLimits();
    const expired = await this.tx.execute({ sql: "SELECT MAX(sequence) AS floor FROM fusion_chat_sync_journal WHERE owner=? AND recorded_at<?", args: [this.owner, Date.now() - RETENTION_MS] });
    if (expired.rows[0]?.floor !== null) {
      await this.tx.execute({ sql: "UPDATE fusion_chat_sync_heads SET floor=MAX(floor,?) WHERE owner=?", args: [Number(expired.rows[0].floor), this.owner] });
      await this.tx.execute({ sql: "DELETE FROM fusion_chat_sync_journal WHERE owner=? AND recorded_at<?", args: [this.owner, Date.now() - RETENTION_MS] });
    }
  }
  private async reconcileDirtyChats() {
    for (;;) {
      const { rows } = await this.tx.execute({ sql: "SELECT chat_id FROM fusion_chat_sync_dirty_chats WHERE owner=? ORDER BY chat_id LIMIT ?", args: [this.owner, PAGE_SIZE] });
      if (!rows.length) break;
      for (const row of rows) {
        const id = String(row.chat_id);
        const thread = await this.thread(id);
        if (thread?.resourceId === this.owner) {
          const entry = await this.publish(chatProjection(thread));
          if (entry.kind === "chat") await this.reconcileMessages(id);
        } else {
          const prior = await this.current(`chat:${id}`);
          if (prior?.kind === "chat") await this.publish(this.removedChat(id));
        }
      }
      await this.tx.execute({ sql: `DELETE FROM fusion_chat_sync_dirty_chats WHERE owner=? AND chat_id IN (${rows.map(() => "?").join(",")})`,
        args: [this.owner, ...rows.map((row) => String(row.chat_id))] });
    }
  }
  private removedChat(id: string): ChatSyncEntry {
    return { kind: "tombstone", chatId: id, revision: createHash("sha256").update(randomUUID()).digest("hex"), deletedAt: Date.now() };
  }
  private async reconcileInventory() {
    let after = "";
    for (;;) {
      const { rows } = await this.tx.execute({ sql: `SELECT id,title,json(metadata) AS metadata,"createdAt","updatedAt" FROM mastra_threads WHERE "resourceId"=? AND id>? ORDER BY id LIMIT ?`, args: [this.owner, after, PAGE_SIZE] });
      await this.publishPage(rows.map((row) => ({ entry: chatProjection(row), position: 0 })));
      if (rows.length < PAGE_SIZE) break;
      after = String(rows.at(-1)!.id);
    }
    for (;;) {
      const missing = await this.tx.execute({ sql: `SELECT c.chat_id FROM fusion_chat_sync_current c LEFT JOIN mastra_threads t ON t.id=c.chat_id AND t."resourceId"=c.owner WHERE c.owner=? AND c.kind='chat' AND t.id IS NULL LIMIT ?`, args: [this.owner, PAGE_SIZE] });
      for (const row of missing.rows) await this.publish(this.removedChat(String(row.chat_id)));
      if (missing.rows.length < PAGE_SIZE) break;
    }
    await this.reconcileMessages();
  }
  private async reconcileMessages(chatId?: string) {
    let messageAfter = 0;
    for (;;) {
      const { rows } = await this.browserMessagePage(messageAfter, chatId);
      if (!rows.length) break;
      await this.publishPage(rows.flatMap((row) => { const entry = messageProjection(row); return entry ? [{ entry, position: Number(row.sync_order) }] : []; }));
      messageAfter = Number(rows.at(-1)!.sync_order);
    }
  }
  async entries(): Promise<ChatSyncEntry[]> {
    const { rows } = await this.tx.execute({ sql: `SELECT entry FROM fusion_chat_sync_current WHERE owner=? ORDER BY ${SNAPSHOT_ORDER} LIMIT ?`, args: [this.owner, PAGE_SIZE + 1] });
    if (rows.length > PAGE_SIZE) throw new ChatSyncStoreError("inventory_requires_paging");
    return rows.map((row) => JSON.parse(String(row.entry)) as ChatSyncEntry);
  }
  async changes(after: number, limit: number) {
    const { rows: heads } = await this.tx.execute({ sql: "SELECT sequence,floor FROM fusion_chat_sync_heads WHERE owner=?", args: [this.owner] });
    if (after < Number(heads[0]?.floor ?? 0) || after > Number(heads[0]?.sequence ?? 0)) throw new ChatSyncStoreError("feed_gap");
    const { rows } = await this.tx.execute({ sql: "SELECT sequence,entry FROM fusion_chat_sync_journal WHERE owner=? AND sequence>? ORDER BY sequence LIMIT ?", args: [this.owner, after, Math.min(200, limit)] });
    return rows.map((row) => ({ sequence: Number(row.sequence), entry: JSON.parse(String(row.entry)) as ChatSyncEntry }));
  }
  async receipt(operationId: string) {
    const { rows } = await this.tx.execute({ sql: "SELECT fingerprint,receipt FROM fusion_chat_sync_receipts WHERE owner=? AND operation_id=?", args: [this.owner, operationId] });
    return rows[0] ? { fingerprint: String(rows[0].fingerprint), receipt: JSON.parse(String(rows[0].receipt)) as unknown } : null;
  }
  async recordReceipt(operationId: string, fingerprint: string, receipt: unknown) {
    await this.tx.execute({ sql: "DELETE FROM fusion_chat_sync_receipts WHERE owner=? AND CAST(substr(operation_id,1,13) AS INTEGER)>0 AND CAST(substr(operation_id,1,13) AS INTEGER)<?", args: [this.owner, Date.now() - 7 * 24 * 60 * 60 * 1000] });
    await this.tx.execute({ sql: "INSERT INTO fusion_chat_sync_receipts(owner,operation_id,fingerprint,receipt) VALUES(?,?,?,?)", args: [this.owner, operationId, fingerprint, JSON.stringify(receipt)] });
  }
  async saveSnapshot(id: string, value: unknown, expiresAt: number) {
    const now = Date.now();
    await this.tx.execute({ sql: "DELETE FROM fusion_chat_sync_snapshot_rows WHERE owner=? OR owner IN (SELECT owner FROM fusion_chat_sync_snapshots WHERE expires_at<=?)", args: [this.owner, now] });
    await this.tx.execute({ sql: "DELETE FROM fusion_chat_sync_snapshots WHERE expires_at<=?", args: [now] });
    await this.tx.execute({ sql: "INSERT INTO fusion_chat_sync_snapshots(owner,id,value,expires_at) VALUES(?,?,?,?) ON CONFLICT(owner) DO UPDATE SET id=excluded.id,value=excluded.value,expires_at=excluded.expires_at", args: [this.owner, id, JSON.stringify(value), expiresAt] });
    let after: [string, number, number, string] = ["", -1, -1, ""];
    let position = 0;
    for (;;) {
      const { rows } = await this.tx.execute({ sql: `SELECT chat_id,${SNAPSHOT_KIND_ORDER} AS kind_order,position,entry_key
        FROM fusion_chat_sync_current c INDEXED BY fusion_chat_sync_snapshot_order
        WHERE owner=? AND (${SNAPSHOT_ORDER})>(?,?,?,?)
          AND (kind!='message' OR NOT EXISTS(SELECT 1 FROM fusion_chat_sync_current t WHERE t.owner=c.owner AND t.chat_id=c.chat_id AND t.kind='tombstone'))
        ORDER BY ${SNAPSHOT_ORDER} LIMIT ?`, args: [this.owner, ...after, PAGE_SIZE] });
      if (!rows.length) break;
      // Copy payloads on disk; the server sees only the keys of one page.
      await this.tx.execute({ sql: `INSERT INTO fusion_chat_sync_snapshot_rows(owner,position,entry)
        SELECT c.owner,?+CAST(k.key AS INTEGER),c.entry
        FROM json_each(?) k CROSS JOIN fusion_chat_sync_current c ON c.owner=? AND c.entry_key=k.value`,
        args: [position, JSON.stringify(rows.map((row) => row.entry_key)), this.owner] });
      position += rows.length;
      const last = rows.at(-1)!;
      after = [String(last.chat_id), Number(last.kind_order), Number(last.position), String(last.entry_key)];
    }
  }
  async expireSnapshot(id: string, now: number) {
    await this.tx.execute({ sql: `DELETE FROM fusion_chat_sync_snapshot_rows WHERE owner=? AND EXISTS(
      SELECT 1 FROM fusion_chat_sync_snapshots WHERE owner=? AND id=? AND expires_at<=?)`,
      args: [this.owner, this.owner, id, now] });
    await this.tx.execute({ sql: "DELETE FROM fusion_chat_sync_snapshots WHERE owner=? AND id=? AND expires_at<=?",
      args: [this.owner, id, now] });
  }
  async snapshot(id: string, now: number): Promise<unknown | null> {
    const { rows } = await this.tx.execute({ sql: "SELECT value FROM fusion_chat_sync_snapshots WHERE owner=? AND id=? AND expires_at>?", args: [this.owner, id, now] });
    return rows[0] ? JSON.parse(String(rows[0].value)) : null;
  }
  async snapshotEntries(id: string, position: number, limit: number, now = Date.now()): Promise<ChatSyncEntry[]> {
    const { rows } = await this.tx.execute({ sql: `SELECT r.entry FROM fusion_chat_sync_snapshot_rows r JOIN fusion_chat_sync_snapshots s ON s.owner=r.owner WHERE r.owner=? AND s.id=? AND s.expires_at>? AND r.position>=? ORDER BY r.position LIMIT ?`, args: [this.owner, id, now, position, Math.min(200, limit)] });
    return rows.map((row) => JSON.parse(String(row.entry)) as ChatSyncEntry);
  }
  async apply(change: ChatSyncChange): Promise<ChatSyncApplyResult> {
    const chatId = change.kind === "write" ? change.entry.chatId : change.chatId;
    const row = await this.thread(chatId);
    const current = await this.current(`chat:${chatId}`);
    const revision = current && current.kind !== "message" ? current.revision : undefined;
    const messageId = change.kind === "write" && change.entry.kind === "message" ? change.entry.messageId : undefined;
    const conflict = (code: string): ChatSyncApplyResult => ({ status: "conflict", chatId, ...(messageId ? { messageId } : {}), ...(revision ? { currentRevision: revision } : {}), code });
    if (row && row.resourceId !== this.owner) return conflict("chat_unavailable");
    if (change.kind === "write" && change.entry.kind === "message") {
      if (!row || current?.kind !== "chat") return conflict("chat_unavailable");
      if (change.expectedRevision !== null) return conflict("invalid_message_revision");
      const existing = await this.tx.execute({ sql: "SELECT * FROM mastra_messages WHERE id=?", args: [change.entry.messageId] });
      if (existing.rows[0]) {
        const stored = existing.rows[0];
        if (stored.resourceId !== this.owner || stored.thread_id !== chatId) return conflict("message_id_conflict");
        const entry = messageProjection(stored);
        return entry && comparable(entry) === comparable(change.entry)
          ? { status: "unchanged", chatId, messageId: change.entry.messageId } : conflict("message_id_conflict");
      }
      if (await this.current(`message:${change.entry.messageId}`)) return conflict("message_id_conflict");
      if (change.entry.role === "assistant" && stripHiddenModelReasoning(change.entry.text) !== change.entry.text) return conflict("unsafe_message_text");
      await this.assertRawOwnerCounts(0, 1);
      if (Buffer.byteLength(JSON.stringify(change.entry)) > CHAT_SYNC_MAX_MESSAGE_BYTES) throw new ChatSyncStoreError("message_too_large", 413);
      const entry = change.entry;
      const parts = [{ type: "text" as const, text: entry.text }];
      const [message] = new MessageList({ threadId: chatId, resourceId: this.owner }).add([{
        id: entry.messageId, role: entry.role, parts,
        metadata: { status: entry.status === "failed" ? "error" : entry.status === "partial" ? "cancelled" : "complete", fusionChatSync: { status: entry.status, attachmentDetailsUnavailable: entry.attachmentDetailsUnavailable, reasoningSummary: entry.reasoningSummary, citations: entry.citations, toolSummaries: entry.toolSummaries, attachments: entry.attachments } },
      }], "input").get.all.db();
      await this.tx.execute({ sql: `INSERT INTO mastra_messages(id,thread_id,content,role,type,"createdAt","resourceId") VALUES(?,?,?,?,?,?,?)`, args: [entry.messageId, chatId, JSON.stringify(message.content), entry.role, "v2", new Date(entry.createdAt).toISOString(), this.owner] });
      if (entry.createdAt > timestamp(row.updatedAt)) {
        await this.tx.execute({ sql: `UPDATE mastra_threads SET "updatedAt"=? WHERE id=? AND "resourceId"=?`, args: [new Date(entry.createdAt).toISOString(), chatId, this.owner] });
        await this.publish(chatProjection((await this.thread(chatId))!));
      }
      await this.publish(entry);
      return { status: "applied", chatId, messageId: entry.messageId };
    }
    if ((change.expectedRevision ?? null) !== (revision ?? null)) return conflict("revision_conflict");
    const metadata = object(row?.metadata);
    if (change.kind === "write") {
      const entry = change.entry as ChatEntry;
      if (current?.kind === "tombstone") return conflict("chat_deleted");
      if (row && timestamp(row.createdAt) !== entry.createdAt) return conflict("chat_identity_conflict");
      if (current?.kind === "chat" && comparable(current) === comparable(entry)) return { status: "unchanged", chatId, revision: current.revision };
      if (!row) await this.assertRawOwnerCounts(1, 0);
      const nextMetadata = withChatThreadPresentation({ ...metadata, fusionChatSync: { ...object(metadata.fusionChatSync), summary: entry.summary } }, { pinned: entry.pinned, archived: entry.archived, renamed: true });
      await this.writeThread(chatId, { sql: `INSERT INTO mastra_threads(id,"resourceId",title,metadata,"createdAt","updatedAt") VALUES(?,?,?,jsonb(?),?,?) ON CONFLICT(id) DO UPDATE SET title=excluded.title,metadata=excluded.metadata,"updatedAt"=excluded."updatedAt"`, args: [chatId, this.owner, entry.title, JSON.stringify(nextMetadata), new Date(entry.createdAt).toISOString(), new Date(Math.max(entry.updatedAt, row ? timestamp(row.updatedAt) : 0)).toISOString()] });
      const published = await this.publish(chatProjection((await this.thread(chatId))!));
      return { status: "applied", chatId, revision: (published as ChatEntry).revision };
    }
    if (!row || !current) return conflict("chat_unavailable");
    if ((change.kind === "delete") === (current.kind === "tombstone")) return { status: "unchanged", chatId, revision };
    if (change.kind === "undo" && current.kind === "tombstone" && current.deletedAt < Date.now() - RETENTION_MS) return conflict("undo_expired");
    const sync = { ...object(metadata.fusionChatSync) };
    if (change.kind === "delete") sync.deletedAt = Date.now();
    else {
      delete sync.deletedAt;
      await this.tx.execute({ sql: "DELETE FROM fusion_chat_sync_current WHERE owner=? AND entry_key=?", args: [this.owner, `chat:${chatId}`] });
    }
    await this.writeThread(chatId, { sql: `UPDATE mastra_threads SET metadata=jsonb(?),"updatedAt"=? WHERE id=? AND "resourceId"=?`, args: [JSON.stringify({ ...metadata, fusionChatSync: sync }), new Date().toISOString(), chatId, this.owner] });
    const published = await this.publish(chatProjection((await this.thread(chatId))!));
    // Undo emits messages again because a consumer may have removed them with the tombstone.
    if (change.kind === "undo") {
      let after = 0;
      for (;;) {
        const { rows } = await this.browserMessagePage(after, chatId);
        if (!rows.length) break;
        for (const message of rows) {
          const entry = messageProjection(message);
          if (!entry) continue;
          await this.tx.execute({ sql: "DELETE FROM fusion_chat_sync_current WHERE owner=? AND entry_key=?", args: [this.owner, key(entry)] });
          await this.publish(entry);
        }
        after = Number(rows.at(-1)!.sync_order);
      }
    }
    return { status: "applied", chatId, revision: (published as ChatEntry).revision };
  }
}

let localTransaction = Promise.resolve();

async function withLocalChatSyncTransaction<T>(execute: LocalExecute, apply: (queries: ChatSyncQueries) => Promise<T>) {
  // SQLite has one writer. Wait in JS so a second synchronous BEGIN cannot block the active writer.
  const previous = localTransaction;
  let release!: () => void;
  localTransaction = new Promise<void>((resolve) => { release = resolve; });
  await previous;
  try {
    await execute("PRAGMA cache_size=-8192");
    await execute("PRAGMA cache_spill=ON");
    await execute("PRAGMA temp_store=FILE");
    await execute("PRAGMA mmap_size=0");
    for (const statement of schema) await execute(statement);
    await execute("BEGIN IMMEDIATE");
    try {
      const result = await apply({
        execute: (statement) => execute(statement),
        async batch(statements) {
          for (const statement of statements) await execute(statement);
        },
      });
      await execute("COMMIT");
      // Let queued HTTP and browser work run between writers, outside the database lock.
      await setImmediate();
      return result;
    } catch (error) {
      await execute("ROLLBACK");
      throw error;
    }
  } finally {
    release();
  }
}

async function withFileChatSyncQueries<T>(url: URL, operation: (execute: LocalExecute) => Promise<T>) {
  const database = new LibSQLDatabase(fileURLToPath(url), { timeout: 5_000 });
  try {
    const statements = new Map<string, Awaited<ReturnType<typeof database.prepare>>>();
    return await operation(async (statement) => {
      const sql = typeof statement === "string" ? statement : statement.sql;
      const args = typeof statement === "string" ? [] : statement.args ?? [];
      if (!Array.isArray(args)) throw new TypeError("Chat sync requires positional SQL bindings");
      let prepared = statements.get(sql);
      if (!prepared) {
        if (statements.size === 16) statements.delete(statements.keys().next().value!);
        prepared = await database.prepare(sql);
        statements.set(sql, prepared);
      }
      // all() steps the native statement asynchronously, including writes and COMMIT.
      return { rows: await prepared.all(args) as SyncRow[] };
    });
  } finally {
    database.close();
  }
}

export function withChatSyncFileRead<T>(url: URL, owner: string, operation: (store: ChatSyncTransaction) => Promise<T>) {
  return withFileChatSyncQueries(url, async (execute) => {
    await execute("BEGIN");
    try {
      return await operation(new ChatSyncTransaction({
        execute,
        async batch() { throw new Error("A chat sync read cannot batch writes"); },
      }, owner));
    } finally {
      await execute("ROLLBACK");
    }
  });
}

export async function resolveChatSyncFile(initialize = false) {
  const { mastra, localChatSyncStorageURL } = await import("@/mastra");
  if (initialize) {
    const memory = await mastra.getStorage()?.getStore("memory");
    if (!memory) throw new ChatSyncStoreError("chat_storage_unavailable", 503);
    await memory.init();
  }
  return localChatSyncStorageURL();
}

export async function withChatSyncTransaction<T>(ownerId: string, operation: (store: ChatSyncTransaction) => Promise<T>, fixtureClient?: Client | URL): Promise<T> {
  const apply = async (queries: ChatSyncQueries) => {
    const store = new ChatSyncTransaction(queries, ownerId);
    const result = await operation(store);
    await store.validateCommit();
    return result;
  };
  const run = async (client: Client) => {
    if (client.protocol === "file") {
      // libSQL transaction() detaches its native handle. The fixture client stays caller-owned.
      return withLocalChatSyncTransaction((statement) => client.execute(statement), apply);
    }
    for (const statement of schema) await client.execute(statement);
    const tx = await client.transaction("write");
    try {
      const result = await apply(tx);
      await tx.commit();
      return result;
    } catch (error) { await tx.rollback(); throw error; }
    finally { tx.close(); }
  };
  if (fixtureClient instanceof URL) return withFileChatSyncQueries(fixtureClient, (execute) => withLocalChatSyncTransaction(execute, apply));
  if (fixtureClient) return run(fixtureClient);
  const local = await resolveChatSyncFile(true);
  if (local) return withFileChatSyncQueries(local, (execute) => withLocalChatSyncTransaction(execute, apply));
  const { withStorageReadClient } = await import("@/mastra");
  return withStorageReadClient(run);
}

export async function deleteSyncedChat(ownerId: string, chatId: string, fixtureClient?: Client) {
  return withChatSyncTransaction(ownerId, async (store) => {
    const current = await store.reconcileChat(chatId);
    if (!current || current.kind === "message") return;
    return store.apply({ kind: "delete", chatId, expectedRevision: current.revision });
  }, fixtureClient);
}

export async function undoSyncedChat(ownerId: string, chatId: string, expectedRevision: string, fixtureClient?: Client) {
  return withChatSyncTransaction(ownerId, async (store) => {
    const current = await store.reconcileChat(chatId);
    if (!current || current.kind !== "tombstone") throw new ChatSyncStoreError("chat_unavailable", 404);
    const result = await store.apply({ kind: "undo", chatId, expectedRevision });
    if (result.status === "conflict") throw new ChatSyncStoreError(result.code ?? "revision_conflict");
    return result;
  }, fixtureClient);
}

export async function patchSyncedChatPresentation(ownerId: string, chatId: string, patch: { title?: string; pinned?: boolean; archived?: boolean }, fixtureClient?: Client) {
  return withChatSyncTransaction(ownerId, (store) => store.patchPresentation(chatId, patch), fixtureClient);
}
