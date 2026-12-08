"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import {
  DEFAULT_CHAT_SCROLL_THRESHOLD_PX,
  isNearScrollEnd,
  reduceChatScrollOwnership,
  type ChatScrollOwnership,
} from "@/lib/chat-scroll";

export interface SmartChatScrollOptions {
  readonly followKey: unknown;
  readonly thresholdPx?: number;
}

export interface SmartChatScrollController {
  readonly containerRef: React.RefObject<HTMLDivElement | null>;
  readonly isNearBottom: boolean;
  readonly onScroll: () => void;
  readonly pinToLatest: (behavior?: ScrollBehavior) => void;
}

export function useSmartChatScroll({
  followKey,
  thresholdPx = DEFAULT_CHAT_SCROLL_THRESHOLD_PX,
}: SmartChatScrollOptions): SmartChatScrollController {
  const containerRef = useRef<HTMLDivElement>(null);
  const ownershipRef = useRef<ChatScrollOwnership>("following");
  const pendingScrollFrameRef = useRef<number | null>(null);
  const [isNearBottom, setIsNearBottom] = useState(true);

  const cancelPendingScroll = useCallback(() => {
    if (pendingScrollFrameRef.current === null) return;
    window.cancelAnimationFrame(pendingScrollFrameRef.current);
    pendingScrollFrameRef.current = null;
  }, []);

  const scheduleScrollToLatest = useCallback((behavior: ScrollBehavior) => {
    cancelPendingScroll();
    const frame = window.requestAnimationFrame(() => {
      if (pendingScrollFrameRef.current === frame) pendingScrollFrameRef.current = null;
      const element = containerRef.current;
      if (!element || ownershipRef.current !== "following") return;
      element.scrollTo({ top: element.scrollHeight, behavior });
    });
    pendingScrollFrameRef.current = frame;
    return frame;
  }, [cancelPendingScroll]);

  const measure = useCallback(() => {
    const element = containerRef.current;
    if (!element) return true;
    return isNearScrollEnd(element, thresholdPx);
  }, [thresholdPx]);

  const onScroll = useCallback(() => {
    const next = measure();
    ownershipRef.current = reduceChatScrollOwnership(ownershipRef.current, {
      type: "reader-scroll",
      nearEnd: next,
    }).ownership;
    if (!next) cancelPendingScroll();
    setIsNearBottom(next);
  }, [cancelPendingScroll, measure]);

  const pinToLatest = useCallback((behavior: ScrollBehavior = "smooth") => {
    const transition = reduceChatScrollOwnership(ownershipRef.current, {
      type: "return-to-latest",
    });
    ownershipRef.current = transition.ownership;
    setIsNearBottom(true);
    if (transition.requestScroll) scheduleScrollToLatest(behavior);
  }, [scheduleScrollToLatest]);

  useEffect(() => {
    const transition = reduceChatScrollOwnership(ownershipRef.current, {
      type: "content-change",
    });
    ownershipRef.current = transition.ownership;
    if (!transition.requestScroll) {
      cancelPendingScroll();
      return;
    }
    const frame = scheduleScrollToLatest("auto");
    return () => {
      if (pendingScrollFrameRef.current !== frame) return;
      window.cancelAnimationFrame(frame);
      pendingScrollFrameRef.current = null;
    };
  }, [cancelPendingScroll, followKey, scheduleScrollToLatest]);

  useEffect(() => () => cancelPendingScroll(), [cancelPendingScroll]);

  return { containerRef, isNearBottom, onScroll, pinToLatest };
}
