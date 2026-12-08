"use client";

import {
  AlignLeft,
  FileDiff,
  FilePenLine,
  LoaderCircle,
  PanelRight,
  RefreshCw,
  ShieldCheck,
  TriangleAlert,
  X,
} from "lucide-react";
import {
  forwardRef,
  useCallback,
  useEffect,
  useImperativeHandle,
  useMemo,
  useState,
} from "react";
import type { WorkspaceCheckpoint } from "@/components/vibe-tools";
import { ReviewDiffCode } from "@/components/workspace/review-diff-code";
import type { FileChange } from "@/lib/editor-types";
import { buildReviewPatch } from "@/lib/review-patch";

export interface WorkspaceConflictSnapshot {
  path: string;
  exists: boolean;
  language: string;
  currentContent: string;
}

export interface PendingAssistantCodeApply {
  change: FileChange;
  beforeContent: string;
  baseVersion: number;
  executionId: string;
  sourceMessageId: string;
  sourcePartIndex: number;
}

export interface PendingReviewConflict {
  changes: FileChange[];
  conflicts: WorkspaceConflictSnapshot[];
  message: string;
  checkpoint?: WorkspaceCheckpoint;
  assistantReceipt?: PendingAssistantCodeApply;
}

export interface CodeReviewActionResult {
  close: boolean;
  error?: string;
}

type CodeReviewSurface =
  | { kind: "assistant"; proposal: PendingAssistantCodeApply }
  | { kind: "conflict"; conflict: PendingReviewConflict };

export interface WorkspaceCodeReviewDialogHostHandle {
  openAssistant(proposal: PendingAssistantCodeApply): void;
  openConflict(conflict: PendingReviewConflict): void;
  close(): void;
}

interface WorkspaceCodeReviewDialogHostProps {
  onRejectAssistant(proposal: PendingAssistantCodeApply): Promise<string | null>;
  onApplyAssistant(proposal: PendingAssistantCodeApply): Promise<CodeReviewActionResult>;
  onApplyConflict(conflict: PendingReviewConflict): Promise<CodeReviewActionResult>;
}

export const WorkspaceCodeReviewDialogHost = forwardRef<
  WorkspaceCodeReviewDialogHostHandle,
  WorkspaceCodeReviewDialogHostProps
>(function WorkspaceCodeReviewDialogHost({ onRejectAssistant, onApplyAssistant, onApplyConflict }, ref) {
  const [surface, setSurface] = useState<CodeReviewSurface | null>(null);
  const [viewMode, setViewMode] = useState<"inline" | "split">("inline");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const openAssistant = useCallback((proposal: PendingAssistantCodeApply) => {
    setSurface({ kind: "assistant", proposal });
    setViewMode("inline");
    setBusy(false);
    setError(null);
  }, []);
  const openConflict = useCallback((conflict: PendingReviewConflict) => {
    setSurface({ kind: "conflict", conflict });
    setViewMode("inline");
    setBusy(false);
    setError(null);
  }, []);

  const rejectOrClose = useCallback(async () => {
    if (!surface || busy) return;
    if (surface.kind === "conflict") {
      setSurface(null);
      setError(null);
      return;
    }
    setBusy(true);
    setError(null);
    try {
      const nextError = await onRejectAssistant(surface.proposal);
      if (nextError) setError(nextError);
      else setSurface(null);
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "The rejected review could not be recorded.");
    } finally {
      setBusy(false);
    }
  }, [busy, onRejectAssistant, surface]);

  const apply = useCallback(async () => {
    if (!surface || busy) return;
    setBusy(true);
    setError(null);
    try {
      const result = surface.kind === "assistant"
        ? await onApplyAssistant(surface.proposal)
        : await onApplyConflict(surface.conflict);
      if (result.error) setError(result.error);
      if (result.close) setSurface(null);
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "The reviewed code operation could not be completed.");
    } finally {
      setBusy(false);
    }
  }, [busy, onApplyAssistant, onApplyConflict, surface]);

  useImperativeHandle(ref, () => ({
    openAssistant,
    openConflict,
    close: () => { void rejectOrClose(); },
  }), [openAssistant, openConflict, rejectOrClose]);

  useEffect(() => {
    if (!surface) return;
    const onKeyDown = (event: globalThis.KeyboardEvent) => {
      if (busy) return;
      if (event.key === "Escape") {
        event.preventDefault();
        void rejectOrClose();
      } else if (surface.kind === "assistant" && (event.metaKey || event.ctrlKey) && event.key === "Enter") {
        event.preventDefault();
        void apply();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [apply, busy, rejectOrClose, surface]);

  const comparisons = useMemo(() => {
    if (surface?.kind !== "conflict") return [];
    const currentByPath = new Map(surface.conflict.conflicts.map((entry) => [entry.path, entry]));
    return surface.conflict.changes.map((change) => {
      const current = currentByPath.get(change.path);
      const mode = current?.exists ? "overwrite" as const : "create" as const;
      return { change, current, diff: buildReviewPatch(change.path, current?.currentContent ?? "", change.content, mode) };
    });
  }, [surface]);

  if (!surface) return null;

  if (surface.kind === "assistant") {
    const { proposal } = surface;
    const diff = buildReviewPatch(proposal.change.path, proposal.beforeContent, proposal.change.content, proposal.change.mode);
    return (
      <div className="settings-backdrop review-conflict-backdrop" onMouseDown={() => void rejectOrClose()}>
        <section className="review-conflict-dialog" role="dialog" aria-modal="true" aria-labelledby="assistant-code-apply-title" aria-busy={busy} onMouseDown={(event) => event.stopPropagation()}>
          <header className="review-conflict-header">
            <div className="review-conflict-mark"><FileDiff size={20} /></div>
            <div><span className="settings-kicker">Assistant code proposal</span><h2 id="assistant-code-apply-title">Review before writing</h2><p>Fusion will {proposal.change.mode === "create" ? "create" : "replace"} <code>{proposal.change.path}</code> only after you approve this diff.</p></div>
            <button type="button" onClick={() => void rejectOrClose()} disabled={busy} aria-label="Close assistant code review"><X size={17} /></button>
          </header>
          <div className="review-conflict-guidance" role="status"><ShieldCheck size={15} /><p>This action uses the same checkpoint and stale-base protection as an agent file edit. Nothing has been written yet.</p></div>
          <div className="review-conflict-files"><article className="review-conflict-file">
            <header><span><FileDiff size={14} /><strong>{proposal.change.path}</strong></span><em>{proposal.change.mode}</em></header>
            {diff.hunks.map((hunk, hunkIndex) => <ReviewDiffCode hunk={hunk} viewMode="inline" ariaLabel={`Proposed code change ${hunkIndex + 1} for ${proposal.change.path}`} key={hunk.id} />)}
          </article></div>
          {error && <p className="file-dialog-error" role="alert">{error}</p>}
          <footer className="review-conflict-actions"><span>⌘/Ctrl+Enter approve · Esc reject · a checkpoint is captured first.</span><button type="button" className="settings-cancel" disabled={busy} onClick={() => void rejectOrClose()}>Reject</button><button type="button" className="settings-save" disabled={busy} onClick={() => void apply()}>{busy ? <LoaderCircle className="spin" size={14} /> : <FilePenLine size={14} />} {busy ? "Recording review…" : "Apply to workspace"}</button></footer>
        </section>
      </div>
    );
  }

  return (
    <div className="settings-backdrop review-conflict-backdrop" onMouseDown={() => void rejectOrClose()}>
      <section className="review-conflict-dialog" role="dialog" aria-modal="true" aria-labelledby="review-conflict-title" aria-busy={busy} onMouseDown={(event) => event.stopPropagation()}>
        <header className="review-conflict-header">
          <div className="review-conflict-mark"><TriangleAlert size={20} /></div>
          <div><span className="settings-kicker">Review base changed</span><h2 id="review-conflict-title">Compare before applying again</h2><p>{surface.conflict.message}</p></div>
          <button type="button" onClick={() => void rejectOrClose()} disabled={busy} aria-label="Close conflict review"><X size={17} /></button>
        </header>
        <div className="review-conflict-guidance" role="status"><RefreshCw size={15} /><p>Fusion refreshed the affected files from the workspace. Nothing was written. Reapplying replaces the current version with the reviewed proposal.</p></div>
        <div className="approval-view-switch conflict-view-switch" role="group" aria-label="Conflict comparison layout"><span>Compare</span><button type="button" className={viewMode === "inline" ? "active" : ""} aria-pressed={viewMode === "inline"} onClick={() => setViewMode("inline")}><AlignLeft size={13} /> Inline</button><button type="button" className={viewMode === "split" ? "active" : ""} aria-pressed={viewMode === "split"} onClick={() => setViewMode("split")}><PanelRight size={13} /> Side by side</button></div>
        <div className="review-conflict-files">{comparisons.map(({ change, current, diff }) => <article className="review-conflict-file" key={change.path}>
          <header><span><FileDiff size={14} /><strong>{change.path}</strong></span><em>{current?.exists ? "workspace changed" : "path state changed"}</em></header>
          {diff.hunks.map((hunk, hunkIndex) => <ReviewDiffCode hunk={hunk} viewMode={viewMode} ariaLabel={`Refreshed comparison ${hunkIndex + 1} for ${change.path}`} key={hunk.id} />)}
        </article>)}</div>
        {error && <p className="file-dialog-error" role="alert">{error}</p>}
        <footer className="review-conflict-actions"><span>Conflict-safe retry validates this refreshed version again.</span><button type="button" className="settings-cancel" disabled={busy} onClick={() => void rejectOrClose()}>Keep workspace version</button><button type="button" className="settings-save" disabled={busy} onClick={() => void apply()}>{busy ? <LoaderCircle className="spin" size={14} /> : <RefreshCw size={14} />} Apply reviewed proposal</button></footer>
      </section>
    </div>
  );
});
