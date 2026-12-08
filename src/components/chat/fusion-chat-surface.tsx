"use client";

import { History, LoaderCircle } from "lucide-react";
import {
  memo,
  type ReactNode,
  type Ref,
  type UIEventHandler,
} from "react";
import {
  ChatTranscript,
  type ChatTranscriptProps,
} from "@/components/chat/chat-transcript";
import type { FusionChatLoadState } from "@/hooks/use-fusion-chat-controller";
import { useRenderCommitDiagnostic } from "@/hooks/use-render-commit-diagnostic";
import { resolveFusionChatSurfaceView } from "@/lib/fusion-chat-surface-state";

export interface FusionChatSurfaceProps extends ChatTranscriptProps {
  readonly loadState: FusionChatLoadState;
  readonly className: string;
  readonly ariaLabel?: string;
  readonly viewportRef?: Ref<HTMLDivElement>;
  readonly onViewportScroll?: UIEventHandler<HTMLDivElement>;
  readonly loadingState?: ReactNode;
  readonly loadErrorState?: ReactNode;
  readonly emptyState?: ReactNode;
  readonly beforeTranscript?: ReactNode;
  readonly afterTranscript?: ReactNode;
  readonly jumpToLatest?: {
    readonly visible: boolean;
    readonly onActivate: () => void;
    readonly label?: string;
    readonly icon?: ReactNode;
  };
}

function DefaultLoadingState() {
  return (
    <div className="session-loading-state" role="status">
      <LoaderCircle className="spin" size={20} />
      <strong>Loading chat</strong>
      <span>Restoring this conversation from Fusion memory…</span>
    </div>
  );
}

function DefaultLoadErrorState() {
  return (
    <div className="session-loading-state session-load-error" role="alert">
      <History size={20} />
      <strong>Chat could not be loaded</strong>
      <span>Choose it again to retry, or start a new chat.</span>
    </div>
  );
}

function FusionChatSurfaceComponent({
  loadState,
  className,
  ariaLabel = "Fusion conversation",
  viewportRef,
  onViewportScroll,
  loadingState,
  loadErrorState,
  emptyState,
  beforeTranscript,
  afterTranscript,
  jumpToLatest,
  ...transcriptProps
}: FusionChatSurfaceProps) {
  useRenderCommitDiagnostic(ariaLabel.startsWith("Primary") ? "primary-chat" : "secondary-chat");
  const view = resolveFusionChatSurfaceView(loadState, transcriptProps.messages.length);
  const busy = view === "loading" || transcriptProps.status === "submitted" || transcriptProps.status === "streaming";

  return (
    <>
      <div
        className={className}
        ref={viewportRef}
        onScroll={onViewportScroll}
        role="region"
        aria-label={ariaLabel}
        aria-busy={busy}
      >
        {view === "loading" && (loadingState ?? <DefaultLoadingState />)}
        {view === "load-error" && (loadErrorState ?? <DefaultLoadErrorState />)}
        {view === "empty" && emptyState}
        {(view === "empty" || view === "transcript") && beforeTranscript}
        {(view === "empty" || view === "transcript") && (
          <ChatTranscript {...transcriptProps} />
        )}
        {(view === "empty" || view === "transcript") && afterTranscript}
      </div>
      {jumpToLatest?.visible && (
        <button type="button" className="jump-to-latest" onClick={jumpToLatest.onActivate}>
          {jumpToLatest.icon}
          <span>{jumpToLatest.label ?? "Jump to latest"}</span>
        </button>
      )}
    </>
  );
}

export const FusionChatSurface = memo(FusionChatSurfaceComponent);
FusionChatSurface.displayName = "FusionChatSurface";
