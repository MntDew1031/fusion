"use client";

import { LoaderCircle } from "lucide-react";
import type { ChatStatus } from "ai";
import { memo, type ReactNode } from "react";
import { ExecutionTimeline } from "@/components/chat/execution-timeline";
import { useChatRenderMetrics } from "@/hooks/use-chat-render-metrics";
import type { ExecutionTimelineRuntime } from "@/lib/chat-execution-timeline";
import { projectChatMessageParts } from "@/lib/chat-message-parts";
import { chatTranscriptRowSnapshotEqual } from "@/lib/chat-transcript-memo";
import {
  chatMessageMetadataLabels,
  type ChatMessage,
} from "@/lib/chat-ui-types";

export type ChatMessagePart = ChatMessage["parts"][number];

export interface ChatPartRenderContext {
  message: ChatMessage;
  messageIndex: number;
  part: ChatMessagePart;
  partIndex: number;
  streaming: boolean;
}

export interface ChatMessageRenderContext {
  message: ChatMessage;
  messageIndex: number;
  streaming: boolean;
}

export interface ChatMessageRowProps extends ChatMessageRenderContext {
  executionRuntime?: ExecutionTimelineRuntime;
  userAvatar: ReactNode;
  assistantAvatar: ReactNode;
  renderPart: (context: ChatPartRenderContext) => ReactNode;
  renderActions?: (context: ChatMessageRenderContext) => ReactNode;
  renderPrelude?: (context: ChatMessageRenderContext) => ReactNode;
  renderEpilogue?: (context: ChatMessageRenderContext) => ReactNode;
  /**
   * Values outside the immutable message that affect renderer output. Function
   * identities are deliberately ignored so inline renderers do not redraw the
   * completed transcript on every composer or workspace state update.
   */
  renderDependencies: readonly unknown[];
  showStreamCursor?: boolean;
}

export function chatMessageRowPropsAreEqual(previous: ChatMessageRowProps, next: ChatMessageRowProps) {
  return chatTranscriptRowSnapshotEqual(previous, next);
}

function ChatMessageRowComponent({
  message,
  messageIndex,
  streaming,
  executionRuntime,
  userAvatar,
  assistantAvatar,
  renderPart,
  renderActions,
  renderPrelude,
  renderEpilogue,
  showStreamCursor = true,
}: ChatMessageRowProps) {
  const context: ChatMessageRenderContext = { message, messageIndex, streaming };
  const projectedParts = projectChatMessageParts(message.parts);
  const metadata = chatMessageMetadataLabels(message.metadata);

  return (
    <article className={`message-row ${message.role}`}>
      <div className="message-avatar">{message.role === "user" ? userAvatar : assistantAvatar}</div>
      <div className="message-body">
        <div className="message-author">
          <span className="message-author-identity">
            <span>{message.role === "user" ? "You" : "Fusion"}</span>
            {(metadata.timestamp || metadata.model || metadata.tokens || metadata.status) && (
              <span className={`message-presentation-metadata${metadata.status ? " warning" : ""}`}>
                {[metadata.timestamp, metadata.model, metadata.tokens, metadata.status].filter(Boolean).join(" · ")}
              </span>
            )}
          </span>
        </div>
        {renderPrelude?.(context)}
        <ExecutionTimeline message={message} runtime={executionRuntime ?? streaming} />
        {projectedParts.map(({ part, originalIndex }) => renderPart({
          ...context,
          part,
          partIndex: originalIndex,
        }))}
        {showStreamCursor && streaming && (
          <span className="stream-head-cursor" role="status" aria-label="Fusion is streaming"><i /></span>
        )}
        {renderEpilogue?.(context)}
        {renderActions?.(context)}
      </div>
    </article>
  );
}

export const ChatMessageRow = memo(ChatMessageRowComponent, chatMessageRowPropsAreEqual);
ChatMessageRow.displayName = "ChatMessageRow";

export interface ChatTranscriptProps {
  threadId: string;
  messages: readonly ChatMessage[];
  status: ChatStatus;
  executionRuntime?: ExecutionTimelineRuntime;
  userAvatar: ReactNode;
  assistantAvatar: ReactNode;
  renderPart: (context: ChatPartRenderContext) => ReactNode;
  renderActions?: (context: ChatMessageRenderContext) => ReactNode;
  renderPrelude?: (context: ChatMessageRenderContext) => ReactNode;
  renderEpilogue?: (context: ChatMessageRenderContext) => ReactNode;
  renderDependencies: readonly unknown[];
  errorMessage?: string | null;
  onDismissError?: () => void;
  onReconnectError?: () => void;
  workingLabel?: string;
  showStreamCursor?: boolean;
}

export function ChatTranscript({
  threadId,
  messages,
  status,
  executionRuntime,
  userAvatar,
  assistantAvatar,
  renderPart,
  renderActions,
  renderPrelude,
  renderEpilogue,
  renderDependencies,
  errorMessage,
  onDismissError,
  onReconnectError,
  workingLabel = "Fusion is working…",
  showStreamCursor = true,
}: ChatTranscriptProps) {
  const lastMessageId = messages.at(-1)?.id;
  useChatRenderMetrics({ threadId, messages, status, failed: Boolean(errorMessage) });

  return (
    <>
      {messages.map((message, messageIndex) => (
        <ChatMessageRow
          key={message.id}
          message={message}
          messageIndex={messageIndex}
          streaming={message.role === "assistant" && status === "streaming" && message.id === lastMessageId}
          executionRuntime={message.role === "assistant" && message.id === lastMessageId ? executionRuntime : undefined}
          userAvatar={userAvatar}
          assistantAvatar={assistantAvatar}
          renderPart={renderPart}
          renderActions={renderActions}
          renderPrelude={renderPrelude}
          renderEpilogue={renderEpilogue}
          renderDependencies={renderDependencies}
          showStreamCursor={showStreamCursor}
        />
      ))}
      {(status === "submitted" || status === "streaming") && (
        <div className="thinking-row" role="status"><LoaderCircle className="spin" size={15} /><span>{workingLabel}</span></div>
      )}
      {errorMessage && (
        <div className="chat-error" role="alert">
          <span>{errorMessage}</span>
          {onReconnectError && <button type="button" onClick={onReconnectError}>Reconnect</button>}
          {onDismissError && <button type="button" onClick={onDismissError}>Dismiss</button>}
        </div>
      )}
    </>
  );
}
