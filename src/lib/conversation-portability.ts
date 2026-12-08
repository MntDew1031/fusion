import {
  isFileUIPart,
  isTextUIPart,
  isToolUIPart,
  type UIMessage,
} from "ai";
import { z } from "zod";
import {
  normalizeChatMessageMetadata,
} from "@/lib/chat-ui-types";

export const PORTABLE_CONVERSATION_SCHEMA = "fusion.conversation";
export const PORTABLE_CONVERSATION_VERSION = 1;
export const PORTABLE_CONVERSATION_LIMIT_BYTES = 512_000;

const portableAttachmentSchema = z.object({
  name: z.string().trim().min(1).max(240),
  mediaType: z.string().trim().min(1).max(160),
  kind: z.enum(["text", "image", "file"]),
});

const portableMessageMetadataSchema = z.object({
  createdAt: z.string().datetime().optional(),
  completedAt: z.string().datetime().optional(),
  modelId: z.string().trim().min(1).max(200).optional(),
  providerKind: z.string().trim().min(1).max(80).optional(),
  status: z.enum(["streaming", "complete", "cancelled", "error"]).optional(),
  finishReason: z.string().trim().min(1).max(80).optional(),
  executionId: z.string().trim().min(1).max(160).optional(),
  recoveredApprovalCount: z.number().int().min(0).max(1_000_000_000).optional(),
  tokenMetrics: z.object({
    inputTokens: z.number().int().min(0).max(1_000_000_000).optional(),
    outputTokens: z.number().int().min(0).max(1_000_000_000).optional(),
    totalTokens: z.number().int().min(0).max(1_000_000_000).optional(),
  }).optional(),
}).strict();

const portableMessageSchema = z.object({
  id: z.string().trim().min(1).max(240),
  role: z.enum(["system", "user", "assistant"]),
  text: z.string().max(PORTABLE_CONVERSATION_LIMIT_BYTES),
  attachments: z.array(portableAttachmentSchema).max(24),
  omittedToolActivity: z.number().int().min(0).max(100),
  metadata: portableMessageMetadataSchema.optional(),
});

export const portableConversationSchema = z.object({
  schema: z.literal(PORTABLE_CONVERSATION_SCHEMA),
  version: z.literal(PORTABLE_CONVERSATION_VERSION),
  threadId: z.string().trim().min(1).max(160),
  title: z.string().trim().min(1).max(160),
  sourceUpdatedAt: z.string().datetime(),
  exportedAt: z.string().datetime(),
  messages: z.array(portableMessageSchema).max(2_000),
});

export type PortableConversation = z.infer<typeof portableConversationSchema>;

export class ConversationPortabilityError extends Error {
  readonly status: number;

  constructor(message: string, status = 400) {
    super(message);
    this.status = status;
  }
}

export function redactPortableCitationReferences(value: string) {
  return value.replace(
    /\[(File|Symbol|Terminal|Web|Artifact):\s*cite_[A-Za-z0-9_-]{16,48}\/(?:file|terminal|web|artifact)_[A-Za-z0-9_-]{8,48}\|([^\]\r\n]{1,280})\]/gi,
    (_match, kind: string, target: string) => `[${kind}: ${target}]`,
  );
}

function attachmentFromPart(part: UIMessage["parts"][number]) {
  if (isFileUIPart(part)) {
    return portableAttachmentSchema.parse({
      name: part.filename?.trim() || "attachment",
      mediaType: part.mediaType,
      kind: part.mediaType.startsWith("image/") ? "image" : "file",
    });
  }
  if (part.type !== "data-fusion-attachment" || !("data" in part)) return null;
  const data = part.data;
  if (!data || typeof data !== "object") return null;
  const record = data as Record<string, unknown>;
  if (typeof record.name !== "string" || typeof record.mediaType !== "string") return null;
  return portableAttachmentSchema.parse({
    name: record.name,
    mediaType: record.mediaType,
    kind: record.kind === "image" || record.kind === "text" ? record.kind : "file",
  });
}

function portableMetadata(metadata: unknown) {
  const normalized = normalizeChatMessageMetadata(metadata);
  return normalized ? portableMessageMetadataSchema.strip().parse(normalized) : undefined;
}

function portableMessage(message: UIMessage) {
  const text = redactPortableCitationReferences(message.parts
    .filter(isTextUIPart)
    .map((part) => part.text)
    .filter((part) => !part.startsWith("[Fusion attachment:"))
    .join("\n")
    .trim());
  const attachments = message.parts
    .map(attachmentFromPart)
    .filter((entry): entry is z.infer<typeof portableAttachmentSchema> => entry !== null);
  const omittedToolActivity = message.parts.filter(isToolUIPart).length;
  return portableMessageSchema.parse({
    id: message.id,
    role: message.role,
    text,
    attachments,
    omittedToolActivity,
    metadata: portableMetadata(message.metadata),
  });
}

export function buildPortableConversation({
  threadId,
  title,
  sourceUpdatedAt,
  messages,
  exportedAt = new Date(),
}: {
  threadId: string;
  title: string;
  sourceUpdatedAt: Date;
  messages: UIMessage[];
  exportedAt?: Date;
}): PortableConversation {
  const conversation = portableConversationSchema.parse({
    schema: PORTABLE_CONVERSATION_SCHEMA,
    version: PORTABLE_CONVERSATION_VERSION,
    threadId,
    title,
    sourceUpdatedAt: sourceUpdatedAt.toISOString(),
    exportedAt: exportedAt.toISOString(),
    messages: messages.map(portableMessage),
  });
  if (new TextEncoder().encode(JSON.stringify(conversation)).byteLength > PORTABLE_CONVERSATION_LIMIT_BYTES) {
    throw new ConversationPortabilityError(
      "This conversation is larger than Fusion's 512 KB portable-export limit.",
      413,
    );
  }
  return conversation;
}

function markdownAttachmentList(message: PortableConversation["messages"][number]) {
  if (message.attachments.length === 0) return "";
  return `\n\nAttachments (content omitted):\n${message.attachments.map((attachment) => `- ${attachment.name} (${attachment.mediaType})`).join("\n")}`;
}

export function conversationAsMarkdown(conversation: PortableConversation) {
  const body = conversation.messages.map((message) => {
    const speaker = message.role === "user" ? "You" : message.role === "assistant" ? "Fusion" : "System";
    const content = message.text || (message.omittedToolActivity > 0 ? "_[Tool activity omitted from portable export.]_" : "_[Empty message.]_");
    const toolNotice = message.text && message.omittedToolActivity > 0
      ? `\n\n_[Tool activity omitted from portable export (${message.omittedToolActivity} ${message.omittedToolActivity === 1 ? "operation" : "operations"}).]_`
      : "";
    return `## ${speaker}\n\n${content}${toolNotice}${markdownAttachmentList(message)}`;
  }).join("\n\n---\n\n");
  return `# ${conversation.title}\n\n- Fusion portable conversation: v${conversation.version}\n- Thread: ${conversation.threadId}\n- Source updated: ${conversation.sourceUpdatedAt}\n- Exported: ${conversation.exportedAt}\n- Safety: tool payloads and attachment contents are intentionally omitted\n\n${body || "No messages yet."}\n`;
}

export function conversationExportFilename(conversation: PortableConversation, extension: "md" | "json") {
  const title = conversation.title
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 48) || `conversation-${conversation.threadId.slice(-8)}`;
  return `${title}.${extension}`;
}
