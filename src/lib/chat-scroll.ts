export interface ChatScrollMetrics {
  readonly scrollTop: number;
  readonly scrollHeight: number;
  readonly clientHeight: number;
}

export const DEFAULT_CHAT_SCROLL_THRESHOLD_PX = 96;

export type ChatScrollOwnership = "following" | "detached";

export type ChatScrollEvent =
  | { readonly type: "reader-scroll"; readonly nearEnd: boolean }
  | { readonly type: "content-change" }
  | { readonly type: "return-to-latest" };

export interface ChatScrollTransition {
  readonly ownership: ChatScrollOwnership;
  readonly requestScroll: boolean;
}

export function reduceChatScrollOwnership(
  ownership: ChatScrollOwnership,
  event: ChatScrollEvent,
): ChatScrollTransition {
  if (event.type === "reader-scroll") {
    return {
      ownership: event.nearEnd ? "following" : "detached",
      requestScroll: false,
    };
  }

  if (event.type === "return-to-latest") {
    return { ownership: "following", requestScroll: true };
  }

  return {
    ownership,
    requestScroll: ownership === "following",
  };
}

export function distanceFromScrollEnd(metrics: ChatScrollMetrics) {
  return Math.max(0, metrics.scrollHeight - metrics.clientHeight - metrics.scrollTop);
}

export function isNearScrollEnd(
  metrics: ChatScrollMetrics,
  thresholdPx = DEFAULT_CHAT_SCROLL_THRESHOLD_PX,
) {
  return distanceFromScrollEnd(metrics) <= Math.max(0, thresholdPx);
}
