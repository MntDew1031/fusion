import type { FusionChatLoadState } from "@/hooks/use-fusion-chat-controller";

export type FusionChatSurfaceView = "loading" | "load-error" | "empty" | "transcript";

export function resolveFusionChatSurfaceView(
  loadState: FusionChatLoadState,
  messageCount: number,
): FusionChatSurfaceView {
  if (loadState === "loading") return "loading";
  if (loadState === "error") return "load-error";
  return messageCount === 0 ? "empty" : "transcript";
}
