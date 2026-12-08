"use client";

import {
  useCallback,
  useEffect,
  useRef,
  useState,
  type Dispatch,
  type MutableRefObject,
  type SetStateAction,
} from "react";
import { useStableEvent } from "@/hooks/use-stable-event";
import { shouldPresentBrowserFrame } from "@/lib/browser-frame-revision";

interface BrowserFrameState {
  readonly screenshot: string | null;
  readonly viewport?: { readonly width: number; readonly height: number };
}

export interface AgentBrowserFrameTransportOptions<State extends BrowserFrameState> {
  readonly threadId: string;
  readonly workspaceKey: string;
  readonly setBrowser: Dispatch<SetStateAction<State | null>>;
  readonly setFrameError: Dispatch<SetStateAction<string | null>>;
  readonly enabled: boolean;
  readonly initialStateReady: MutableRefObject<boolean>;
  readonly stateRevision: MutableRefObject<number>;
  readonly actionRequestActive: MutableRefObject<boolean>;
  readonly actionReceiptsPending: MutableRefObject<Set<string>>;
  readonly userControlActive: MutableRefObject<boolean>;
  readonly onFrameReady?: (startedAt: number, readyAt: number) => void;
  readonly onFramePainted?: (paintedAt: number) => void;
}

function browserFrameEndpoint(threadId: string, workspaceKey: string, frameRevision?: number) {
  const query = new URLSearchParams({ threadId, workspaceKey, view: "frame" });
  if (frameRevision !== undefined) query.set("frameRevision", String(frameRevision));
  return `/api/browser?${query}`;
}

/**
 * Owns the volatile browser raster independently from browser chrome.
 *
 * The transport deliberately uses short revisioned requests instead of an
 * indefinite response stream. Long-lived streams were repeatedly terminated
 * by the public proxy and Next response plumbing, which made a healthy
 * Chromium page flash, reconnect, and lose wheel input. The broker keeps the
 * CDP producer warm; this hook asks only for a newer revision and leaves the
 * last good image mounted when the network is briefly unavailable.
 */
export function useAgentBrowserFrameTransport<State extends BrowserFrameState>({
  threadId,
  workspaceKey,
  setBrowser,
  setFrameError,
  enabled,
  initialStateReady,
  stateRevision,
  actionRequestActive,
  userControlActive,
  onFrameReady = () => undefined,
  onFramePainted = () => undefined,
}: AgentBrowserFrameTransportOptions<State>) {
  const [frameLatencyMs, setFrameLatencyMs] = useState<number | null>(null);
  // React only needs the first accepted raster to mount the image. Later
  // frames update its DOM node directly without rerendering browser chrome.
  const [firstFrame, setFirstFrame] = useState<{ threadId: string; workspaceKey: string; url: string } | null>(null);
  const frameSrc = firstFrame?.threadId === threadId && firstFrame.workspaceKey === workspaceKey ? firstFrame.url : null;
  const hasLiveFrame = frameSrc !== null;
  const frameRequestActive = useRef(false);
  const frameRequestController = useRef<AbortController | null>(null);
  const frameObjectUrl = useRef<string | null>(null);
  const frameImageElementRef = useRef<HTMLImageElement | null>(null);
  const frameElement = useRef<HTMLDivElement | null>(null);
  const frameTelemetryUpdatedAt = useRef(0);
  const recoveryFailureCount = useRef(0);
  const recoveryFailureStartedAt = useRef<number | null>(null);
  const frameRevision = useRef(0);
  const frameTarget = useRef<string | null>(null);
  const optimisticScrollOffset = useRef(0);
  const optimisticScrollResetTimer = useRef<ReturnType<typeof setTimeout> | null>(null);
  const interactionUntil = useRef(0);
  const frameRefreshTimer = useRef<ReturnType<typeof setTimeout> | null>(null);
  const wakePollingLoop = useRef<(() => void) | null>(null);
  const notifyFrameReady = useStableEvent(onFrameReady);
  const notifyFramePainted = useStableEvent(onFramePainted);

  const frameImageElement = useCallback((element: HTMLImageElement | null) => {
    frameImageElementRef.current = element;
    // The browser state only needs to retain that a raster exists. The current
    // object URL lives in this transport so frame cadence never rerenders the
    // browser chrome or its semantic controls. If React remounts the image
    // while rearranging panes, restore the newest non-revoked raster before
    // paint instead of trusting the stale sentinel URL in browser state.
    if (element && frameObjectUrl.current) element.src = frameObjectUrl.current;
  }, []);

  const resetOptimisticScroll = useCallback(() => {
    if (optimisticScrollResetTimer.current) {
      clearTimeout(optimisticScrollResetTimer.current);
      optimisticScrollResetTimer.current = null;
    }
    optimisticScrollOffset.current = 0;
    if (frameElement.current) frameElement.current.style.transform = "";
  }, []);

  const applyOptimisticScroll = useCallback((deltaY: number) => {
    // Keep feedback intentionally small. Translating a full screenshot by a
    // wheel delta exposed a black seam and made a stable page appear to jump
    // while Chromium was still applying the real scroll remotely.
    optimisticScrollOffset.current = Math.max(-12, Math.min(12, optimisticScrollOffset.current - (deltaY * 0.08)));
    if (frameElement.current) {
      frameElement.current.style.transform = `translate3d(0, ${optimisticScrollOffset.current}px, 0)`;
    }
    if (optimisticScrollResetTimer.current) clearTimeout(optimisticScrollResetTimer.current);
    // A dropped raster must not leave the previous page translated with a
    // permanent black seam. A successful frame clears this timer sooner.
    optimisticScrollResetTimer.current = setTimeout(resetOptimisticScroll, 900);
  }, [resetOptimisticScroll]);

  const abortFrameRequest = useCallback(() => {
    frameRequestController.current?.abort();
  }, []);

  const syncFrameRevision = useCallback((revision: number) => {
    frameRevision.current = Number.isSafeInteger(revision) ? revision : 0;
  }, []);

  const presentFrame = useStableEvent(async (
    blob: Blob,
    viewport: { width: number; height: number } | null,
    revision: number,
    target: string | null,
    startedAt: number,
    expectedStateRevision: number,
    signal: AbortSignal,
  ) => {
    if (
      signal.aborted || expectedStateRevision !== stateRevision.current
      || actionRequestActive.current
    ) return;
    // Ignore an out-of-order raster from a superseded request. Pane restores,
    // reconnects, and public-proxy retries can complete in a different order;
    // painting an older revision is perceived as the page "freaking out."
    if (!shouldPresentBrowserFrame({
      hasCurrentFrame: Boolean(frameObjectUrl.current),
      currentRevision: frameRevision.current,
      nextRevision: revision,
    })) {
      setFrameError(null);
      recoveryFailureCount.current = 0;
      recoveryFailureStartedAt.current = null;
      return;
    }

    const nextObjectUrl = URL.createObjectURL(blob);
    const decodedFrame = new Image();
    decodedFrame.src = nextObjectUrl;
    try {
      await decodedFrame.decode();
    } catch {
      URL.revokeObjectURL(nextObjectUrl);
      throw new Error("The live browser frame could not be decoded.");
    }
    if (
      signal.aborted || expectedStateRevision !== stateRevision.current
      || actionRequestActive.current
    ) {
      URL.revokeObjectURL(nextObjectUrl);
      return;
    }

    if (Number.isSafeInteger(revision)) frameRevision.current = revision;
    frameTarget.current = target;
    const previousObjectUrl = frameObjectUrl.current;
    frameObjectUrl.current = nextObjectUrl;
    if (!previousObjectUrl) setFirstFrame({ threadId, workspaceKey, url: nextObjectUrl });
    resetOptimisticScroll();
    if (frameImageElementRef.current) {
      frameImageElementRef.current.src = nextObjectUrl;
      if (viewport) {
        setBrowser((current) => current && (current.viewport?.width !== viewport.width || current.viewport?.height !== viewport.height)
          ? { ...current, viewport }
          : current);
      }
    } else {
      setBrowser((current) => current ? {
        ...current,
        screenshot: nextObjectUrl,
        viewport: viewport ?? current.viewport,
      } : current);
    }

    const readyAt = performance.now();
    const frameLatency = Math.max(0, Math.round(readyAt - startedAt));
    notifyFrameReady(startedAt, readyAt);
    requestAnimationFrame(() => notifyFramePainted(performance.now()));
    if (performance.now() - frameTelemetryUpdatedAt.current > 1_000) {
      frameTelemetryUpdatedAt.current = performance.now();
      setFrameLatencyMs(frameLatency);
    }
    if (previousObjectUrl) requestAnimationFrame(() => URL.revokeObjectURL(previousObjectUrl));
    setFrameError(null);
    recoveryFailureCount.current = 0;
    recoveryFailureStartedAt.current = null;
  });

  const loadFrame = useStableEvent(async () => {
    if (!enabled || document.visibilityState !== "visible") return;
    if (!initialStateReady.current || frameRequestActive.current || actionRequestActive.current) return;
    frameRequestActive.current = true;
    const expectedStateRevision = stateRevision.current;
    const controller = new AbortController();
    frameRequestController.current = controller;
    const startedAt = performance.now();
    try {
      const knownRevision = frameObjectUrl.current ? frameRevision.current : undefined;
      const response = await fetch(browserFrameEndpoint(threadId, workspaceKey, knownRevision), {
        cache: "no-store",
        signal: controller.signal,
      });
      if (!response.ok) {
        const payload = await response.json().catch(() => null) as { error?: string } | null;
        const message = payload?.error ?? "The live browser frame could not be loaded.";
        if (response.status === 423 && !controller.signal.aborted) setFrameError(message);
        throw new Error(message);
      }
      const nextRevision = Number.parseInt(response.headers.get("X-Fusion-Frame-Revision") ?? "", 10);
      if (response.status === 204) {
        notifyFrameReady(startedAt, performance.now());
        // A healthy unchanged response is still a complete recovery. Without
        // this clear, one transient failure could leave OFFLINE/Reconnect
        // chrome mounted forever even while the stable page remained live.
        setFrameError(null);
        recoveryFailureCount.current = 0;
        recoveryFailureStartedAt.current = null;
        return;
      }
      const width = Number.parseInt(response.headers.get("X-Fusion-Viewport-Width") ?? "", 10);
      const height = Number.parseInt(response.headers.get("X-Fusion-Viewport-Height") ?? "", 10);
      const viewport = Number.isFinite(width) && Number.isFinite(height) ? { width, height } : null;
      // Do not advance frameRevision before presentFrame validates and paints
      // this response. Doing so makes the new response compare equal to the
      // current revision and reject itself as stale, freezing the first raster
      // on screen while polling continues underneath it.
      await presentFrame(await response.blob(), viewport, nextRevision, response.headers.get("X-Fusion-Frame-Target"), startedAt, expectedStateRevision, controller.signal);
    } catch (nextError) {
      if (nextError instanceof DOMException && nextError.name === "AbortError") return;
      recoveryFailureCount.current += 1;
      recoveryFailureStartedAt.current ??= performance.now();
      const failureDurationMs = performance.now() - recoveryFailureStartedAt.current;
      // A rolling deployment can briefly serve a pod before its secret-backed
      // browser transport is available. Retain the last raster and retry in
      // the background instead of replacing the page with a fatal banner.
      // Cold boot gets an actionable error after a bounded grace period.
      const visibleFailureAfterMs = frameObjectUrl.current ? 45_000 : 10_000;
      if (failureDurationMs >= visibleFailureAfterMs) {
        setFrameError(nextError instanceof Error ? nextError.message : "The live browser frame could not be loaded.");
      }
    } finally {
      if (frameRequestController.current === controller) frameRequestController.current = null;
      frameRequestActive.current = false;
    }
  });

  const scheduleFrameRefresh = useCallback((delay = 80) => {
    if (frameRefreshTimer.current) clearTimeout(frameRefreshTimer.current);
    frameRefreshTimer.current = setTimeout(() => {
      frameRefreshTimer.current = null;
      void loadFrame();
    }, delay);
  }, [loadFrame]);

  const markInteractionActive = useCallback((durationMs = 1_200) => {
    interactionUntil.current = Math.max(interactionUntil.current, performance.now() + durationMs);
    wakePollingLoop.current?.();
    scheduleFrameRefresh(16);
  }, [scheduleFrameRefresh]);

  useEffect(() => {
    let cancelled = false;
    let waitTimer: ReturnType<typeof setTimeout> | null = null;
    let wakeWait: (() => void) | null = null;

    const wait = (delayMs: number) => new Promise<void>((resolve) => {
      const finish = () => {
        if (waitTimer) clearTimeout(waitTimer);
        waitTimer = null;
        wakeWait = null;
        resolve();
      };
      wakeWait = finish;
      waitTimer = setTimeout(finish, delayMs);
    });
    wakePollingLoop.current = () => wakeWait?.();

    const run = async () => {
      while (!cancelled) {
        if (enabled && document.visibilityState === "visible" && initialStateReady.current) await loadFrame();
        if (cancelled) break;
        const now = performance.now();
        const recoveryDelay = recoveryFailureCount.current > 0
          ? Math.min(5_000, 300 * (2 ** Math.min(recoveryFailureCount.current - 1, 4)))
          : null;
        const delay = recoveryDelay ?? (!frameObjectUrl.current
          ? 240
          : now < interactionUntil.current
            ? 96
            : userControlActive.current
              ? 1_500
              : 6_000);
        await wait(delay);
      }
    };

    const handleVisibility = () => {
      if (document.visibilityState !== "visible") frameRequestController.current?.abort();
      wakePollingLoop.current?.();
    };
    document.addEventListener("visibilitychange", handleVisibility);
    void run();
    return () => {
      cancelled = true;
      frameRequestController.current?.abort();
      if (waitTimer) clearTimeout(waitTimer);
      wakeWait?.();
      wakePollingLoop.current = null;
      document.removeEventListener("visibilitychange", handleVisibility);
    };
  }, [enabled, initialStateReady, loadFrame, threadId, userControlActive, workspaceKey]);

  useEffect(() => {
    // A frame belongs to exactly one durable browser session. Reusing its
    // object URL after a chat/workspace switch can display the old page while
    // the new session is booting and can map wheel/click coordinates onto the
    // wrong Chromium viewport.
    frameRequestController.current?.abort();
    recoveryFailureCount.current = 0;
    recoveryFailureStartedAt.current = null;
    frameRevision.current = 0;
    frameTarget.current = null;
    resetOptimisticScroll();
    if (frameObjectUrl.current) URL.revokeObjectURL(frameObjectUrl.current);
    frameObjectUrl.current = null;
    if (frameImageElementRef.current) frameImageElementRef.current.removeAttribute("src");
    const resetUi = window.requestAnimationFrame(() => {
      if (frameObjectUrl.current) return;
      setFirstFrame(null);
      setFrameError(null);
      setBrowser((current) => current ? { ...current, screenshot: null } : current);
    });
    return () => window.cancelAnimationFrame(resetUi);
  }, [resetOptimisticScroll, setBrowser, setFrameError, threadId, workspaceKey]);

  useEffect(() => () => {
    frameRequestController.current?.abort();
    if (frameRefreshTimer.current) clearTimeout(frameRefreshTimer.current);
    if (optimisticScrollResetTimer.current) clearTimeout(optimisticScrollResetTimer.current);
    if (frameObjectUrl.current) URL.revokeObjectURL(frameObjectUrl.current);
  }, []);

  return {
    frameElement,
    frameImageElement,
    frameTarget,
    frameLatencyMs,
    frameSrc,
    hasLiveFrame,
    markInteractionActive,
    applyOptimisticScroll,
    abortFrameRequest,
    syncFrameRevision,
    scheduleFrameRefresh,
  } as const;
}
