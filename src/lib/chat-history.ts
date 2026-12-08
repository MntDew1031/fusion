import "server-only";

import type { Client } from "@libsql/client";
import { toAISdkV5Messages } from "@mastra/ai-sdk/ui";
import type { MastraDBMessage } from "@mastra/core/agent/message-list";
import { chatSyncMessage } from "./chat-sync-contract";
import { TABLE_MESSAGES, type MemoryStorage } from "@mastra/core/storage";
import { sanitizeMessagesForMastra } from "@/lib/chat-message-safety";
import { persistedChatTurnId } from "@/lib/chat-persistence";
import { hydratePersistedChatMessages, persistedChatTimestamp } from "@/lib/chat-ui-types";

interface ChatHistoryQuery {
  readonly threadId: string;
  readonly resourceId: string;
  readonly perPage: number | false;
}

interface ChatHistoryStore {
  readonly memory: Pick<MemoryStorage, "listMessagesById">;
  readonly withReadClient: <T>(read: (client: Client) => Promise<T>) => Promise<T>;
}

function inTurnOrder(records: MastraDBMessage[]) {
  const userTurns = new Set<string>();
  const duplicateTurns = new Set<string>();
  for (const record of records) {
    const turn = persistedChatTurnId(record);
    if (record.role !== "user" || !turn) continue;
    if (userTurns.has(turn)) duplicateTurns.add(turn);
    userTurns.add(turn);
  }
  const replies = new Map<string, MastraDBMessage[]>();
  const remaining = records.filter((record) => {
    const turn = persistedChatTurnId(record);
    if (!turn || record.role !== "assistant" || !userTurns.has(turn) || duplicateTurns.has(turn)) return true;
    const matching = replies.get(turn) ?? [];
    matching.push(record);
    replies.set(turn, matching);
    return false;
  });
  return remaining.flatMap((record) => {
    const turn = persistedChatTurnId(record);
    return record.role === "user" && turn ? [record, ...(replies.get(turn) ?? [])] : [record];
  });
}

export async function recallChatHistory(query: ChatHistoryQuery, store?: ChatHistoryStore) {
  if (!store) {
    const { mastra, withStorageReadClient } = await import("@/mastra");
    const memory = await mastra.getStorage()?.getStore("memory");
    if (!memory) return [];
    store = { memory, withReadClient: withStorageReadClient };
  }

  const { threadId, resourceId, perPage } = query;
  // LibSQL's adapter sorts on the raw SQL value and loses quoted timestamps
  // during Date conversion. Use its insertion sequence and project raw times
  // separately, keeping content normalization with the storage adapter.
  const { rows } = await store.withReadClient((client) => client.execute({
    sql: `SELECT id, "createdAt" FROM "${TABLE_MESSAGES}"
      WHERE thread_id = ? AND "resourceId" = ?
      AND EXISTS (SELECT 1 FROM mastra_threads t WHERE t.id=thread_id AND t."resourceId"="${TABLE_MESSAGES}"."resourceId" AND json_extract(t.metadata,'$.fusionChatSync.deletedAt') IS NULL)
      ${perPage === false ? "ORDER BY rowid ASC" : "ORDER BY rowid DESC LIMIT ?"}`,
    args: perPage === false ? [threadId, resourceId] : [threadId, resourceId, perPage],
  }));
  if (perPage !== false) rows.reverse();

  const records: MastraDBMessage[] = [];
  for (let offset = 0; offset < rows.length; offset += 100) {
    const batch = rows.slice(offset, offset + 100);
    const { messages } = await store.memory.listMessagesById({ messageIds: batch.map((row) => String(row.id)) });
    const byId = new Map(messages.filter((message) => message.threadId === threadId && message.resourceId === resourceId)
      .map((message) => [message.id, message]));
    for (const row of batch) {
      const record = byId.get(String(row.id));
      if (!record) continue;
      const createdAt = persistedChatTimestamp(row.createdAt);
      records.push(createdAt ? { ...record, createdAt: new Date(createdAt) } : record);
    }
  }
  return inTurnOrder(records);
}

const syncPresentation = chatSyncMessage.pick({ status: true, attachmentDetailsUnavailable: true, reasoningSummary: true, citations: true, toolSummaries: true, attachments: true });

/** Presentation retains the same reasoning parts the live chat displays. */
export function presentChatHistory(records: MastraDBMessage[]) {
  const converted = sanitizeMessagesForMastra(toAISdkV5Messages(records), { preserveReasoning: true });
  const messages = hydratePersistedChatMessages(converted, records);
  const byId = new Map(messages.map((message) => [message.id, message]));
  return records.flatMap((record) => {
    const message = byId.get(record.id);
    if (!message) return [];
    const safe = syncPresentation.safeParse(record.content.metadata?.fusionChatSync).data;
    if (!safe) return [message];
    const parts = [...message.parts];
    if (safe.reasoningSummary) parts.push({ type: "text", text: `Reasoning summary: ${safe.reasoningSummary}` });
    if (safe.toolSummaries?.length) parts.push({ type: "text", text: `Tool summaries:\n${safe.toolSummaries.map((summary) => `- ${summary}`).join("\n")}` });
    if (safe.citations?.length) parts.push({ type: "text", text: `Sources:\n${safe.citations.map((citation) => `- ${citation.label}${citation.url ? ` (${citation.url})` : ""}`).join("\n")}` });
    if (safe.attachmentDetailsUnavailable) parts.push({ type: "text", text: "Attachment details unavailable for this older message." });
    for (const attachment of safe.attachments ?? []) parts.push({
      type: "data-fusion-attachment",
      data: { name: attachment.fileName, bytes: attachment.size, mediaType: "application/octet-stream", kind: "text", imported: true, contentAvailable: false },
    });
    return [{ ...message, parts }];
  });
}
