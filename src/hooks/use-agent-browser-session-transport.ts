"use client";

import {
  useCallback,
  useEffect,
  useRef,
  type Dispatch,
  type MutableRefObject,
  type SetStateAction,
} from "react";

interface BrowserSessionTarget {
  readonly ref: string;
}

export type AgentBrowserSessionPhase = "booting" | "ready" | "recovering" | "misconfigured";

interface BrowserSessionState<Target extends BrowserSessionTarget> {
  readonly url: string;
  readonly screenshot: string | null;
  readonly frameRevision?: number;
  readonly targets: readonly Target[];
  readonly targetsFrameTarget?: string | null;
  readonly error?: string;
}

export interface AgentBrowserSessionTransportOptions<
  Target extends BrowserSessionTarget,
  State extends BrowserSessionState<Target>,
> {
  readonly threadId: string;
  readonly workspaceKey: string;
  readonly setBrowser: Dispatch<SetStateAction<State | null>>;
  readonly setAddress: Dispatch<SetStateAction<string>>;
  readonly setSelectedTarget: Dispatch<SetStateAction<Target | null>>;
  readonly setBusy: Dispatch<SetStateAction<boolean>>;
  readonly setSessionError: Dispatch<SetStateAction<string | null>>;
  readonly setSessionPhase: Dispatch<SetStateAction<AgentBrowserSessionPhase>>;
  readonly initialStateReadyRef: MutableRefObject<boolean>;
  readonly stateRequestActiveRef: MutableRefObject<boolean>;
  readonly actionRequestActiveRef: MutableRefObject<boolean>;
  readonly stateRevisionRef: MutableRefObject<number>;
  readonly fastActionsPendingRef: MutableRefObject<number>;
  readonly actionReceiptsPendingRef: MutableRefObject<Set<string>>;
  readonly userControlActiveRef: MutableRefObject<boolean>;
  readonly stateRequestControllerRef: MutableRefObject<AbortController | null>;
  readonly addressDirtyRef: MutableRefObject<boolean>;
  readonly syncFrameRevision: (revision: number) => void;
  readonly frameTargetRef: MutableRefObject<string | null>;
}

function sessionEndpoint(threadId: string, workspaceKey: string, view?: "metadata") {
  const query = new URLSearchParams({ threadId, workspaceKey });
  if (view) query.set("view", view);
  return `/api/browser?${query}`;
}

export function isBrowserConfigurationError(message: string) {
  return /runtime secret|FUSION_BROWSER_MCP_URL|browser runtime URL|must contain/i.test(message);
}

/** Owns browser-session boot, metadata synchronization, and idle refresh scheduling. */
export function useAgentBrowserSessionTransport<
  Target extends BrowserSessionTarget,
  State extends BrowserSessionState<Target>,
>({
  threadId,
  workspaceKey,
  setBrowser,
  setAddress,
  setSelectedTarget,
  setBusy,
  setSessionError,
  setSessionPhase,
  initialStateReadyRef,
  stateRequestActiveRef,
  actionRequestActiveRef,
  stateRevisionRef,
  fastActionsPendingRef,
  actionReceiptsPendingRef,
  userControlActiveRef,
  stateRequestControllerRef,
  addressDirtyRef,
  syncFrameRevision,
  frameTargetRef,
}: AgentBrowserSessionTransportOptions<Target, State>) {
  const metadataRefreshTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const consecutiveStateFailuresRef = useRef(0);
  const configurationFailureRef = useRef(false);

  const transportIsBusy = useCallback(() => (
    stateRequestActiveRef.current
    || actionRequestActiveRef.current
    || fastActionsPendingRef.current > 0
    || actionReceiptsPendingRef.current.size > 0
  ), [actionReceiptsPendingRef, actionRequestActiveRef, fastActionsPendingRef, stateRequestActiveRef]);

  const loadState = useCallback(async (silent = false) => {
    if (transportIsBusy()) return;
    stateRequestActiveRef.current = true;
    const revision = stateRevisionRef.current;
    const controller = new AbortController();
    stateRequestControllerRef.current = controller;
    if (!silent) setBusy(true);
    try {
      const response = await fetch(sessionEndpoint(threadId, workspaceKey), { cache: "no-store", signal: controller.signal });
      const payload = await response.json() as State;
      if (!response.ok) throw new Error(payload.error ?? "The browser could not be loaded.");
      if (revision === stateRevisionRef.current && !actionRequestActiveRef.current) {
        setBrowser(payload);
        syncFrameRevision(payload.frameRevision ?? 0);
        initialStateReadyRef.current = true;
        if (!addressDirtyRef.current) setAddress(payload.url);
        setSessionError(null);
        setSessionPhase("ready");
        consecutiveStateFailuresRef.current = 0;
        configurationFailureRef.current = false;
      }
    } catch (nextError) {
      if (nextError instanceof DOMException && nextError.name === "AbortError") return;
      consecutiveStateFailuresRef.current += 1;
      const message = nextError instanceof Error ? nextError.message : "The browser could not be loaded.";
      configurationFailureRef.current = isBrowserConfigurationError(message);
      const consistentlyMisconfigured = configurationFailureRef.current
        && !initialStateReadyRef.current
        && consecutiveStateFailuresRef.current >= 3;
      setSessionPhase(consistentlyMisconfigured
        ? "misconfigured"
        : initialStateReadyRef.current ? "recovering" : "booting");
      // A rolling deploy or a single dropped broker request must not replace a
      // usable browser pane with a fatal banner. Boot keeps retrying in the
      // background and only exposes an actionable error after three
      // consecutive failures.
      if (consistentlyMisconfigured || (!configurationFailureRef.current && consecutiveStateFailuresRef.current >= 3)) {
        setSessionError(message);
      }
    } finally {
      if (stateRequestControllerRef.current === controller) stateRequestControllerRef.current = null;
      stateRequestActiveRef.current = false;
      if (!silent) setBusy(false);
    }
  }, [
    actionRequestActiveRef,
    addressDirtyRef,
    initialStateReadyRef,
    setAddress,
    setBrowser,
    setBusy,
    setSessionError,
    setSessionPhase,
    stateRequestActiveRef,
    stateRequestControllerRef,
    stateRevisionRef,
    syncFrameRevision,
    threadId,
    transportIsBusy,
    workspaceKey,
  ]);

  const loadMetadata = useCallback(async (silent = true) => {
    // Semantic controls are hidden and agent tools are paused for the entire
    // manual-control lease. Accessibility snapshots share the same CDP target
    // as raster and input traffic, so running one here adds periodic jank with
    // no consumer. The release-control action schedules a fresh snapshot when
    // the lease returns to shared mode.
    if (userControlActiveRef.current || !initialStateReadyRef.current || transportIsBusy()) return;
    stateRequestActiveRef.current = true;
    const revision = stateRevisionRef.current;
    const targetsFrameTarget = frameTargetRef.current;
    const controller = new AbortController();
    stateRequestControllerRef.current = controller;
    if (!silent) setBusy(true);
    try {
      const response = await fetch(sessionEndpoint(threadId, workspaceKey, "metadata"), { cache: "no-store", signal: controller.signal });
      const payload = await response.json() as Partial<State> & Pick<State, "url" | "targets"> & { error?: string };
      if (!response.ok) throw new Error(payload.error ?? "The browser could not be synchronized.");
      if (revision === stateRevisionRef.current && !actionRequestActiveRef.current && targetsFrameTarget === frameTargetRef.current) {
        setBrowser((current) => current
          ? { ...current, ...payload, targetsFrameTarget }
          : { ...payload, screenshot: null, targetsFrameTarget } as State);
        setSelectedTarget((current) => current && payload.targets.some((target) => target.ref === current.ref) ? current : null);
        if (!addressDirtyRef.current) setAddress(payload.url);
        setSessionError(null);
        setSessionPhase("ready");
        consecutiveStateFailuresRef.current = 0;
        configurationFailureRef.current = false;
      }
    } catch (nextError) {
      if (nextError instanceof DOMException && nextError.name === "AbortError") return;
      if (!silent) setSessionError(nextError instanceof Error ? nextError.message : "The browser could not be synchronized.");
    } finally {
      if (stateRequestControllerRef.current === controller) stateRequestControllerRef.current = null;
      stateRequestActiveRef.current = false;
      if (!silent) setBusy(false);
    }
  }, [
    actionRequestActiveRef,
    addressDirtyRef,
    frameTargetRef,
    initialStateReadyRef,
    setAddress,
    setBrowser,
    setBusy,
    setSessionError,
    setSessionPhase,
    setSelectedTarget,
    stateRequestActiveRef,
    stateRequestControllerRef,
    stateRevisionRef,
    threadId,
    transportIsBusy,
    userControlActiveRef,
    workspaceKey,
  ]);

  const scheduleMetadataRefresh = useCallback((delay = 520) => {
    if (metadataRefreshTimerRef.current) clearTimeout(metadataRefreshTimerRef.current);
    const refreshWhenIdle = () => {
      if (userControlActiveRef.current) {
        metadataRefreshTimerRef.current = null;
        return;
      }
      if (transportIsBusy()) {
        metadataRefreshTimerRef.current = setTimeout(refreshWhenIdle, 60);
        return;
      }
      metadataRefreshTimerRef.current = null;
      void loadMetadata();
    };
    metadataRefreshTimerRef.current = setTimeout(refreshWhenIdle, delay);
  }, [loadMetadata, transportIsBusy, userControlActiveRef]);

  const retrySession = useCallback(async () => {
    configurationFailureRef.current = false;
    consecutiveStateFailuresRef.current = 0;
    initialStateReadyRef.current = false;
    setSessionError(null);
    setSessionPhase("recovering");

    // A reconnect action and its admission response can overlap by a few
    // milliseconds with the explicit state retry. Wait for that bounded work
    // to settle instead of dropping the retry at transportIsBusy().
    for (let attempt = 0; attempt < 30 && transportIsBusy(); attempt += 1) {
      await new Promise((resolve) => window.setTimeout(resolve, 50));
    }
    await loadState(false);
  }, [initialStateReadyRef, loadState, setSessionError, setSessionPhase, transportIsBusy]);

  useEffect(() => {
    stateRequestControllerRef.current?.abort();
    stateRevisionRef.current += 1;
    initialStateReadyRef.current = false;
    consecutiveStateFailuresRef.current = 0;
    configurationFailureRef.current = false;
    setSessionPhase("booting");
    syncFrameRevision(0);
    let cancelled = false;
    let initial: number | null = null;
    let retryDelay = 400;
    const boot = async () => {
      await loadState();
      if (cancelled) return;
      if (initialStateReadyRef.current) {
        // Full state intentionally returns immediately so a cold Chromium
        // handshake cannot block the pane. Hydrate the real broker-owned URL,
        // tabs, and controls as a follow-up, though. Without this remount
        // refresh, temporarily hiding Browser behind a Chat/IDE-only preset
        // displayed about:blank until the 15-second idle poll even while the
        // durable browser session and raster were still healthy.
        scheduleMetadataRefresh(0);
      } else {
        const nextDelay = configurationFailureRef.current ? 2_000 : retryDelay;
        initial = window.setTimeout(boot, nextDelay);
        retryDelay = Math.min(retryDelay * 2, 5_000);
      }
    };
    initial = window.setTimeout(boot, 0);
    return () => {
      cancelled = true;
      if (initial) window.clearTimeout(initial);
    };
  }, [
    initialStateReadyRef,
    loadState,
    scheduleMetadataRefresh,
    setSessionPhase,
    stateRequestControllerRef,
    stateRevisionRef,
    syncFrameRevision,
  ]);

  useEffect(() => {
    // The semantic accessibility snapshot is much heavier than a revisioned
    // raster read and shares the same Chromium/CDP session. Direct actions
    // schedule their own metadata refresh, so idle polling only needs to catch
    // page-driven changes such as timers and redirects. A five-second poll
    // competed with scrolling and made untouched public sessions look busy.
    const timer = window.setInterval(() => {
      if (document.visibilityState === "visible" && !userControlActiveRef.current) void loadMetadata();
    }, 15_000);
    return () => window.clearInterval(timer);
  }, [loadMetadata, userControlActiveRef]);

  useEffect(() => () => {
    stateRequestControllerRef.current?.abort();
    if (metadataRefreshTimerRef.current) clearTimeout(metadataRefreshTimerRef.current);
  }, [stateRequestControllerRef]);

  return { loadMetadata, retrySession, scheduleMetadataRefresh } as const;
}
