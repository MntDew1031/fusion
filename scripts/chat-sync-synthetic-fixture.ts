import type { Client } from "@libsql/client";
import type { ChatSyncChat, ChatSyncMessage } from "../src/lib/chat-sync-contract";

export async function seedChatSyncFixture(client: Client, id: string, threads: ChatSyncChat[], count: number, rowAt: (index: number) => ChatSyncMessage) {
  for (let index = 0; index < threads.length; index += 100) await client.batch(threads.slice(index, index + 100).map((entry) => ({ sql: 'INSERT INTO mastra_threads(id,"resourceId",title,metadata,"createdAt","updatedAt") VALUES(?,?,?,jsonb(?),?,?)', args: [entry.chatId, id, entry.title, "{}", new Date(entry.createdAt).toISOString(), new Date(entry.updatedAt).toISOString()] })), "write");
  for (let index = 0; index < count; index += 100) await client.batch(Array.from({ length: Math.min(100, count - index) }, (_, offset) => {
    const entry = rowAt(index + offset);
    return { sql: 'INSERT INTO mastra_messages(id,thread_id,content,role,type,"createdAt","resourceId") VALUES(?,?,?,?,?,?,?)', args: [entry.messageId, entry.chatId, JSON.stringify({ format: 2, parts: [{ type: "text", text: entry.text }], metadata: { status: "complete" } }), entry.role, "v2", new Date(entry.createdAt).toISOString(), id] };
  }), "write");
}
