import { toAISdkV5Messages } from "@mastra/ai-sdk/ui";
import { sanitizeMessagesForMastra } from "./chat-message-safety";
import type { MastraDBMessage } from "@mastra/core/agent/message-list";
import type { MemoryStorage } from "@mastra/core/storage";
import type { ChatMessage, ChatMessageMetadata } from "./chat-ui-types";

export function persistedChatTurnId(message: MastraDBMessage | undefined) {
  const turnId = message?.content.metadata?.turnId;
  return typeof turnId === "string" && /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(turnId)
    ? turnId
    : undefined;
}

export function serverChatInputMessages(
  messages: ChatMessage[],
  turnIds?: ReadonlyMap<string, string>,
  storedMessages: readonly MastraDBMessage[] = [],
) {
  // Mastra's MessageList generates causal server timestamps when no top-level
  // createdAt is supplied. Do not let client time back in through metadata.
  const syncedRecords = new Map(storedMessages.filter((message) => message.content.metadata?.fusionChatSync).map((message) => [message.id, message]));
  return messages.map(({ id, role, parts, metadata }) => {
    const stored = syncedRecords.get(id);
    // Display summaries must not become transcript text when browser history is re-sent.
    const canonical = stored ? sanitizeMessagesForMastra(toAISdkV5Messages([stored]))[0] : undefined;
    const durableMetadata = stored ? { ...metadata, ...stored.content.metadata } : metadata;
    const turnId = turnIds?.get(id);
    return {
      id,
      role: canonical?.role ?? role,
      parts: canonical?.parts ?? parts,
      metadata: durableMetadata || turnId ? { ...durableMetadata, createdAt: undefined, startedAt: undefined, turnId } : undefined,
    };
  });
}

export async function persistAssistantMessageMetadata(
  store: Pick<MemoryStorage, "updateMessages">,
  message: MastraDBMessage,
  metadata: ChatMessageMetadata,
  turnId?: string,
) {
  await store.updateMessages({
    messages: [{
      // LibSQL JSON-encodes object-valued fields on update, including Date.
      // Leave the stored timestamp and any tool or reasoning parts untouched.
      id: message.id,
      // The adapter merges partial content, though its declaration still
      // intersects the patch with the full persisted content shape.
      content: {
        metadata: { ...metadata, ...(turnId ? { turnId } : {}) },
      } as MastraDBMessage["content"],
    }],
  });
}
