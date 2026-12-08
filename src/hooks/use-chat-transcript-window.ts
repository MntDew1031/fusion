"use client";

import { useCallback, useMemo, useState } from "react";
import {
  DEFAULT_TRANSCRIPT_REVEAL_STEP,
  DEFAULT_TRANSCRIPT_WINDOW_SIZE,
  projectChatTranscriptWindow,
  type ChatTranscriptWindow,
} from "@/lib/chat-transcript-window";
import type { ChatMessage } from "@/lib/chat-ui-types";

export interface ChatTranscriptWindowController extends ChatTranscriptWindow {
  readonly revealStep: number;
  readonly revealEarlier: () => void;
  readonly revealAll: () => void;
}

export function useChatTranscriptWindow(
  messages: readonly ChatMessage[],
  threadId: string,
  windowSize: number = DEFAULT_TRANSCRIPT_WINDOW_SIZE,
  revealStep: number = DEFAULT_TRANSCRIPT_REVEAL_STEP,
): ChatTranscriptWindowController {
  const windowKey = `${threadId}\u0000${windowSize}`;
  const [windowState, setWindowState] = useState({ key: windowKey, visibleCount: windowSize });
  const requestedVisibleCount = windowState.key === windowKey
    ? windowState.visibleCount
    : windowSize;

  const transcriptWindow = useMemo(
    () => projectChatTranscriptWindow(messages, requestedVisibleCount),
    [messages, requestedVisibleCount],
  );
  const revealEarlier = useCallback(() => {
    setWindowState({ key: windowKey, visibleCount: requestedVisibleCount + revealStep });
  }, [requestedVisibleCount, revealStep, windowKey]);
  const revealAll = useCallback(() => {
    setWindowState({ key: windowKey, visibleCount: Number.POSITIVE_INFINITY });
  }, [windowKey]);

  return {
    ...transcriptWindow,
    revealStep,
    revealEarlier,
    revealAll,
  };
}
