"use client";

import {
  useCallback,
  useEffect,
  useRef,
  useState,
  type Dispatch,
  type MutableRefObject,
  type PointerEvent,
  type SetStateAction,
  type WheelEvent,
} from "react";

interface BrowserInputTarget {
  readonly ref: string;
  readonly x: number;
  readonly y: number;
  readonly width: number;
  readonly height: number;
}

interface BrowserInputState<Target extends BrowserInputTarget> {
  readonly screenshot?: string | null;
  readonly viewport?: { readonly width: number; readonly height: number };
  readonly targets: readonly Target[];
  readonly targetsFrameTarget?: string | null;
}

export interface AgentBrowserInputControllerOptions<
  Target extends BrowserInputTarget,
  State extends BrowserInputState<Target>,
> {
  readonly browser: State | null;
  readonly hasLiveFrame: boolean;
  readonly setSelectedTarget: Dispatch<SetStateAction<Target | null>>;
  readonly actionRequestActiveRef: MutableRefObject<boolean>;
  readonly frameTargetRef: MutableRefObject<string | null>;
  readonly markInteractionActive: (durationMs?: number) => void;
  readonly applyOptimisticScroll: (deltaY: number) => void;
  readonly queueFastAction: (action: Record<string, unknown>) => void;
}

/** Maps direct human pointer/wheel/resize input onto ordered browser actions. */
export function useAgentBrowserInputController<
  Target extends BrowserInputTarget,
  State extends BrowserInputState<Target>,
>({
  browser,
  hasLiveFrame,
  setSelectedTarget,
  frameTargetRef,
  markInteractionActive,
  applyOptimisticScroll,
  queueFastAction,
}: AgentBrowserInputControllerOptions<Target, State>) {
  const [clickPulse, setClickPulse] = useState<{ x: number; y: number } | null>(null);
  const viewportElement = useRef<HTMLDivElement | null>(null);
  const wheelTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const clickPulseTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const resizeTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const lastViewportSizeRef = useRef<{ width: number; height: number } | null>(null);
  const pendingWheelRef = useRef<{ deltaY: number; target: string | null } | null>(null);
  const touchGestureRef = useRef<{
    pointerId: number;
    startX: number;
    startY: number;
    lastY: number;
    moved: boolean;
    target: string | null;
  } | null>(null);
  useEffect(() => {
    // Session metadata arrives before the first raster. Resizing while that
    // recovery frame is still decoding advances the browser state revision
    // and can make the only boot frame look stale. Wait until a frame is on
    // screen, then reconcile Chromium to the pane dimensions.
    if (!hasLiveFrame) return;
    const node = viewportElement.current;
    if (!node || typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(([entry]) => {
      if (!entry) return;
      const width = Math.max(320, Math.min(2_560, Math.round(entry.contentRect.width)));
      const height = Math.max(240, Math.min(1_600, Math.round(entry.contentRect.height)));
      const previous = lastViewportSizeRef.current;
      // Split-pane gutters, mobile browser chrome, and fractional CSS pixels
      // can make ResizeObserver oscillate by one or two pixels. Do not resize
      // Chromium for that noise: every real resize invalidates the raster and
      // an exact comparison made an untouched page appear to thrash.
      if (previous && Math.abs(previous.width - width) < 6 && Math.abs(previous.height - height) < 6) return;
      if (resizeTimerRef.current) clearTimeout(resizeTimerRef.current);
      resizeTimerRef.current = setTimeout(() => {
        lastViewportSizeRef.current = { width, height };
        queueFastAction({ action: "resize", width, height });
      }, 420);
    });
    observer.observe(node);
    return () => observer.disconnect();
  }, [hasLiveFrame, queueFastAction]);

  function flushWheel() {
    wheelTimerRef.current = null;
    // Browser navigation and control admissions are independent from the
    // broker's ordered gesture queue. Holding wheel deltas until a separate
    // request completed made scroll input feel dropped on higher-latency LAN
    // and tunnel connections; the broker can safely serialize both streams.
    const pending = pendingWheelRef.current;
    pendingWheelRef.current = null;
    if (!pending || pending.target !== frameTargetRef.current) return;
    const rounded = Math.round(pending.deltaY);
    const deltaY = Math.max(-4_000, Math.min(4_000, rounded));
    if (deltaY) queueFastAction({ action: "scroll", deltaX: 0, deltaY, frameTarget: pending.target ?? undefined });
    if (rounded !== deltaY) {
      pendingWheelRef.current = { deltaY: rounded - deltaY, target: pending.target };
      wheelTimerRef.current = setTimeout(flushWheel, 48);
    }
  }

  function queueWheel(deltaY: number, target: string | null) {
    if (target !== frameTargetRef.current) return;
    markInteractionActive(2_200);
    applyOptimisticScroll(deltaY);
    const pending = pendingWheelRef.current;
    pendingWheelRef.current = { deltaY: (pending?.target === target ? pending.deltaY : 0) + deltaY, target };
    if (!wheelTimerRef.current) wheelTimerRef.current = setTimeout(flushWheel, 32);
  }

  const handleWheel = (event: WheelEvent<HTMLDivElement>) => {
    event.preventDefault();
    queueWheel(event.deltaY, frameTargetRef.current);
  };

  const activateRasterPoint = useCallback((clientX: number, clientY: number, node: HTMLDivElement, target: string | null) => {
    if (!browser || target !== frameTargetRef.current) return;
    const image = node.querySelector("img");
    if (!image) return;
    const box = image.getBoundingClientRect();
    const width = browser.viewport?.width || image.naturalWidth || 1_280;
    const height = browser.viewport?.height || image.naturalHeight || 720;
    const x = ((clientX - box.left) / box.width) * width;
    const y = ((clientY - box.top) / box.height) * height;
    markInteractionActive();
    const targets = (browser.targetsFrameTarget ?? null) === target ? browser.targets : [];
    const containing = targets
      .filter((target) => x >= target.x && x <= target.x + target.width && y >= target.y && y <= target.y + target.height)
      .sort((left, right) => left.width * left.height - right.width * right.height)[0];
    const nearest = containing ?? targets
      .map((target) => ({ target, distance: Math.hypot(x - (target.x + target.width / 2), y - (target.y + target.height / 2)) }))
      .filter((candidate) => candidate.distance <= 28)
      .sort((left, right) => left.distance - right.distance)[0]?.target;
    setSelectedTarget(nearest ?? null);
    setClickPulse({ x, y });
    if (clickPulseTimerRef.current) clearTimeout(clickPulseTimerRef.current);
    clickPulseTimerRef.current = setTimeout(() => setClickPulse(null), 520);
    queueFastAction({ action: "click-point", x: Math.round(x), y: Math.round(y), frameTarget: target ?? undefined });
  }, [browser, frameTargetRef, markInteractionActive, queueFastAction, setSelectedTarget]);

  const clickRaster = useCallback((event: PointerEvent<HTMLDivElement>) => {
    if (!browser || event.button !== 0) return;
    event.preventDefault();
    if (event.pointerType === "touch") {
      touchGestureRef.current = {
        pointerId: event.pointerId,
        startX: event.clientX,
        startY: event.clientY,
        lastY: event.clientY,
        moved: false,
        target: frameTargetRef.current,
      };
      event.currentTarget.setPointerCapture(event.pointerId);
      return;
    }
    activateRasterPoint(event.clientX, event.clientY, event.currentTarget, frameTargetRef.current);
  }, [activateRasterPoint, browser, frameTargetRef]);

  const moveRasterPointer = (event: PointerEvent<HTMLDivElement>) => {
    const gesture = touchGestureRef.current;
    if (!gesture || event.pointerId !== gesture.pointerId) return;
    event.preventDefault();
    const deltaY = gesture.lastY - event.clientY;
    gesture.lastY = event.clientY;
    if (!gesture.moved && Math.hypot(event.clientX - gesture.startX, event.clientY - gesture.startY) >= 7) {
      gesture.moved = true;
    }
    if (!gesture.moved || Math.abs(deltaY) < 0.5) return;
    queueWheel(deltaY, gesture.target);
  };

  const finishRasterPointer = useCallback((event: PointerEvent<HTMLDivElement>) => {
    const gesture = touchGestureRef.current;
    if (!gesture || event.pointerId !== gesture.pointerId) return;
    event.preventDefault();
    touchGestureRef.current = null;
    if (event.currentTarget.hasPointerCapture(event.pointerId)) event.currentTarget.releasePointerCapture(event.pointerId);
    if (!gesture.moved) activateRasterPoint(event.clientX, event.clientY, event.currentTarget, gesture.target);
  }, [activateRasterPoint]);

  const cancelRasterPointer = useCallback((event: PointerEvent<HTMLDivElement>) => {
    if (touchGestureRef.current?.pointerId === event.pointerId) touchGestureRef.current = null;
  }, []);

  const scroll = useCallback((deltaY: number) => {
    queueFastAction({ action: "scroll", deltaX: 0, deltaY, frameTarget: frameTargetRef.current ?? undefined });
  }, [frameTargetRef, queueFastAction]);

  useEffect(() => () => {
    if (wheelTimerRef.current) clearTimeout(wheelTimerRef.current);
    if (clickPulseTimerRef.current) clearTimeout(clickPulseTimerRef.current);
    if (resizeTimerRef.current) clearTimeout(resizeTimerRef.current);
  }, []);

  return {
    viewportElement,
    clickPulse,
    handleWheel,
    clickRaster,
    moveRasterPointer,
    finishRasterPointer,
    cancelRasterPointer,
    scroll,
  } as const;
}
