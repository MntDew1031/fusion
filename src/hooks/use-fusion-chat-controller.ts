"use client";

import {
  useChat,
  type UseChatHelpers,
} from "@ai-sdk/react";
import {
  type ChatTransport,
  lastAssistantMessageIsCompleteWithApprovalResponses,
  type UIMessage,
} from "ai";
import {
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import {
  beginChatRenderMetric,
  markChatInputAcknowledged,
} from "@/lib/chat-render-metrics";
import type { ExecutionTimelineRuntime } from "@/lib/chat-execution-timeline";
import {
  normalizeChatMessageMetadata,
  type ChatMessage,
} from "@/lib/chat-ui-types";
import { recordProductionTelemetry } from "@/lib/production-telemetry-client";

export type FusionChatLoadState = "idle" | "loading" | "ready" | "empty" | "error";

export type FusionChatSubmitMessage = NonNullable<Parameters<UseChatHelpers<ChatMessage>["sendMessage"]>[0]>;
export type FusionChatSubmitOptions = Parameters<UseChatHelpers<ChatMessage>["sendMessage"]>[1];

export interface FusionChatControllerOptions {
  readonly threadId: string;
  readonly resourceId: string;
  readonly transport: ChatTransport<ChatMessage>;
  readonly enabled?: boolean;
  readonly reloadKey?: unknown;
  readonly resume?: boolean;
  readonly fetcher?: typeof globalThis.fetch;
  readonly onHistoryLoaded?: (messages: readonly ChatMessage[]) => void;
  readonly onHistoryError?: (error: Error) => void;
}

export interface FusionChatController extends UseChatHelpers<ChatMessage> {
  readonly loadState: FusionChatLoadState;
  readonly loadingThreadId: string | null;
  readonly historyError: Error | null;
  readonly executionRuntime: ExecutionTimelineRuntime;
  readonly runningThreadIds: ReadonlySet<string>;
  readonly submitMessage: (
    message: FusionChatSubmitMessage,
    options?: FusionChatSubmitOptions,
  ) => boolean;
}

export interface FusionChatRuntimeFlags {
  readonly reconnecting: boolean;
  readonly stopped: boolean;
}

export function fusionChatExecutionRuntime(
  status: UseChatHelpers<UIMessage>["status"],
  error: Error | undefined,
  flags: FusionChatRuntimeFlags,
): ExecutionTimelineRuntime {
  const timedOut = Boolean(error && /timed?\s*out|timeout/i.test(error.message));
  return {
    streaming: status === "submitted" || status === "streaming",
    reconnecting: flags.reconnecting,
    stopped: flags.stopped && status === "ready",
    timedOut,
    error: error && !timedOut ? error.message : null,
  };
}

export function fusionChatHistoryEndpoint(threadId: string, resourceId: string) {
  const query = new URLSearchParams({ threadId, resourceId });
  return `/api/chat?${query.toString()}`;
}

function isUIMessageRole(value: unknown): value is UIMessage["role"] {
  return value === "system" || value === "user" || value === "assistant";
}

/**
 * History is persisted independently of the AI SDK client. Keep the boundary
 * deliberately narrow so corrupt or legacy records cannot poison a live chat.
 */
export function normalizeFusionChatHistory(payload: unknown): ChatMessage[] {
  if (!Array.isArray(payload)) return [];

  return payload.flatMap((entry) => {
    if (!entry || typeof entry !== "object") return [];
    const candidate = entry as Partial<ChatMessage>;
    if (typeof candidate.id !== "string"
      || candidate.id.length === 0
      || !isUIMessageRole(candidate.role)
      || !Array.isArray(candidate.parts)) return [];
    const metadata = normalizeChatMessageMetadata(candidate.metadata);
    return [{
      id: candidate.id,
      role: candidate.role,
      parts: candidate.parts,
      ...(metadata ? { metadata } : {}),
    } satisfies ChatMessage];
  });
}

export function canSubmitFusionChatMessage(
  status: UseChatHelpers<UIMessage>["status"],
  message: FusionChatSubmitMessage,
) {
  if (status !== "ready") return false;
  if ("text" in message && typeof message.text === "string" && message.text.trim()) return true;
  if ("files" in message && Array.isArray(message.files) && message.files.length > 0) return true;
  return "parts" in message && Array.isArray(message.parts) && message.parts.length > 0;
}

/**
 * Owns the complete browser-side lifecycle for every Fusion conversation:
 * AI SDK streaming, server-authoritative hydration, abort-safe thread changes,
 * reconnect support, approvals, and input-to-first-paint instrumentation.
 */
export function useFusionChatController({
  threadId,
  resourceId,
  transport,
  enabled = true,
  reloadKey,
  resume = false,
  fetcher,
  onHistoryLoaded,
  onHistoryError,
}: FusionChatControllerOptions): FusionChatController {
  const chat = useChat<ChatMessage>({
    id: threadId,
    transport,
    resume,
    sendAutomaticallyWhen: lastAssistantMessageIsCompleteWithApprovalResponses,
  });
  const [loadState, setLoadState] = useState<FusionChatLoadState>(enabled ? "loading" : "idle");
  const [loadingThreadId, setLoadingThreadId] = useState<string | null>(enabled ? threadId : null);
  const [historyError, setHistoryError] = useState<Error | null>(null);
  const [runtimeFlags, setRuntimeFlags] = useState<FusionChatRuntimeFlags>({ reconnecting: false, stopped: false });
  const historyRequestRef = useRef(0);
  const [pendingRuns, setPendingRuns] = useState<ReadonlyMap<string, number>>(() => new Map());
  const changePendingRuns = useCallback((id: string, change: 1 | -1) => {
    setPendingRuns((current) => {
      const next = new Map(current);
      const count = (next.get(id) ?? 0) + change;
      if (count > 0) next.set(id, count);
      else next.delete(id);
      return next;
    });
  }, []);
  const {
    error,
    resumeStream: resumeChatStream,
    sendMessage,
    setMessages,
    status,
    stop: stopChat,
  } = chat;

  useEffect(() => {
    const requestId = ++historyRequestRef.current;
    const controller = new AbortController();

    if (!enabled) {
      queueMicrotask(() => {
        if (requestId !== historyRequestRef.current) return;
        setLoadState("idle");
        setLoadingThreadId(null);
        setHistoryError(null);
        setRuntimeFlags({ reconnecting: false, stopped: false });
      });
      return () => controller.abort();
    }

    queueMicrotask(() => {
      if (controller.signal.aborted || requestId !== historyRequestRef.current) return;
      setLoadState("loading");
      setLoadingThreadId(threadId);
      setHistoryError(null);
      setRuntimeFlags({ reconnecting: false, stopped: false });
      setMessages([]);
    });

    void (fetcher ?? globalThis.fetch)(fusionChatHistoryEndpoint(threadId, resourceId), {
      cache: "no-store",
      signal: controller.signal,
    })
      .then(async (response) => {
        if (!response.ok) {
          throw new Error(`Session history could not be loaded (${response.status}).`);
        }
        return response.json() as Promise<unknown>;
      })
      .then((payload) => {
        if (controller.signal.aborted || requestId !== historyRequestRef.current) return;
        const history = normalizeFusionChatHistory(payload);
        setMessages(history);
        setLoadState(history.length > 0 ? "ready" : "empty");
        onHistoryLoaded?.(history);
      })
      .catch((cause: unknown) => {
        if (controller.signal.aborted || requestId !== historyRequestRef.current) return;
        const nextError = cause instanceof Error ? cause : new Error("Session history could not be loaded.");
        setHistoryError(nextError);
        setLoadState("error");
        onHistoryError?.(nextError);
      })
      .finally(() => {
        if (controller.signal.aborted || requestId !== historyRequestRef.current) return;
        setLoadingThreadId(null);
      });

    return () => controller.abort();
  }, [enabled, fetcher, onHistoryError, onHistoryLoaded, reloadKey, resourceId, setMessages, threadId]);

  const submitMessage = useCallback((
    message: FusionChatSubmitMessage,
    options?: FusionChatSubmitOptions,
  ) => {
    if (!canSubmitFusionChatMessage(status, message)) return false;
    setRuntimeFlags({ reconnecting: false, stopped: false });
    beginChatRenderMetric(threadId);
    changePendingRuns(threadId, 1);
    const done = () => changePendingRuns(threadId, -1);
    void sendMessage(message, options).then(done, done);
    markChatInputAcknowledged(threadId);
    return true;
  }, [changePendingRuns, sendMessage, status, threadId]);

  const stop = useCallback(async () => {
    if (status !== "submitted" && status !== "streaming") return;
    setRuntimeFlags({ reconnecting: false, stopped: true });
    await stopChat();
  }, [status, stopChat]);

  const resumeStream = useCallback(async () => {
    setRuntimeFlags({ reconnecting: true, stopped: false });
    changePendingRuns(threadId, 1);
    const startedAt = typeof performance === "undefined" ? Date.now() : performance.now();
    let outcome: "success" | "failure" = "success";
    try {
      const lastAssistant = [...chat.messages].reverse().find((message) => message.role === "assistant");
      const lastUser = [...chat.messages].reverse().find((message) => message.role === "user");
      await resumeChatStream({
        body: {
          lastAssistantMessageId: lastAssistant?.id,
          lastUserMessageId: lastUser?.id,
          executionId: normalizeChatMessageMetadata(lastAssistant?.metadata)?.executionId,
        },
      });
    } catch (error) {
      outcome = "failure";
      throw error;
    } finally {
      changePendingRuns(threadId, -1);
      setRuntimeFlags((current) => ({ ...current, reconnecting: false }));
      const endedAt = typeof performance === "undefined" ? Date.now() : performance.now();
      recordProductionTelemetry({
        metric: "chat-reconnect",
        surface: "chat",
        valueMs: Math.max(0, endedAt - startedAt),
        outcome,
      });
    }
  }, [changePendingRuns, chat.messages, resumeChatStream, threadId]);

  const executionRuntime = useMemo(
    () => fusionChatExecutionRuntime(status, error, runtimeFlags),
    [error, runtimeFlags, status],
  );

  const runningThreadIds = useMemo(() => {
    const running = new Set(pendingRuns.keys());
    if (executionRuntime.streaming) running.add(threadId);
    return running;
  }, [executionRuntime.streaming, pendingRuns, threadId]);

  return {
    ...chat,
    stop,
    resumeStream,
    loadState,
    loadingThreadId,
    historyError,
    executionRuntime,
    runningThreadIds,
    submitMessage,
  };
}
