import { isTextUIPart, type UIMessage } from "ai";
import type { MastraDBMessage } from "@mastra/core/agent/message-list";

export type ChatBranchPlacement = "before" | "through";

export type ChatBranchMessage = Pick<UIMessage, "id" | "role">;

/**
 * Stable, content-free signature for controls whose visibility depends on
 * message order rather than streamed message text. Text deltas keep the same
 * signature, while hydration, insertion, removal, or reordering invalidates
 * the affected transcript rows.
 */
export function chatBranchTopology(messages: readonly ChatBranchMessage[]) {
  return messages.map((message) => `${message.role}:${message.id}`).join("\u001f");
}

export function chatBranchMessageIds(
  messages: readonly ChatBranchMessage[],
  boundaryMessageId: string,
  placement: ChatBranchPlacement,
) {
  const boundaryIndex = messages.findIndex((message) => message.id === boundaryMessageId);
  if (boundaryIndex < 0) throw new Error("The selected message is no longer available in this chat.");
  const endIndex = placement === "through" ? boundaryIndex + 1 : boundaryIndex;
  return messages.slice(0, endIndex).map((message) => message.id);
}

export function branchThreadTitle(sourceTitle?: string | null) {
  const normalized = sourceTitle?.replace(/\s+/g, " ").trim() || "Fusion session";
  const available = Math.max(1, 46 - "Branch · ".length);
  const shortened = normalized.length > available
    ? `${normalized.slice(0, Math.max(1, available - 1))}…`
    : normalized;
  return `Branch · ${shortened}`;
}

export function editableMessageParts(message: UIMessage, nextText: string): UIMessage["parts"] {
  const normalized = nextText.trim();
  const preserved = message.parts.filter((part) =>
    !isTextUIPart(part) || part.text.startsWith("[Fusion attachment:"),
  );
  return normalized ? [{ type: "text", text: normalized }, ...preserved] : preserved;
}

export function previousUserMessage(messages: readonly UIMessage[], messageId: string) {
  const boundaryIndex = messages.findIndex((message) => message.id === messageId);
  if (boundaryIndex < 0) return null;
  for (let index = boundaryIndex - 1; index >= 0; index -= 1) {
    if (messages[index].role === "user") return messages[index];
  }
  return null;
}

export function copyMessagesToBranch(
  messages: readonly MastraDBMessage[],
  messageIds: readonly string[],
  threadId: string,
  resourceId: string,
  createId: () => string = () => crypto.randomUUID(),
) {
  const included = new Set(messageIds);
  return messages
    .filter((message) => included.has(message.id))
    .map((message) => ({
      ...message,
      id: createId(),
      threadId,
      resourceId,
      content: structuredClone(message.content),
    }));
}
