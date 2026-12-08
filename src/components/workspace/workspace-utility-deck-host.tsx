"use client";

import {
  forwardRef,
  memo,
  useCallback,
  useEffect,
  useImperativeHandle,
  useState,
  type ComponentProps,
} from "react";
import { Download, Orbit, X } from "lucide-react";
import { LivePreview, WorkspaceVault } from "@/components/vibe-tools";

type WorkspaceVaultDeckProps = Omit<ComponentProps<typeof WorkspaceVault>, "open" | "onClose">;
type LivePreviewDeckProps = Omit<ComponentProps<typeof LivePreview>, "open" | "onClose">;

export interface RunLedgerEntry {
  readonly id: string;
  readonly indexLabel: string;
  readonly name: string;
  readonly stateLabel: string;
  readonly tone: "active" | "complete" | "waiting";
}

export interface RunLedgerDeckProps {
  readonly threadLabel: string;
  readonly agentMode: string;
  readonly messageCount: number;
  readonly toolCount: number;
  readonly completedCount: number;
  readonly pendingCount: number;
  readonly entries: RunLedgerEntry[];
  readonly modelName: string;
  readonly modelReady: boolean;
  readonly onExport: () => void;
}

export interface WorkspaceUtilityDeckHostHandle {
  readonly openWorkspaceVault: () => void;
  readonly closeWorkspaceVault: () => void;
  readonly openLivePreview: () => void;
  readonly closeLivePreview: () => void;
  readonly openRunLedger: () => void;
  readonly closeAll: () => void;
}

export interface WorkspaceUtilityDeckHostProps {
  readonly workspaceVault: WorkspaceVaultDeckProps;
  readonly livePreview: LivePreviewDeckProps;
  readonly runLedger: RunLedgerDeckProps;
}

type UtilityDeck = "workspace-vault" | "live-preview" | "run-ledger";

/**
 * Owns infrequent utility-surface visibility and refresh scheduling outside the
 * workbench coordinator. Opening or closing one of these decks therefore does
 * not update Monaco, browser, or transcript state.
 */
export const WorkspaceUtilityDeckHost = memo(forwardRef<WorkspaceUtilityDeckHostHandle, WorkspaceUtilityDeckHostProps>(function WorkspaceUtilityDeckHost({
  workspaceVault,
  livePreview,
  runLedger,
}, ref) {
  const [activeDeck, setActiveDeck] = useState<UtilityDeck | null>(null);

  const openWorkspaceVault = useCallback(() => setActiveDeck("workspace-vault"), []);
  const closeWorkspaceVault = useCallback(() => setActiveDeck((current) => current === "workspace-vault" ? null : current), []);
  const openLivePreview = useCallback(() => setActiveDeck("live-preview"), []);
  const closeLivePreview = useCallback(() => setActiveDeck((current) => current === "live-preview" ? null : current), []);
  const openRunLedger = useCallback(() => setActiveDeck("run-ledger"), []);
  const closeAll = useCallback(() => setActiveDeck(null), []);

  useImperativeHandle(ref, () => ({
    openWorkspaceVault,
    closeWorkspaceVault,
    openLivePreview,
    closeLivePreview,
    openRunLedger,
    closeAll,
  }), [closeAll, closeLivePreview, closeWorkspaceVault, openLivePreview, openRunLedger, openWorkspaceVault]);

  useEffect(() => {
    if (activeDeck !== "live-preview" || !livePreview.serverWorkspace) return;
    const initial = window.setTimeout(livePreview.onRefreshPreviews, 0);
    const timer = window.setInterval(livePreview.onRefreshPreviews, 2_000);
    return () => {
      window.clearTimeout(initial);
      window.clearInterval(timer);
    };
  }, [activeDeck, livePreview.onRefreshPreviews, livePreview.serverWorkspace]);

  if (activeDeck === "workspace-vault") {
    return <WorkspaceVault open onClose={closeWorkspaceVault} {...workspaceVault} />;
  }

  if (activeDeck === "live-preview") {
    return <LivePreview open onClose={closeLivePreview} {...livePreview} />;
  }

  if (activeDeck === "run-ledger") {
    return (
      <div className="settings-backdrop ledger-backdrop" onMouseDown={closeAll}>
        <section className="run-ledger" role="dialog" aria-modal="true" aria-labelledby="run-ledger-title" onMouseDown={(event) => event.stopPropagation()}>
          <header>
            <div><span className="settings-kicker">Execution telemetry</span><h2 id="run-ledger-title">Run Ledger</h2><p>Thread {runLedger.threadLabel} · {runLedger.agentMode} mode</p></div>
            <button onClick={closeAll} aria-label="Close Run Ledger"><X size={17} /></button>
          </header>
          <div className="ledger-totals">
            <article><strong>{runLedger.messageCount}</strong><span>messages</span></article>
            <article><strong>{runLedger.toolCount}</strong><span>tool calls</span></article>
            <article><strong>{runLedger.completedCount}</strong><span>completed</span></article>
            <article className={runLedger.pendingCount ? "alert" : ""}><strong>{runLedger.pendingCount}</strong><span>waiting</span></article>
          </div>
          <div className="ledger-stream">
            {runLedger.entries.map((entry) => <div key={entry.id}><span>{entry.indexLabel}</span><i className={entry.tone} /><strong>{entry.name}</strong><em>{entry.stateLabel}</em></div>)}
            {runLedger.entries.length === 0 && <div className="ledger-empty"><Orbit size={28} /><strong>No tool trajectory yet</strong><span>Tool calls and approval gates will appear here as the session runs.</span></div>}
          </div>
          <footer><span><i className={runLedger.modelReady ? "live" : ""} /> {runLedger.modelName}</span><button onClick={runLedger.onExport}><Download size={13} /> Export trace</button></footer>
        </section>
      </div>
    );
  }

  return null;
}));

WorkspaceUtilityDeckHost.displayName = "WorkspaceUtilityDeckHost";
