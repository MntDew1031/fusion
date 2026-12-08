"use client";

import {
  isFileUIPart,
  isReasoningUIPart,
  isTextUIPart,
  isToolUIPart,
  type DynamicToolUIPart,
  type ToolUIPart,
} from "ai";
import type { ReactNode } from "react";
import { ChatAttachmentCard } from "@/components/chat/chat-attachment-card";
import type { ChatPartRenderContext } from "@/components/chat/chat-transcript";
import { ChatMessageContent, ModelReasoningDisclosure, type AssistantCodeFileProposal } from "@/components/chat-message-content";
import type { ArtifactCitationSegment } from "@/lib/chat-content";
import { dataUrlBytes, fusionAttachmentData } from "@/components/workspace/ide-workspace-utils";

export type ChatToolPart = ToolUIPart | DynamicToolUIPart;

export interface ChatPartRendererProps extends ChatPartRenderContext {
  readonly canRunShell: boolean;
  readonly showModelReasoning?: boolean;
  readonly onRunShell?: (command: string) => void;
  readonly onOpenMemoryCitation?: (path: string) => void;
  readonly onOpenArtifactCitation?: (citation: ArtifactCitationSegment) => void;
  readonly onProposeFileEdit?: (proposal: AssistantCodeFileProposal) => void;
  readonly renderTool: (part: ChatToolPart) => ReactNode;
}

export function ChatPartRenderer({
  message,
  part,
  partIndex,
  canRunShell,
  showModelReasoning = true,
  onRunShell,
  onOpenMemoryCitation,
  onOpenArtifactCitation,
  onProposeFileEdit,
  renderTool,
}: ChatPartRendererProps) {
  if (isReasoningUIPart(part)) {
    if (!showModelReasoning) return null;
    return (
      <ModelReasoningDisclosure
        key={`${message.id}-reasoning-${partIndex}`}
        text={part.text}
        streaming={part.state === "streaming"}
      />
    );
  }

  if (isTextUIPart(part)) {
    if (part.text.startsWith("[Fusion attachment:")) return null;
    return (
      <ChatMessageContent
        key={`${message.id}-${partIndex}`}
        text={part.text}
        hideModelReasoning={message.role === "assistant"}
        canRunShell={canRunShell}
        onRunShell={onRunShell ?? (() => undefined)}
        onOpenMemoryCitation={onOpenMemoryCitation}
        onOpenArtifactCitation={onOpenArtifactCitation}
        onProposeFileEdit={message.role === "assistant" && onProposeFileEdit
          ? (proposal) => onProposeFileEdit({
              ...proposal,
              sourceMessageId: message.id,
              sourcePartIndex: partIndex,
            })
          : undefined}
      />
    );
  }

  if (isFileUIPart(part)) {
    return (
      <ChatAttachmentCard
        key={`${message.id}-file-${partIndex}`}
        name={part.filename ?? "Attachment"}
        mediaType={part.mediaType}
        bytes={dataUrlBytes(part.url)}
        url={part.mediaType.startsWith("image/") ? part.url : undefined}
      />
    );
  }

  const attachmentData = fusionAttachmentData(part);
  if (attachmentData) {
    return (
      <ChatAttachmentCard
        key={`${message.id}-attachment-${partIndex}`}
        name={attachmentData.name}
        mediaType={attachmentData.mediaType}
        bytes={attachmentData.bytes}
      />
    );
  }

  if (isToolUIPart(part)) return renderTool(part);
  return null;
}
