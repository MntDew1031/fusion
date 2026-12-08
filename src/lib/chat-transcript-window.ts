import { isToolUIPart } from "ai";
import type { ChatMessage } from "@/lib/chat-ui-types";

export const DEFAULT_TRANSCRIPT_WINDOW_SIZE = 60;
export const DEFAULT_TRANSCRIPT_REVEAL_STEP = 60;

export interface ChatTranscriptWindow {
  readonly visibleMessages: readonly ChatMessage[];
  readonly hiddenMessageCount: number;
  readonly activeApprovalCount: number;
  readonly approvalSafetyExpansionCount: number;
  readonly isFullyRevealed: boolean;
}

/**
 * Approval requests remain actionable even when they predate the normal tail
 * window. While one is unresolved, the window expands back to the earliest
 * request so the transcript preserves chronological and keyboard order.
 */
export function messageHasActiveApproval(message: ChatMessage): boolean {
  return message.role === "assistant" && message.parts.some((part) => (
    isToolUIPart(part) && part.state === "approval-requested"
  ));
}

export function projectChatTranscriptWindow(
  messages: readonly ChatMessage[],
  requestedVisibleCount: number = DEFAULT_TRANSCRIPT_WINDOW_SIZE,
): ChatTranscriptWindow {
  const boundedVisibleCount = Number.isFinite(requestedVisibleCount)
    ? Math.max(0, Math.floor(requestedVisibleCount))
    : messages.length;
  const normalStartIndex = Math.max(0, messages.length - boundedVisibleCount);
  const activeApprovalIndexes: number[] = [];

  messages.forEach((message, index) => {
    if (messageHasActiveApproval(message)) activeApprovalIndexes.push(index);
  });

  const earliestApprovalIndex = activeApprovalIndexes[0];
  const startIndex = earliestApprovalIndex === undefined
    ? normalStartIndex
    : Math.min(normalStartIndex, earliestApprovalIndex);

  return {
    visibleMessages: startIndex > 0 ? messages.slice(startIndex) : messages,
    hiddenMessageCount: startIndex,
    activeApprovalCount: activeApprovalIndexes.length,
    approvalSafetyExpansionCount: Math.max(0, normalStartIndex - startIndex),
    isFullyRevealed: startIndex === 0,
  };
}
