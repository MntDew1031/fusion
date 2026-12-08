import { z } from "zod";

export const CHAT_SYNC_MAX_PAGE_BYTES = 1_000_000;
export const CHAT_SYNC_MAX_TITLE_BYTES = 1_024;
export const CHAT_SYNC_MAX_MESSAGE_BYTES = 256 * 1024;
export const CHAT_SYNC_MAX_CHATS = 5_000;
export const CHAT_SYNC_MAX_MESSAGES = 250_000;
export const CHAT_SYNC_MAX_OWNER_BYTES = 512 * 1024 * 1024;
export const CHAT_SYNC_SNAPSHOT_MS = 15 * 60 * 1000;
export const CHAT_SYNC_TOMBSTONE_MS = 30 * 24 * 60 * 60 * 1000;
export const CHAT_SYNC_REPLAY_MS = 7 * 24 * 60 * 60 * 1000;

const identifier = z.string().min(1).max(240).refine((value) => !/[\x00-\x1f\x7f]/.test(value));
const revision = z.string().regex(/^[0-9a-f]{64}$/);
const timestamp = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const text = (limit: number) => z.string().max(limit).refine((value) => {
  const bytes = Buffer.from(value);
  return bytes.length <= limit && bytes.toString("utf8") === value;
});

const publicURL = z.string().max(2048).refine((value) => {
  try {
    const url = new URL(value);
    return (url.protocol === "https:" || url.protocol === "http:") &&
      !url.username && !url.password && !url.search && !url.hash;
  } catch { return false; }
});

export const chatSyncChat = z.object({
  kind: z.literal("chat"), chatId: identifier, revision,
  title: text(CHAT_SYNC_MAX_TITLE_BYTES), createdAt: timestamp, updatedAt: timestamp,
  pinned: z.boolean(), archived: z.boolean(),
  summary: z.object({ text: text(64 * 1024), throughMessageId: identifier, createdAt: timestamp }).strict().optional(),
}).strict();

export const chatSyncMessage = z.object({
  kind: z.literal("message"), chatId: identifier, messageId: identifier,
  createdAt: timestamp, role: z.enum(["user", "assistant"]), text: text(CHAT_SYNC_MAX_MESSAGE_BYTES),
  status: z.enum(["completed", "failed", "partial"]).optional(),
  reasoningSummary: text(64 * 1024).optional(),
  citations: z.array(z.object({ label: text(1024), url: publicURL.optional() }).strict()).max(64).optional(),
  toolSummaries: z.array(text(1024)).max(64).optional(),
  attachmentDetailsUnavailable: z.literal(true).optional(),
  attachments: z.array(z.object({
    fileName: text(255).refine((value) => value !== "." && value !== ".." &&
      value.length > 0 && !/[\/\\\x00-\x1f\x7f]/.test(value)),
    size: z.number().int().min(0).max(Number.MAX_SAFE_INTEGER),
  }).strict()).max(32).optional(),
}).strict();

const tombstone = z.object({ kind: z.literal("tombstone"), chatId: identifier, revision, deletedAt: timestamp }).strict();
export const chatSyncEntry = z.discriminatedUnion("kind", [chatSyncChat, chatSyncMessage, tombstone]);
export type ChatSyncEntry = z.infer<typeof chatSyncEntry>;
export type ChatSyncChat = z.infer<typeof chatSyncChat>;
export type ChatSyncMessage = z.infer<typeof chatSyncMessage>;

const write = z.object({
  kind: z.literal("write"), expectedRevision: revision.nullable(),
  entry: z.discriminatedUnion("kind", [chatSyncChat, chatSyncMessage]),
}).strict();
const deleteOrUndo = z.object({ kind: z.enum(["delete", "undo"]), chatId: identifier, expectedRevision: revision }).strict();
export const chatSyncChange = z.union([write, deleteOrUndo]);
export type ChatSyncChange = z.infer<typeof chatSyncChange>;
export type ChatSyncApplyResult = {
  status: "applied" | "unchanged" | "conflict";
  chatId: string;
  messageId?: string;
  revision?: string | null;
  currentRevision?: string | null;
  code?: string;
};

export const chatSyncOperationId = z.string().regex(/^[1-9][0-9]{12}:[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
export const chatSyncBatch = z.object({
  action: z.literal("batch"), operationId: chatSyncOperationId, changes: z.array(chatSyncChange).min(1).max(100),
}).strict();

export type ChatSyncOwnerUsage = { chats: number; messages: number; bytes?: number };
export const CHAT_SYNC_OWNER_LIMITS = { chats: CHAT_SYNC_MAX_CHATS, messages: CHAT_SYNC_MAX_MESSAGES, bytes: CHAT_SYNC_MAX_OWNER_BYTES };

export class ChatSyncError extends Error {
  readonly status: number;
  readonly code: string;
  readonly recovery?: "full_resync";
  readonly actual?: ChatSyncOwnerUsage;
  readonly limits?: typeof CHAT_SYNC_OWNER_LIMITS;

  constructor(status: number, code: string, message: string, recovery?: "full_resync", actual?: ChatSyncOwnerUsage) {
    super(message);
    this.status = status;
    this.code = code;
    this.recovery = recovery;
    this.actual = actual;
    this.limits = actual ? CHAT_SYNC_OWNER_LIMITS : undefined;
  }
}
