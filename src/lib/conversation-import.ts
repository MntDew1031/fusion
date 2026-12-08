import { createHash, randomUUID } from "node:crypto";
import { MessageList, type MastraDBMessage } from "@mastra/core/agent/message-list";
import { z } from "zod";
import type { ChatMessage } from "@/lib/chat-ui-types";
import {
  PORTABLE_CONVERSATION_LIMIT_BYTES,
  portableConversationSchema,
  type PortableConversation,
} from "@/lib/conversation-portability";

export const conversationImportRequestSchema = z.discriminatedUnion("action", [
  z.object({ action: z.literal("preview"), archive: z.unknown() }),
  z.object({
    action: z.literal("apply"),
    archive: z.unknown(),
    expectedFingerprint: z.string().regex(/^[a-f0-9]{64}$/),
    destinationThreadId: z.string().trim().min(1).max(160),
  }),
]);

export type ConversationImportPreview = {
  fingerprint: string;
  title: string;
  sourceThreadId: string;
  sourceUpdatedAt: string;
  exportedAt: string;
  messageCount: number;
  userMessages: number;
  assistantMessages: number;
  attachmentReferences: number;
  omittedToolOperations: number;
  characterCount: number;
  firstPrompt: string | null;
};

export class ConversationImportError extends Error {
  readonly status: number;

  constructor(message: string, status = 400) {
    super(message);
    this.status = status;
  }
}

function encodedBytes(value: unknown) {
  return new TextEncoder().encode(JSON.stringify(value)).byteLength;
}

export function parsePortableConversationArchive(value: unknown): PortableConversation {
  if (encodedBytes(value) > PORTABLE_CONVERSATION_LIMIT_BYTES) {
    throw new ConversationImportError("That conversation exceeds Fusion's 512 KB import limit.", 413);
  }
  const parsed = portableConversationSchema.safeParse(value);
  if (!parsed.success) {
    throw new ConversationImportError("Choose an intact fusion.conversation v1 JSON export.");
  }
  if (parsed.data.messages.length === 0) {
    throw new ConversationImportError("That portable conversation contains no messages.");
  }
  return parsed.data;
}

export function portableConversationFingerprint(conversation: PortableConversation) {
  return createHash("sha256").update(JSON.stringify(conversation)).digest("hex");
}

export function previewConversationImport(value: unknown): ConversationImportPreview {
  const conversation = parsePortableConversationArchive(value);
  const messages = conversation.messages;
  const firstPrompt = messages.find((message) => message.role === "user" && message.text)?.text ?? null;
  return {
    fingerprint: portableConversationFingerprint(conversation),
    title: conversation.title,
    sourceThreadId: conversation.threadId,
    sourceUpdatedAt: conversation.sourceUpdatedAt,
    exportedAt: conversation.exportedAt,
    messageCount: messages.length,
    userMessages: messages.filter((message) => message.role === "user").length,
    assistantMessages: messages.filter((message) => message.role === "assistant").length,
    attachmentReferences: messages.reduce((sum, message) => sum + message.attachments.length, 0),
    omittedToolOperations: messages.reduce((sum, message) => sum + message.omittedToolActivity, 0),
    characterCount: messages.reduce((sum, message) => sum + message.text.length, 0),
    firstPrompt: firstPrompt ? firstPrompt.replace(/\s+/g, " ").trim().slice(0, 240) : null,
  };
}

function importedMessageParts(message: PortableConversation["messages"][number]): ChatMessage["parts"] {
  const parts: ChatMessage["parts"] = [];
  if (message.text) parts.push({ type: "text", text: message.text });
  for (const attachment of message.attachments) {
    parts.push({
      type: "data-fusion-attachment",
      data: {
        name: attachment.name,
        mediaType: attachment.mediaType,
        kind: attachment.kind,
        bytes: 0,
        imported: true,
        contentAvailable: false,
      },
    });
  }
  if (message.omittedToolActivity > 0) {
    parts.push({
      type: "text",
      text: `[Imported conversation note: ${message.omittedToolActivity} tool ${message.omittedToolActivity === 1 ? "operation was" : "operations were"} intentionally omitted from the portable export.]`,
    });
  }
  return parts.length > 0 ? parts : [{ type: "text", text: "[Imported empty message.]" }];
}

export function portableConversationMessages({
  conversation,
  destinationThreadId,
  resourceId,
  createId = randomUUID,
}: {
  conversation: PortableConversation;
  destinationThreadId: string;
  resourceId: string;
  createId?: () => string;
}): MastraDBMessage[] {
  const uiMessages = conversation.messages.map((message) => ({
    id: createId(),
    role: message.role,
    parts: importedMessageParts(message),
    metadata: message.metadata,
  })) as ChatMessage[];
  return new MessageList({ threadId: destinationThreadId, resourceId })
    .add(uiMessages, "input")
    .get.all.db();
}
