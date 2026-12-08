import { isToolUIPart } from "ai";
import type { ChatMessage } from "@/lib/chat-ui-types";

export type ChatMessagePart = ChatMessage["parts"][number];

export interface ProjectedChatMessagePart {
  readonly part: ChatMessagePart;
  readonly originalIndex: number;
}

/**
 * Produces the provider-neutral message-part stream used by every visual chat
 * projection. Reconnects and transport replays may repeat a tool lifecycle
 * with the same `toolCallId`; only its newest state is authoritative. Text,
 * reasoning, files, and step boundaries remain byte-for-byte and in order.
 */
export function projectChatMessageParts(
  parts: readonly ChatMessagePart[],
): readonly ProjectedChatMessagePart[] {
  const latestToolIndex = new Map<string, number>();

  parts.forEach((part, index) => {
    if (isToolUIPart(part)) latestToolIndex.set(part.toolCallId, index);
  });

  return parts.flatMap((part, originalIndex) => {
    if (isToolUIPart(part) && latestToolIndex.get(part.toolCallId) !== originalIndex) return [];
    return [{ part, originalIndex }];
  });
}
