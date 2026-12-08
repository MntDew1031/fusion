"use client";

import {
  ArrowLeft,
  ArrowRight,
  ChevronDown,
  Download,
  ExternalLink,
  Globe2,
  Hand,
  History,
  LoaderCircle,
  MousePointer2,
  PanelRightClose,
  PanelRightOpen,
  Plus,
  RefreshCw,
  Send,
  ShieldCheck,
  UserRound,
  X,
} from "lucide-react";
import { useRouter } from "next/navigation";
import { memo, type FormEvent, useCallback, useEffect, useRef, useState } from "react";
import { useAgentBrowserActionTransport } from "@/hooks/use-agent-browser-action-transport";
import { useAgentBrowserFrameTransport } from "@/hooks/use-agent-browser-frame-transport";
import { useAgentBrowserInputController } from "@/hooks/use-agent-browser-input-controller";
import { useAgentBrowserPerformanceDiagnostics } from "@/hooks/use-agent-browser-performance-diagnostics";
import {
  useAgentBrowserSessionTransport,
  type AgentBrowserSessionPhase,
} from "@/hooks/use-agent-browser-session-transport";

type BrowserTarget = { ref: string; label: string; x: number; y: number; width: number; height: number };
type BrowserTab = { index: number; active: boolean; title: string; url: string };
type BrowserControlLease = { mode: "shared" | "user"; expiresAt: string | null; remainingSeconds: number };
type BrowserState = { title: string; url: string; screenshot: string | null; frameRevision?: number; viewport?: { width: number; height: number }; targets: BrowserTarget[]; targetsFrameTarget?: string | null; tabs: readonly BrowserTab[]; control?: BrowserControlLease; updatedAt: string; error?: string };
type BrowserAuditEvent = {
  id: string;
  actor: "agent" | "user";
  action: string;
  label: string;
  status: "success" | "failure" | "blocked";
  location: string | null;
  durationMs: number;
  createdAt: string;
};
type BrowserAuditResponse = {
  events: BrowserAuditEvent[];
  limits: { retentionDays: number; maxEventsPerOwner: number };
  replayMode: "read-only";
  redaction: string;
  error?: string;
};

export type AgentBrowserProps = {
  threadId: string;
  workspaceKey: string;
  codeWorkspaceEnabled: boolean;
  onClose?: () => void;
  onToggleSplit?: () => void;
  popout?: boolean;
  splitView?: boolean;
};

function auditEndpoint(threadId: string, workspaceKey: string) {
  const query = new URLSearchParams({ threadId, workspaceKey });
  return `/api/browser/audit?${query}`;
}

function AgentBrowserComponent({ threadId, workspaceKey, codeWorkspaceEnabled, onClose, onToggleSplit, popout = false, splitView = false }: AgentBrowserProps) {
  const router = useRouter();
  const [browser, setBrowser] = useState<BrowserState | null>(null);
  const [address, setAddress] = useState("https://example.com");
  const [selectedTarget, setSelectedTarget] = useState<BrowserTarget | null>(null);
  const [text, setText] = useState("");
  const [busy, setBusy] = useState(false);
  const [sessionError, setSessionError] = useState<string | null>(null);
  const [sessionPhase, setSessionPhase] = useState<AgentBrowserSessionPhase>("booting");
  const [frameError, setFrameError] = useState<string | null>(null);
  const [actionError, setActionError] = useState<string | null>(null);
  const [restartNotice, setRestartNotice] = useState<{ threadId: string; workspaceKey: string; message: string } | null>(null);
  const [auditOpen, setAuditOpen] = useState(false);
  const [auditBusy, setAuditBusy] = useState(false);
  const [auditError, setAuditError] = useState<string | null>(null);
  const [auditEvents, setAuditEvents] = useState<BrowserAuditEvent[]>([]);
  const [auditPolicy, setAuditPolicy] = useState<BrowserAuditResponse["limits"] | null>(null);
  const [selectedAuditId, setSelectedAuditId] = useState<string | null>(null);
  const [interactionLatencyMs, setInteractionLatencyMs] = useState<number | null>(null);
  const stateRequestActive = useRef(false);
  const actionRequestActive = useRef(false);
  const stateRevision = useRef(0);
  const auditRequestActive = useRef(false);
  const stateRequestController = useRef<AbortController | null>(null);
  const initialStateReady = useRef(false);
  const userControlActive = useRef(false);
  const fastActionsPending = useRef(0);
  const actionReceiptsPending = useRef(new Set<string>());
  const disposed = useRef(false);
  const addressDirty = useRef(false);

  const {
    recordInputStarted,
    recordInputAcknowledged,
    recordFrameReady,
    recordFramePainted,
  } = useAgentBrowserPerformanceDiagnostics();

  const {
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
  } = useAgentBrowserFrameTransport({
    threadId,
    workspaceKey,
    setBrowser,
    setFrameError,
    enabled: sessionPhase !== "misconfigured",
    initialStateReady,
    stateRevision,
    actionRequestActive,
    actionReceiptsPending,
    userControlActive,
    onFrameReady: (startedAt, readyAt) => {
      recordFrameReady(startedAt, readyAt);
      // A fresh or explicitly unchanged raster proves the shared browser is
      // still connected. Clear an earlier gesture error here so a dropped
      // wheel admission cannot leave a healthy page behind persistent OFFLINE
      // chrome and a misleading manual-reconnect prompt.
      setActionError(null);
    },
    onFramePainted: recordFramePainted,
  });

  // Keep an already loaded page interactive when a single click or wheel
  // gesture is dropped. Session and frame failures still surface immediately;
  // action failures become blocking only when there is no usable raster.
  const error = sessionError ?? frameError ?? (!hasLiveFrame ? actionError : null);

  const { retrySession, scheduleMetadataRefresh } = useAgentBrowserSessionTransport({
    threadId,
    workspaceKey,
    setBrowser,
    setAddress,
    setSelectedTarget,
    setBusy,
    setSessionError,
    setSessionPhase,
    initialStateReadyRef: initialStateReady,
    stateRequestActiveRef: stateRequestActive,
    actionRequestActiveRef: actionRequestActive,
    stateRevisionRef: stateRevision,
    fastActionsPendingRef: fastActionsPending,
    actionReceiptsPendingRef: actionReceiptsPending,
    userControlActiveRef: userControlActive,
    stateRequestControllerRef: stateRequestController,
    addressDirtyRef: addressDirty,
    syncFrameRevision,
    frameTargetRef: frameTarget,
  });

  const loadAudit = useCallback(async (silent = false) => {
    if (auditRequestActive.current) return;
    auditRequestActive.current = true;
    if (!silent) setAuditBusy(true);
    try {
      const response = await fetch(auditEndpoint(threadId, workspaceKey), { cache: "no-store" });
      const payload = await response.json() as BrowserAuditResponse;
      if (!response.ok) throw new Error(payload.error ?? "Browser activity could not be loaded.");
      setAuditEvents(payload.events);
      setAuditPolicy(payload.limits);
      setSelectedAuditId((current) => current && payload.events.some((event) => event.id === current)
        ? current
        : payload.events[0]?.id ?? null);
      setAuditError(null);
    } catch (nextError) {
      setAuditError(nextError instanceof Error ? nextError.message : "Browser activity could not be loaded.");
    } finally {
      auditRequestActive.current = false;
      if (!silent) setAuditBusy(false);
    }
  }, [threadId, workspaceKey]);

  const { act, queueFastAction } = useAgentBrowserActionTransport({
    threadId,
    workspaceKey,
    setBrowser,
    setBusy,
    setActionError,
    setInteractionLatencyMs,
    stateRequestControllerRef: stateRequestController,
    stateRevisionRef: stateRevision,
    actionRequestActiveRef: actionRequestActive,
    fastActionsPendingRef: fastActionsPending,
    actionReceiptsPendingRef: actionReceiptsPending,
    userControlActiveRef: userControlActive,
    disposedRef: disposed,
    abortFrameRequest,
    markInteractionActive,
    scheduleFrameRefresh,
    scheduleMetadataRefresh,
    onActionSettled: () => {
      if (auditOpen) void loadAudit(true);
    },
    onInputStarted: recordInputStarted,
    onInputAcknowledged: recordInputAcknowledged,
  });

  const {
    viewportElement,
    clickPulse,
    handleWheel,
    clickRaster,
    moveRasterPointer,
    finishRasterPointer,
    cancelRasterPointer,
    scroll,
  } = useAgentBrowserInputController({
    browser,
    hasLiveFrame,
    frameTargetRef: frameTarget,
    setSelectedTarget,
    actionRequestActiveRef: actionRequestActive,
    markInteractionActive,
    applyOptimisticScroll,
    queueFastAction,
  });

  const reconnect = useCallback(async () => {
    setRestartNotice(null);
    setSessionError(null);
    setFrameError(null);
    setActionError(null);
    const result = await act({ action: "reconnect" });
    if (!result || !("ok" in result)) {
      if (result?.error) setFrameError(result.error);
      return;
    }
    if (result.notice) setRestartNotice({ threadId, workspaceKey, message: result.notice });
    await retrySession();
    scheduleFrameRefresh(0);
  }, [act, retrySession, scheduleFrameRefresh, threadId, workspaceKey]);

  useEffect(() => {
    if (!auditOpen) return;
    const timer = window.setInterval(() => {
      if (document.visibilityState === "visible") void loadAudit(true);
    }, 3_000);
    return () => window.clearInterval(timer);
  }, [auditOpen, loadAudit]);

  useEffect(() => {
    disposed.current = false;
    const pendingReceipts = actionReceiptsPending.current;
    return () => {
      disposed.current = true;
      pendingReceipts.clear();
    };
  }, []);

  useEffect(() => {
    userControlActive.current = browser?.control?.mode === "user";
  }, [browser?.control?.mode]);

  const navigate = (event: FormEvent) => {
    event.preventDefault();
    if (address.trim()) {
      addressDirty.current = false;
      void act({ action: "navigate", url: address.trim() });
    }
  };

  const submitText = (event: FormEvent) => {
    event.preventDefault();
    if (!selectedTarget || !text) return;
    void act({ action: "type", target: selectedTarget.ref, text, submit: true });
    setText("");
  };

  const openPopout = () => {
    const query = new URLSearchParams({ threadId, workspaceKey });
    window.open(`/browser?${query}`, `fusion-browser-${threadId}`, "popup,width=1280,height=860");
  };
  const toggleAudit = () => {
    if (!auditOpen) void loadAudit();
    setAuditOpen((current) => !current);
  };
  const closeBrowser = () => {
    if (onClose) {
      onClose();
      return;
    }
    if (!popout) return;
    if (window.opener) {
      window.close();
      return;
    }
    if (window.history.length > 1) router.back();
    else router.push("/");
  };
  const userHasControl = browser?.control?.mode === "user";
  const controlTime = browser?.control?.remainingSeconds ?? 0;
  const controlLabel = controlTime >= 60
    ? `${Math.floor(controlTime / 60)}:${String(controlTime % 60).padStart(2, "0")}`
    : `0:${String(controlTime).padStart(2, "0")}`;
  const browserStatus = error
    ? "OFFLINE"
    : hasLiveFrame
      ? interactionLatencyMs === null ? "READY" : `INPUT · ${interactionLatencyMs} MS`
      : "CONNECTING";
  const browserStatusLabel = browserStatus[0] + browserStatus.slice(1).toLowerCase();
  const selectedAudit = auditEvents.find((event) => event.id === selectedAuditId) ?? auditEvents[0] ?? null;
  const selectedAuditIndex = selectedAudit ? auditEvents.findIndex((event) => event.id === selectedAudit.id) : -1;

  return (
    <section className={`agent-browser ${popout ? "agent-browser-popout" : ""}`} aria-label="Shared agent browser">
      <header className="agent-browser-tabs">
        <div className="agent-browser-tab-list" role="tablist" aria-label="Browser tabs">
          {(browser?.tabs ?? []).map((tab) => (
            <div className={`agent-browser-tab ${tab.active ? "active" : ""}`} key={tab.index}>
              <button type="button" role="tab" aria-selected={tab.active} onClick={() => void act({ action: "tab", tabAction: "select", index: tab.index })}>
                <Globe2 size={12} /><span>{tab.title}</span>
              </button>
              {/* Closing the last tab would leave the session with no page to
                  render, so the control is withheld rather than failing. */}
              {(browser?.tabs.length ?? 0) > 1 && (
                <button
                  type="button"
                  className="agent-browser-tab-close"
                  title={`Close ${tab.title}`}
                  aria-label={`Close tab ${tab.title}`}
                  onClick={(event) => {
                    event.stopPropagation();
                    void act({ action: "tab", tabAction: "close", index: tab.index });
                  }}
                >
                  <X size={12} />
                </button>
              )}
            </div>
          ))}
        </div>
        <button type="button" className="agent-browser-new-tab" onClick={() => void act({ action: "tab", tabAction: "new" })} title="New tab" aria-label="New browser tab"><Plus size={14} /></button>
        <div className="agent-browser-window-actions">
          <button
            type="button"
            className={`agent-browser-handoff ${userHasControl ? "active" : ""}`}
            onClick={() => void act({ action: userHasControl ? "release-control" : "claim-control", durationMinutes: 10 })}
            disabled={busy}
            title={userHasControl ? "Return browser control to the agent" : "Pause agent browser tools and take control for 10 minutes"}
            aria-label={userHasControl ? "Return browser control to agent" : "Take browser control"}
          >
            <Hand size={13} />
            <span>{userHasControl ? `Your control · ${controlLabel}` : "Take control"}</span>
          </button>
          {!popout && <button type="button" onClick={openPopout} title="Open browser in a separate window" aria-label="Pop out browser"><ExternalLink size={14} /></button>}
          {!popout && onToggleSplit && (
            <button
              type="button"
              className={splitView ? "active" : ""}
              onClick={onToggleSplit}
              title={splitView ? "Use the full workspace for the browser" : "Show chat beside the browser"}
              aria-label={splitView ? "Use full-width browser" : "Show chat beside browser"}
              aria-pressed={splitView}
            >{splitView ? <PanelRightClose size={14} /> : <PanelRightOpen size={14} />}</button>
          )}
          <button
            type="button"
            className={auditOpen ? "active" : ""}
            onClick={toggleAudit}
            title="Review browser activity"
            aria-label={auditOpen ? "Close browser activity replay" : "Open browser activity replay"}
            aria-expanded={auditOpen}
          ><History size={14} /></button>
          {(onClose || popout) && <button type="button" onClick={closeBrowser} title="Close browser" aria-label="Close browser"><X size={14} /></button>}
        </div>
      </header>

      <div className="agent-browser-nav">
        <button type="button" onClick={() => void act({ action: "back" })} title="Back" aria-label="Go back"><ArrowLeft size={15} /></button>
        <button type="button" onClick={() => void act({ action: "forward" })} title="Forward" aria-label="Go forward"><ArrowRight size={15} /></button>
        <button type="button" onClick={() => void act({ action: "reload" })} title="Reload" aria-label="Reload page"><RefreshCw className={busy ? "spin" : ""} size={14} /></button>
        <form onSubmit={navigate}>
          <input value={address} onChange={(event) => { addressDirty.current = true; setAddress(event.target.value); }} onBlur={() => { if (address === browser?.url) addressDirty.current = false; }} aria-label="Browser address" placeholder="Search or enter address" autoCapitalize="none" autoCorrect="off" spellCheck={false} />
          <button type="submit" disabled={busy || !address.trim()} aria-label="Go to browser address">Go</button>
        </form>
        <span
          className={`agent-browser-live ${error || (interactionLatencyMs ?? 0) > 900 ? "degraded" : ""}`}
          title={`${browserStatusLabel}${interactionLatencyMs === null ? "" : ` · last input ${interactionLatencyMs} ms`}${frameLatencyMs === null ? "" : ` · last frame ${frameLatencyMs} ms`}`}
        ><i aria-hidden="true" /> {codeWorkspaceEnabled ? browserStatusLabel : error ? "Offline" : hasLiveFrame ? "Ready" : "Connecting"}</span>
        {codeWorkspaceEnabled && <details className="agent-browser-downloads">
          <summary aria-label="Browser downloads" title="Browser downloads"><Download size={16} aria-hidden="true" /></summary>
          <div className="agent-browser-downloads-popover">
            <strong>Downloads</strong>
            <p>Downloads aren’t available in the web browser.</p>
          </div>
        </details>}
      </div>

      {error && hasLiveFrame && <div className="agent-browser-error" role="alert"><span>{error}</span><button type="button" onClick={() => void reconnect()}>Reconnect</button></div>}
      {restartNotice?.threadId === threadId && restartNotice.workspaceKey === workspaceKey && (
        <div className="agent-browser-control-state" role="status">{restartNotice.message}</div>
      )}
      {userHasControl && !error && (
        <div className="agent-browser-control-state" role="status">
          <Hand size={13} />
          <span><strong>You have control.</strong> Agent browser tools are paused until you return it or the timer expires.</span>
          <button type="button" onClick={() => void act({ action: "release-control" })} disabled={busy}>Return now</button>
        </div>
      )}

      {auditOpen && (
        <aside className="agent-browser-audit" aria-label="Browser activity replay">
          <header>
            <div><strong>Activity replay</strong><span>Read-only · no actions run</span></div>
            <button type="button" onClick={() => setAuditOpen(false)} aria-label="Close browser activity replay"><X size={14} /></button>
          </header>
          <div className="agent-browser-audit-policy"><ShieldCheck size={13} /><span>Inputs and URL queries are redacted. Retained {auditPolicy?.retentionDays ?? 30} days.</span></div>
          {auditError ? (
            <div className="agent-browser-audit-empty" role="alert"><span>{auditError}</span><button type="button" onClick={() => void loadAudit()}>Retry</button></div>
          ) : auditBusy && auditEvents.length === 0 ? (
            <div className="agent-browser-audit-empty" role="status"><LoaderCircle className="spin" size={18} /><span>Loading activity…</span></div>
          ) : auditEvents.length === 0 ? (
            <div className="agent-browser-audit-empty"><History size={18} /><strong>No browser activity yet</strong><span>Navigation and agent actions will appear here.</span></div>
          ) : (
            <>
              {selectedAudit && (
                <section className="agent-browser-audit-step" aria-live="polite">
                  <div><span>STEP {auditEvents.length - selectedAuditIndex} OF {auditEvents.length}</span><time dateTime={selectedAudit.createdAt}>{new Date(selectedAudit.createdAt).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", second: "2-digit" })}</time></div>
                  <strong>{selectedAudit.label}</strong>
                  <p>{selectedAudit.location ?? "Page details redacted"}</p>
                  <footer>
                    <span className={`status-${selectedAudit.status}`}>{selectedAudit.status}</span>
                    <span>{selectedAudit.actor === "agent" ? "Agent" : "You"} · {selectedAudit.durationMs} ms</span>
                    <div>
                      <button type="button" disabled={selectedAuditIndex >= auditEvents.length - 1} onClick={() => setSelectedAuditId(auditEvents[selectedAuditIndex + 1]?.id ?? selectedAudit.id)} aria-label="Replay previous browser step"><ArrowLeft size={13} /></button>
                      <button type="button" disabled={selectedAuditIndex <= 0} onClick={() => setSelectedAuditId(auditEvents[selectedAuditIndex - 1]?.id ?? selectedAudit.id)} aria-label="Replay next browser step"><ArrowRight size={13} /></button>
                    </div>
                  </footer>
                </section>
              )}
              <ol className="agent-browser-audit-list">
                {auditEvents.map((event) => (
                  <li key={event.id}>
                    <button type="button" className={event.id === selectedAudit?.id ? "selected" : ""} onClick={() => setSelectedAuditId(event.id)}>
                      {event.actor === "agent" ? <Globe2 size={12} /> : <UserRound size={12} />}
                      <span><strong>{event.label}</strong><small>{new Date(event.createdAt).toLocaleTimeString([], { hour: "2-digit", minute: "2-digit" })} · {event.status}</small></span>
                    </button>
                  </li>
                ))}
              </ol>
            </>
          )}
        </aside>
      )}

      <div ref={viewportElement} className="agent-browser-viewport" onWheel={handleWheel} tabIndex={0} aria-label={`Interactive page: ${browser?.title ?? "loading"}`}>
        {frameSrc && browser ? (
          <div
            ref={frameElement}
            className="agent-browser-frame"
            onPointerDown={clickRaster}
            onPointerMove={moveRasterPointer}
            onPointerUp={finishRasterPointer}
            onPointerCancel={cancelRasterPointer}
          >
            {/* The browser image is a live raster of the isolated Chromium viewport. */}
            {/* eslint-disable-next-line @next/next/no-img-element -- this is a volatile authenticated browser raster, not a cacheable app asset */}
            <img ref={frameImageElement} src={frameSrc} alt={`Live browser view of ${browser.title}`} draggable={false} />
            {!userHasControl && (browser.targets.length <= 96
              ? browser.targets
              : selectedTarget ? [selectedTarget] : []).map((target) => (
              <button
                type="button"
                className={selectedTarget?.ref === target.ref ? "selected" : ""}
                key={`${target.ref}:${target.x}:${target.y}`}
                style={{ left: `${target.x / (browser.viewport?.width ?? 1_280) * 100}%`, top: `${target.y / (browser.viewport?.height ?? 720) * 100}%`, width: `${target.width / (browser.viewport?.width ?? 1_280) * 100}%`, height: `${target.height / (browser.viewport?.height ?? 720) * 100}%` }}
                aria-label={`Interact with ${target.label}`}
                title={target.label}
                onClick={(event) => {
                  setSelectedTarget(target);
                  // Keyboard activation has no useful viewport coordinates,
                  // so send the target's visual center. Pointer activation
                  // bubbles to the frame and preserves the exact click pixel.
                  if (event.detail === 0) {
                    event.stopPropagation();
                    const targetAtSnapshot = browser.targetsFrameTarget ?? null;
                    if (targetAtSnapshot !== frameTarget.current) {
                      scheduleMetadataRefresh(0);
                      return;
                    }
                    queueFastAction({
                      action: "click-point",
                      x: Math.round(target.x + target.width / 2),
                      y: Math.round(target.y + target.height / 2),
                      frameTarget: targetAtSnapshot ?? undefined,
                    });
                  }
                }}
              />
            ))}
            {clickPulse && (
              <span
                className="agent-browser-click-pulse"
                style={{ left: `${clickPulse.x / (browser.viewport?.width ?? 1_280) * 100}%`, top: `${clickPulse.y / (browser.viewport?.height ?? 720) * 100}%` }}
                aria-hidden="true"
              />
            )}
          </div>
        ) : error ? (
          <div className="agent-browser-loading agent-browser-unavailable" role="alert">
            <Globe2 size={22} />
            <strong>Browser connection unavailable</strong>
            <span>{error}</span>
            <button type="button" onClick={() => void reconnect()} disabled={busy}>Reconnect</button>
          </div>
        ) : (
          <div className="agent-browser-loading" role="status"><LoaderCircle className="spin" size={22} /><strong>Starting browser…</strong></div>
        )}
      </div>

      <footer className="agent-browser-controlbar">
        <div className="agent-browser-scroll-controls" aria-label="Page scrolling controls">
          <button type="button" onClick={() => scroll(-560)} aria-label="Scroll page up"><ChevronDown className="flip-y" size={14} /></button>
          <button type="button" onClick={() => scroll(560)} aria-label="Scroll page down"><ChevronDown size={14} /></button>
        </div>
        <form onSubmit={submitText}>
          <MousePointer2 size={13} />
          <input value={text} onChange={(event) => setText(event.target.value)} disabled={!selectedTarget} placeholder={selectedTarget ? `Type into ${selectedTarget.label}` : "Select a field on the page to type"} aria-label="Text to enter in the selected browser control" />
          <button type="submit" disabled={!selectedTarget || !text} aria-label="Type and submit"><Send size={13} /></button>
        </form>
        {codeWorkspaceEnabled && <span className="agent-browser-status">{selectedTarget ? selectedTarget.label : userHasControl ? "Agent paused" : `${browser?.targets.length ?? 0} live controls`}</span>}
      </footer>
    </section>
  );
}

export const AgentBrowser = memo(AgentBrowserComponent);
AgentBrowser.displayName = "AgentBrowser";
