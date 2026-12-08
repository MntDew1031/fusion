"use client";

import { isToolUIPart } from "ai";
import { useCallback, type RefObject } from "react";
import { useChatTranscriptWindow } from "@/hooks/use-chat-transcript-window";
import { usePromptContextScope } from "@/hooks/use-context-inspector-controller";
import { useFusionChatController } from "@/hooks/use-fusion-chat-controller";
import {
  useFusionChatTransport,
  type FusionChatTransportOptions,
} from "@/hooks/use-fusion-chat";
import { useSmartChatScroll } from "@/hooks/use-smart-chat-scroll";
import { getClientChatSnapshot } from "@/lib/client-chat-context";
import type { ChatMessage } from "@/lib/chat-ui-types";

type SharedTransportOptions = Omit<
  FusionChatTransportOptions,
  "threadId" | "getEditorState"
>;

export interface WorkspaceChatRuntimeOptions {
  readonly primaryThreadId: string;
  readonly secondaryThreadId: string;
  readonly reloadKey: unknown;
  readonly enabled: boolean;
  readonly appliedToolCalls: RefObject<Set<string>>;
  readonly transport: SharedTransportOptions;
}

/** Owns editor-context scoping, both transports, primary chat lifecycle, transcript windowing, and scroll state. */
export function useWorkspaceChatRuntime({
  primaryThreadId,
  secondaryThreadId,
  reloadKey,
  enabled,
  appliedToolCalls,
  transport: sharedTransport,
}: WorkspaceChatRuntimeOptions) {
  const {
    inspectorOpen: contextInspectorOpen,
    setInspectorOpen: setContextInspectorOpen,
    excludedPaths: excludedContextPaths,
    getScopedSnapshot: getPrimaryEditorState,
    excludePath: excludeContextPath,
    restorePath: restoreContextPath,
  } = usePromptContextScope(getClientChatSnapshot);
  const getSecondaryEditorState = useCallback(
    () => ({ ...getPrimaryEditorState(), threadId: secondaryThreadId }),
    [getPrimaryEditorState, secondaryThreadId],
  );
  const handlePrimaryHistoryLoaded = useCallback((history: readonly ChatMessage[]) => {
    for (const message of history) {
      for (const part of message.parts) {
        if (isToolUIPart(part) && part.state === "output-available") {
          appliedToolCalls.current.add(part.toolCallId);
        }
      }
    }
  }, [appliedToolCalls]);
  const primaryTransport = useFusionChatTransport({
    ...sharedTransport,
    threadId: primaryThreadId,
    getEditorState: getPrimaryEditorState,
  });
  const secondaryTransport = useFusionChatTransport({
    ...sharedTransport,
    threadId: secondaryThreadId,
    getEditorState: getSecondaryEditorState,
  });
  const chat = useFusionChatController({
    threadId: primaryThreadId,
    resourceId: sharedTransport.resourceId,
    transport: primaryTransport,
    enabled,
    reloadKey,
    onHistoryLoaded: handlePrimaryHistoryLoaded,
  });
  const scroll = useSmartChatScroll({ followKey: chat.messages });
  const transcript = useChatTranscriptWindow(chat.messages, primaryThreadId);

  return {
    context: {
      contextInspectorOpen,
      setContextInspectorOpen,
      excludedContextPaths,
      getPrimaryEditorState,
      excludeContextPath,
      restoreContextPath,
    },
    secondaryTransport,
    chat,
    scroll,
    transcript,
  };
}
