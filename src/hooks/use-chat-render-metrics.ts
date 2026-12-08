"use client";

import type { ChatStatus } from "ai";
import { useEffect, useLayoutEffect, useMemo } from "react";
import {
  failChatRenderMetric,
  markChatDisplayableCommit,
  markChatNextPaint,
  markChatStreamDisplayableCommit,
  markChatStreamNextPaint,
} from "@/lib/chat-render-metrics";
import { chatDisplayRevision } from "@/lib/chat-stream-revision";
import type { ChatMessage } from "@/lib/chat-ui-types";

export interface UseChatRenderMetricsOptions {
  readonly threadId: string;
  readonly messages: readonly ChatMessage[];
  readonly status: ChatStatus;
  readonly failed: boolean;
}

export function useChatRenderMetrics({ threadId, messages, status, failed }: UseChatRenderMetricsOptions) {
  const displayableKey = useMemo(() => {
    if (status !== "streaming" && status !== "ready") return "";
    const assistant = messages.findLast((message) => message.role === "assistant" && message.parts.length > 0);
    return assistant ? `${assistant.id}:${assistant.parts.length}` : "";
  }, [messages, status]);

  const streamRevision = useMemo(() => {
    if (status !== "streaming" && status !== "ready") return "";
    const assistant = messages.findLast((message) => message.role === "assistant" && message.parts.length > 0);
    if (!assistant) return "";
    return `${assistant.id}:${assistant.parts.length}:${chatDisplayRevision(assistant.parts)}`;
  }, [messages, status]);

  useLayoutEffect(() => {
    if (!displayableKey || !markChatDisplayableCommit(threadId)) return;
    const frame = window.requestAnimationFrame(() => markChatNextPaint(threadId));
    return () => window.cancelAnimationFrame(frame);
  }, [displayableKey, threadId]);

  useLayoutEffect(() => {
    if (!streamRevision || !markChatStreamDisplayableCommit(threadId)) return;
    const frame = window.requestAnimationFrame(() => markChatStreamNextPaint(threadId));
    return () => window.cancelAnimationFrame(frame);
  }, [streamRevision, threadId]);

  useEffect(() => {
    if (failed) failChatRenderMetric(threadId);
  }, [failed, threadId]);
}
