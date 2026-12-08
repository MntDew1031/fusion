"use client";

import type { UseChatHelpers } from "@ai-sdk/react";
import type { UIMessage } from "ai";
import { useCallback, useEffect, useState } from "react";
import type {
  FusionChatLoadState,
  FusionChatSubmitMessage,
} from "@/hooks/use-fusion-chat-controller";
import {
  editableMessageParts,
  previousUserMessage,
  type ChatBranchPlacement,
} from "@/lib/chat-branching";
import type { PersistedThreadSummary } from "@/lib/chat-threads";
import { createThreadId, messageText } from "@/components/workspace/ide-workspace-utils";

export interface PendingBranchPrompt {
  readonly threadId: string;
  readonly parts: UIMessage["parts"];
}

export interface BranchPromptDispatchState {
  readonly pendingPrompt: PendingBranchPrompt | null;
  readonly threadId: string;
  readonly loadingThreadId: string | null;
  readonly loadState: FusionChatLoadState;
  readonly status: UseChatHelpers<UIMessage>["status"];
}

export function shouldDispatchPendingBranchPrompt({
  pendingPrompt,
  threadId,
  loadingThreadId,
  loadState,
  status,
}: BranchPromptDispatchState) {
  return Boolean(
    pendingPrompt
      && pendingPrompt.threadId === threadId
      && loadingThreadId === null
      && (loadState === "ready" || loadState === "empty")
      && status === "ready",
  );
}

interface ChatBranchControllerOptions {
  readonly threadId: string;
  readonly messages: readonly UIMessage[];
  readonly status: UseChatHelpers<UIMessage>["status"];
  readonly pendingApprovals: number;
  readonly loadingThreadId: string | null;
  readonly loadState: FusionChatLoadState;
  readonly submitMessage: (message: FusionChatSubmitMessage) => boolean;
  readonly recordActivity: () => void;
  readonly onActivateBranch: (thread: PersistedThreadSummary) => void;
  readonly onNotice: (message: string) => void;
  readonly fetcher?: typeof globalThis.fetch;
  readonly createId?: () => string;
}

export function useChatBranchController({
  threadId,
  messages,
  status,
  pendingApprovals,
  loadingThreadId,
  loadState,
  submitMessage,
  recordActivity,
  onActivateBranch,
  onNotice,
  fetcher = globalThis.fetch,
  createId = createThreadId,
}: ChatBranchControllerOptions) {
  const [editingMessageId, setEditingMessageId] = useState<string | null>(null);
  const [editingMessageText, setEditingMessageText] = useState("");
  const [branchBusyMessageId, setBranchBusyMessageId] = useState<string | null>(null);
  const [pendingPrompt, setPendingPrompt] = useState<PendingBranchPrompt | null>(null);

  useEffect(() => {
    if (!shouldDispatchPendingBranchPrompt({
      pendingPrompt,
      threadId,
      loadingThreadId,
      loadState,
      status,
    })) return;
    const prompt = pendingPrompt;
    const timeout = window.setTimeout(() => {
      setPendingPrompt(null);
      if (prompt && submitMessage({ role: "user", parts: prompt.parts })) recordActivity();
    }, 0);
    return () => window.clearTimeout(timeout);
  }, [loadState, loadingThreadId, pendingPrompt, recordActivity, status, submitMessage, threadId]);

  const cancelMessageEdit = useCallback(() => {
    setEditingMessageId(null);
    setEditingMessageText("");
  }, []);

  const createChatBranch = useCallback(async (
    boundaryMessage: UIMessage,
    placement: ChatBranchPlacement,
    promptParts?: UIMessage["parts"],
  ) => {
    if (branchBusyMessageId || status !== "ready" || pendingApprovals > 0) return;
    setBranchBusyMessageId(boundaryMessage.id);
    try {
      const response = await fetcher("/api/chat/branch", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          sourceThreadId: threadId,
          newThreadId: createId(),
          boundaryMessageId: boundaryMessage.id,
          placement,
        }),
      });
      const payload = await response.json().catch(() => null) as {
        thread?: PersistedThreadSummary;
        error?: string;
      } | null;
      if (!response.ok || !payload?.thread) {
        throw new Error(payload?.error ?? "Fusion could not create this branch.");
      }
      onActivateBranch(payload.thread);
      setPendingPrompt(promptParts ? { threadId: payload.thread.id, parts: promptParts } : null);
      cancelMessageEdit();
      onNotice(promptParts
        ? "Created a branch and continued from the selected prompt."
        : "Conversation branch created.");
    } catch (error) {
      onNotice(error instanceof Error ? error.message : "Fusion could not create this branch.");
    } finally {
      setBranchBusyMessageId(null);
    }
  }, [
    branchBusyMessageId,
    cancelMessageEdit,
    createId,
    fetcher,
    onActivateBranch,
    onNotice,
    pendingApprovals,
    status,
    threadId,
  ]);

  const beginMessageEdit = useCallback((message: UIMessage) => {
    setEditingMessageId(message.id);
    setEditingMessageText(messageText(message));
  }, []);

  const submitMessageEdit = useCallback((message: UIMessage) => {
    const parts = editableMessageParts(message, editingMessageText);
    if (parts.length === 0) {
      onNotice("Add a prompt before continuing from this message.");
      return;
    }
    void createChatBranch(message, "before", parts);
  }, [createChatBranch, editingMessageText, onNotice]);

  const retryAssistantMessage = useCallback((message: UIMessage) => {
    const prompt = previousUserMessage(messages, message.id);
    if (!prompt) {
      onNotice("Fusion could not find the prompt for this response.");
      return;
    }
    void createChatBranch(prompt, "before", prompt.parts);
  }, [createChatBranch, messages, onNotice]);

  const assistantCanRetry = useCallback(
    (message: UIMessage) => message.role === "assistant" && previousUserMessage(messages, message.id) !== null,
    [messages],
  );

  return {
    editingMessageId,
    editingMessageText,
    setEditingMessageText,
    branchBusyMessageId,
    branchActionsDisabled: status !== "ready" || pendingApprovals > 0 || branchBusyMessageId !== null,
    assistantCanRetry,
    beginMessageEdit,
    cancelMessageEdit,
    submitMessageEdit,
    retryAssistantMessage,
    createChatBranch,
  };
}
