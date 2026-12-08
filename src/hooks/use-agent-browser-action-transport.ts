"use client";

import {
  useCallback,
  useRef,
  type Dispatch,
  type MutableRefObject,
  type SetStateAction,
} from "react";
import { useStableEvent } from "@/hooks/use-stable-event";

export type BrowserActionStatus = "queued" | "running" | "succeeded" | "failed";

export interface BrowserActionReceipt {
  readonly id: string;
  readonly kind: "click-point" | "scroll" | "resize";
  readonly status: BrowserActionStatus;
  readonly queuedAt: string;
  readonly startedAt: string | null;
  readonly completedAt: string | null;
  readonly queueDepth: number;
  readonly coalescedCount: number;
  readonly error: string | null;
}

interface BrowserControlLease {
  readonly mode: "shared" | "user";
  readonly expiresAt: string | null;
  readonly remainingSeconds: number;
}

interface BrowserActionTab {
  readonly index: number;
  readonly active: boolean;
  readonly title: string;
  readonly url: string;
}

interface BrowserActionState {
  readonly control?: BrowserControlLease;
  readonly updatedAt: string;
  readonly tabs?: readonly BrowserActionTab[];
}

interface BrowserActionAck {
  readonly ok: true;
  readonly deferred: true;
  readonly control?: BrowserControlLease;
  readonly updatedAt: string;
  readonly actionId?: string;
  readonly actionStatus?: BrowserActionStatus;
  readonly queueDepth?: number;
  readonly coalescedCount?: number;
  readonly tabs?: readonly BrowserActionTab[];
  readonly error?: string;
  readonly notice?: string;
}

interface QueuedFastActionInput {
  readonly id: number;
  readonly startedAt: number;
}

interface QueuedFastAction {
  action: Record<string, unknown>;
  inputs: QueuedFastActionInput[];
}

function mergeFastAction(previous: QueuedFastAction, next: QueuedFastAction): boolean {
  if (previous.action.action === "scroll" && next.action.action === "scroll"
    && previous.action.frameTarget === next.action.frameTarget) {
    previous.action = {
      ...next.action,
      deltaX: Math.max(-4_000, Math.min(4_000, Number(previous.action.deltaX ?? 0) + Number(next.action.deltaX ?? 0))),
      deltaY: Math.max(-4_000, Math.min(4_000, Number(previous.action.deltaY ?? 0) + Number(next.action.deltaY ?? 0))),
    };
    previous.inputs.push(...next.inputs);
    return true;
  }
  if (previous.action.action === "resize" && next.action.action === "resize") {
    previous.action = next.action;
    previous.inputs.push(...next.inputs);
    return true;
  }
  return false;
}

export interface AgentBrowserActionTransportOptions<State extends BrowserActionState> {
  readonly threadId: string;
  readonly workspaceKey: string;
  readonly setBrowser: Dispatch<SetStateAction<State | null>>;
  readonly setBusy: Dispatch<SetStateAction<boolean>>;
  readonly setActionError: Dispatch<SetStateAction<string | null>>;
  readonly setInteractionLatencyMs: Dispatch<SetStateAction<number | null>>;
  readonly stateRequestControllerRef: MutableRefObject<AbortController | null>;
  readonly stateRevisionRef: MutableRefObject<number>;
  readonly actionRequestActiveRef: MutableRefObject<boolean>;
  readonly fastActionsPendingRef: MutableRefObject<number>;
  readonly actionReceiptsPendingRef: MutableRefObject<Set<string>>;
  readonly userControlActiveRef: MutableRefObject<boolean>;
  readonly disposedRef: MutableRefObject<boolean>;
  readonly abortFrameRequest: () => void;
  readonly markInteractionActive: (durationMs?: number) => void;
  readonly scheduleFrameRefresh: (delay?: number) => void;
  readonly scheduleMetadataRefresh: (delay?: number) => void;
  readonly onActionSettled?: () => void;
  readonly onInputStarted?: (kind: string, startedAt: number) => number;
  readonly onInputAcknowledged?: (id: number, acknowledgedAt: number) => void;
}

function receiptEndpoint(threadId: string, workspaceKey: string, actionId: string, waitMs = 5_000) {
  const query = new URLSearchParams({ threadId, workspaceKey, view: "receipt", actionId, waitMs: String(waitMs) });
  return `/api/browser?${query}`;
}

/** Owns ordered browser action admission, receipt waiting, and refresh wakeups. */
export function useAgentBrowserActionTransport<State extends BrowserActionState>({
  threadId,
  workspaceKey,
  setBrowser,
  setBusy,
  setActionError,
  setInteractionLatencyMs,
  stateRequestControllerRef,
  stateRevisionRef,
  actionRequestActiveRef,
  fastActionsPendingRef,
  actionReceiptsPendingRef,
  userControlActiveRef,
  disposedRef,
  abortFrameRequest,
  markInteractionActive,
  scheduleFrameRefresh,
  scheduleMetadataRefresh,
  onActionSettled = () => undefined,
  onInputStarted = () => 0,
  onInputAcknowledged = () => undefined,
}: AgentBrowserActionTransportOptions<State>) {
  const fastActionQueue = useRef<QueuedFastAction[]>([]);
  const fastActionDrainActiveRef = useRef(false);
  const notifyActionSettled = useStableEvent(onActionSettled);
  const notifyInputStarted = useStableEvent(onInputStarted);
  const notifyInputAcknowledged = useStableEvent(onInputAcknowledged);

  const waitForActionReceipt = useCallback(async (actionId: string, refreshSemanticState: boolean) => {
    if (actionReceiptsPendingRef.current.has(actionId)) return;
    actionReceiptsPendingRef.current.add(actionId);
    try {
      for (let attempt = 0; attempt < 3; attempt += 1) {
        const response = await fetch(receiptEndpoint(threadId, workspaceKey, actionId), { cache: "no-store" });
        const payload = await response.json().catch(() => null) as { receipt?: BrowserActionReceipt; error?: string } | null;
        if (response.status === 404) {
          // Admission already succeeded. During an upstream transport swap the
          // durable broker can lose only the completion lookup while Chromium
          // still applies the gesture. Retry briefly, then recover through the
          // next metadata/frame read instead of replacing a usable page with a
          // misleading reconnect banner.
          if (attempt < 2 && !disposedRef.current) {
            await new Promise((resolve) => setTimeout(resolve, 120 * (attempt + 1)));
            continue;
          }
          return;
        }
        if (!response.ok) throw new Error(payload?.error ?? "The browser action receipt could not be loaded.");
        if (payload?.receipt?.status === "succeeded") return;
        if (payload?.receipt?.status === "failed") {
          throw new Error(payload.receipt.error ?? "The browser action failed before the page could update.");
        }
        if (!disposedRef.current) throw new Error("The browser action timed out before the page updated.");
        return;
      }
    } finally {
      actionReceiptsPendingRef.current.delete(actionId);
      if (!disposedRef.current && actionReceiptsPendingRef.current.size === 0 && fastActionsPendingRef.current === 0) {
        scheduleFrameRefresh(16);
        // The accessibility snapshot behind metadata refresh is intentionally
        // much heavier than a raster read. Running it after every wheel or
        // viewport-resize receipt blocks the frame lane and makes continuous
        // scrolling look like the browser disconnected. Pointer clicks may
        // change the live control map, so only those gestures need an eager
        // semantic refresh.
        if (refreshSemanticState && !userControlActiveRef.current) scheduleMetadataRefresh(180);
        notifyActionSettled();
      }
    }
  }, [
    actionReceiptsPendingRef,
    disposedRef,
    fastActionsPendingRef,
    notifyActionSettled,
    scheduleFrameRefresh,
    scheduleMetadataRefresh,
    threadId,
    userControlActiveRef,
    workspaceKey,
  ]);

  const act = useCallback(async (action: Record<string, unknown>) => {
    if (actionRequestActiveRef.current) return;
    if (action.action === "reconnect") setActionError(null);
    stateRequestControllerRef.current?.abort();
    abortFrameRequest();
    actionRequestActiveRef.current = true;
    stateRevisionRef.current += 1;
    markInteractionActive();
    setBusy(true);
    const startedAt = performance.now();
    const inputId = notifyInputStarted(String(action.action ?? "action"), startedAt);
    try {
      const response = await fetch("/api/browser", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ threadId, workspaceKey, ...action, deferState: true }),
      });
      const payload = await response.json() as BrowserActionAck;
      notifyInputAcknowledged(inputId, performance.now());
      if (!response.ok) throw new Error(payload.error ?? "The browser action failed.");
      setBrowser((current) => current ? ({
        ...current,
        control: payload.control ?? current.control,
        updatedAt: payload.updatedAt,
        ...(payload.tabs ? { tabs: payload.tabs } : {}),
      } as State) : current);
      setInteractionLatencyMs(Math.max(0, Math.round(performance.now() - startedAt)));
      setActionError(null);
      scheduleFrameRefresh(24);
      scheduleMetadataRefresh();
      notifyActionSettled();
      return payload;
    } catch (nextError) {
      const error = nextError instanceof Error ? nextError.message : "The browser action failed.";
      setActionError(error);
      return { error };
    } finally {
      actionRequestActiveRef.current = false;
      setBusy(false);
    }
  }, [
    abortFrameRequest,
    actionRequestActiveRef,
    markInteractionActive,
    notifyActionSettled,
    notifyInputAcknowledged,
    notifyInputStarted,
    scheduleFrameRefresh,
    scheduleMetadataRefresh,
    setBrowser,
    setBusy,
    setActionError,
    setInteractionLatencyMs,
    stateRequestControllerRef,
    stateRevisionRef,
    threadId,
    workspaceKey,
  ]);

  const drainFastActions = useStableEvent(async () => {
    if (fastActionDrainActiveRef.current) return;
    fastActionDrainActiveRef.current = true;
    try {
      while (!disposedRef.current && fastActionQueue.current.length > 0) {
        const queued = fastActionQueue.current.shift();
        if (!queued) break;
        fastActionsPendingRef.current += 1;
        try {
          const response = await fetch("/api/browser", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ threadId, workspaceKey, ...queued.action, deferState: true }),
          });
          const payload = await response.json() as BrowserActionAck;
          const acknowledgedAt = performance.now();
          for (const input of queued.inputs) notifyInputAcknowledged(input.id, acknowledgedAt);
          if (!response.ok) throw new Error(payload.error ?? "The browser gesture failed.");
          setBrowser((current) => current ? {
            ...current,
            control: payload.control ?? current.control,
            updatedAt: payload.updatedAt,
          } : current);
          const latestInput = queued.inputs.at(-1);
          if (latestInput) setInteractionLatencyMs(Math.max(0, Math.round(acknowledgedAt - latestInput.startedAt)));
          setActionError(null);
          scheduleFrameRefresh(16);
          if (payload.actionId) {
            void waitForActionReceipt(payload.actionId, queued.action.action === "click-point").catch((nextError) => {
              if (!disposedRef.current) setActionError(nextError instanceof Error ? nextError.message : "The browser gesture failed.");
            });
          }
        } catch (nextError) {
          setActionError(nextError instanceof Error ? nextError.message : "The browser gesture failed.");
        } finally {
          fastActionsPendingRef.current = Math.max(0, fastActionsPendingRef.current - 1);
          scheduleFrameRefresh(16);
        }
      }
    } finally {
      fastActionDrainActiveRef.current = false;
      if (!disposedRef.current && fastActionQueue.current.length > 0) {
        void drainFastActions();
        return;
      }
      if (fastActionsPendingRef.current === 0 && actionReceiptsPendingRef.current.size === 0) {
        notifyActionSettled();
      }
    }
  });

  const queueFastAction = useCallback((action: Record<string, unknown>) => {
    stateRequestControllerRef.current?.abort();
    // Intermediate scroll rasters are useful feedback, not stale state. Keep
    // the revision stable so a continuous wheel gesture can paint while the
    // broker consumes coalesced deltas. Clicks and resizes still invalidate an
    // in-flight pre-action frame because their visual mapping may have changed.
    if (action.action !== "scroll") stateRevisionRef.current += 1;
    markInteractionActive();
    const inputStartedAt = performance.now();
    const inputId = notifyInputStarted(String(action.action ?? "gesture"), inputStartedAt);
    const queued: QueuedFastAction = { action, inputs: [{ id: inputId, startedAt: inputStartedAt }] };
    const tail = fastActionQueue.current.at(-1);
    if (!tail || !mergeFastAction(tail, queued)) fastActionQueue.current.push(queued);
    void drainFastActions();
  }, [
    drainFastActions,
    markInteractionActive,
    notifyInputStarted,
    stateRequestControllerRef,
    stateRevisionRef,
  ]);

  return { act, queueFastAction } as const;
}
