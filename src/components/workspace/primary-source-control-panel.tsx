"use client";

import { ArrowLeft, Check, ChevronRight, GitBranch, GitCommitHorizontal, GitFork, LoaderCircle, Minus, Plus, RefreshCw, Settings, Trash2, TriangleAlert, Upload, X } from "lucide-react";
import { memo } from "react";
import { gitStatusLabel, languageForPath, fileName, parentDirectory } from "@/components/workspace/ide-workspace-utils";
import { WorkspaceFileGlyph as FileGlyph } from "@/components/workspace/workspace-file-glyph";
import { useRenderCommitDiagnostic } from "@/hooks/use-render-commit-diagnostic";
import type { GitChange, GitWorkspaceStatus } from "@/lib/git-status";

interface PrimarySourceControlPanelProps {
  status: GitWorkspaceStatus | null;
  state: "idle" | "loading" | "ready" | "error";
  error: string | null;
  fallbackBranch: string;
  workspaceRoot: string;
  mutationKey: string | null;
  terminalRunning: boolean;
  diffLoading: string | null;
  commitMessage: string;
  onCommitMessageChange: (message: string) => void;
  onRefresh: () => void;
  onClose: () => void;
  onSwitchBranch: (name: string) => void;
  onCreateBranch: () => void;
  onReturnBase: () => void;
  onOpenWorktree: (name: string, branch?: string | null) => void;
  onRemoveWorktree: (name: string) => void;
  onCreateWorktree: () => void;
  onCommit: (message: string) => void;
  onOpenDiff: (change: GitChange, scope: "working" | "staged") => void;
  onOpenFile: (path: string) => void;
  onResolve: (change: GitChange) => void;
  onStage: (change: GitChange) => void;
  onUnstage: (change: GitChange) => void;
  onOpenRemoteSettings: () => void;
  onOpenPush: () => void;
}

export const PrimarySourceControlPanel = memo(function PrimarySourceControlPanel({
  status, state, error, fallbackBranch, workspaceRoot, mutationKey,
  terminalRunning, diffLoading, commitMessage, onCommitMessageChange,
  onRefresh, onClose, onSwitchBranch, onCreateBranch, onReturnBase,
  onOpenWorktree, onRemoveWorktree, onCreateWorktree, onCommit, onOpenDiff,
  onOpenFile, onResolve, onStage, onUnstage, onOpenRemoteSettings, onOpenPush,
}: PrimarySourceControlPanelProps) {
  useRenderCommitDiagnostic("primary-ide-source-control");
  const changes = status?.changes ?? [];
  const conflicts = changes.filter((change) => change.conflicted);
  const workingChanges = changes.filter((change) => !change.conflicted && (change.untracked || change.unstaged));
  const stagedChanges = changes.filter((change) => !change.conflicted && change.staged);

  return <aside className="explorer-panel source-control-panel" aria-label="Source Control">
    <div className="explorer-title"><span>Source control</span><span><button onClick={onRefresh} disabled={state === "loading"} title="Refresh Source Control" aria-label="Refresh Source Control"><RefreshCw className={state === "loading" ? "spin" : ""} size={14} /></button><button onClick={onClose} title="Close Source Control" aria-label="Close Source Control"><X size={14} /></button></span></div>
    <div className="source-control-branch">
      <GitBranch size={14} />
      <span><strong>{status?.detached ? "Detached HEAD" : status?.branch ?? fallbackBranch}</strong><small>{status?.upstream ?? "No upstream configured"}</small></span>
      {(status?.ahead || status?.behind) ? <em aria-label={`${status.ahead} ahead and ${status.behind} behind`}>↑{status.ahead} ↓{status.behind}</em> : null}
    </div>
    {state === "loading" && !status && <div className="source-control-state" role="status"><LoaderCircle className="spin" size={18} /><strong>Reading repository</strong><span>Loading branch and working-tree state…</span></div>}
    {state === "error" && <div className="source-control-state source-control-error" role="alert"><TriangleAlert size={18} /><strong>Source Control unavailable</strong><span>{error}</span><button onClick={onRefresh}>Retry</button></div>}
    {status && <div className="source-control-changes" aria-live="polite">
      <section className="source-control-branches">
        <header><span>Branches</span><em>{status.branches?.length ?? 0}</em></header>
        {(status.branches ?? []).slice(0, 8).map((branch) => <button type="button" key={branch.name} className={branch.current ? "current" : ""} disabled={branch.current || Boolean(mutationKey)} onClick={() => onSwitchBranch(branch.name)}>
          <GitBranch size={13} /><span><strong>{branch.name}</strong><small>{branch.current ? "current branch" : "switch working tree"}</small></span>{branch.current ? <Check size={13} /> : mutationKey === `branch:${branch.name}` ? <LoaderCircle className="spin" size={13} /> : <ChevronRight size={13} />}
        </button>)}
        <button type="button" className="source-control-new-branch" onClick={onCreateBranch}><Plus size={13} /> Create or switch branch</button>
      </section>
      <section className="source-control-worktrees">
        <header><span>Worktrees</span><em>{status.worktrees?.length ?? 0}</em></header>
        {workspaceRoot !== "." && <button type="button" className="source-worktree-base" onClick={onReturnBase} disabled={Boolean(mutationKey) || terminalRunning}><GitFork size={13} /><span><strong>Base repository</strong><small>Return to the original workspace root</small></span><ArrowLeft size={13} /></button>}
        {(status.worktrees ?? []).map((worktree) => <div className={`source-worktree-row ${worktree.current ? "current" : ""}`} key={worktree.name}>
          <button type="button" className="source-worktree-open" onClick={() => onOpenWorktree(worktree.name, worktree.branch)} disabled={worktree.current || Boolean(mutationKey) || terminalRunning} title={worktree.current ? "Current worktree" : `Open ${worktree.name}`}><GitFork size={13} /><span><strong>{worktree.name}</strong><small>{worktree.branch ?? worktree.head.slice(0, 12)}{worktree.dirty ? " · uncommitted changes" : " · clean"}</small></span>{worktree.current ? <Check size={13} /> : <ChevronRight size={13} />}</button>
          <button type="button" className="source-worktree-remove" aria-label={`Remove worktree ${worktree.name}`} title={worktree.dirty ? "Commit or discard changes before removal" : `Remove ${worktree.name}`} disabled={worktree.dirty || Boolean(mutationKey)} onClick={() => onRemoveWorktree(worktree.name)}><Trash2 size={13} /></button>
        </div>)}
        <button type="button" className="source-control-new-branch" onClick={onCreateWorktree} disabled={Boolean(mutationKey)}><GitFork size={13} /> Create isolated worktree</button>
      </section>
      {stagedChanges.length > 0 && <form className="source-control-commit" onSubmit={(event) => { event.preventDefault(); const message = commitMessage.trim(); if (message && !mutationKey) onCommit(message); }}>
        <label htmlFor="source-control-commit-message"><GitCommitHorizontal size={13} /> Commit staged changes</label>
        <div><input id="source-control-commit-message" value={commitMessage} onChange={(event) => onCommitMessageChange(event.target.value)} maxLength={160} placeholder="Commit message" autoComplete="off" disabled={Boolean(mutationKey)} /><button type="submit" disabled={!commitMessage.trim() || Boolean(mutationKey)}>{mutationKey === "commit" ? <LoaderCircle className="spin" size={13} /> : <GitCommitHorizontal size={13} />}<span>Commit</span></button></div>
        <small>{stagedChanges.length} staged {stagedChanges.length === 1 ? "file" : "files"}. Repository hooks run normally.</small>
      </form>}
      {error && <div className="source-control-inline-error" role="alert"><TriangleAlert size={13} /><span>{error}</span></div>}
      {status.clean && <div className="source-control-state source-control-clean"><Check size={18} /><strong>Working tree clean</strong><span>No staged or unstaged changes.</span></div>}
      {conflicts.length > 0 && <section className="source-control-conflicts">
        <header><span>Merge conflicts</span><em>{conflicts.length}</em></header>
        {conflicts.map((change) => <div key={`conflict:${change.path}`} className="source-change source-change-conflict"><button className="source-change-open" onClick={() => onOpenDiff(change, "working")} title={`Inspect conflict for ${change.path}`}><TriangleAlert size={14} /><span><strong>{fileName(change.path)}</strong><small>{parentDirectory(change.path) || "."} · edit conflict markers before resolving</small></span><em>{diffLoading === `working:${change.path}` ? <LoaderCircle className="spin" size={12} /> : "UU"}</em></button><button className="source-change-action" onClick={() => onResolve(change)} disabled={Boolean(mutationKey)} title={`Mark ${change.path} resolved`} aria-label={`Mark ${change.path} resolved`}>{mutationKey === `resolve:${change.path}` ? <LoaderCircle className="spin" size={13} /> : <Check size={14} />}</button></div>)}
        <p className="source-conflict-note">Open each file, remove the conflict markers, save it, then mark it resolved. Fusion never chooses a side automatically.</p>
      </section>}
      {workingChanges.length > 0 && <section><header><span>Changes</span><em>{workingChanges.length}</em></header>{workingChanges.map((change) => <div key={`working:${change.path}`} className="source-change"><button className="source-change-open" onClick={() => change.untracked ? onOpenFile(change.path) : onOpenDiff(change, "working")} title={change.untracked ? `Open untracked file ${change.path}` : `View working-tree diff for ${change.path}`}><FileGlyph language={languageForPath(change.path)} /><span><strong>{fileName(change.path)}</strong><small>{change.originalPath ? `${change.originalPath} → ${change.path}` : parentDirectory(change.path) || "."}</small></span><em>{diffLoading === `working:${change.path}` ? <LoaderCircle className="spin" size={12} /> : change.untracked ? "U" : gitStatusLabel(change)}</em></button><button className="source-change-action" onClick={() => onStage(change)} disabled={Boolean(mutationKey)} title={`Stage ${change.path}`} aria-label={`Stage ${change.path}`}>{mutationKey === `stage:${change.path}` ? <LoaderCircle className="spin" size={13} /> : <Plus size={14} />}</button></div>)}</section>}
      {stagedChanges.length > 0 && <section><header><span>Staged changes</span><em>{stagedChanges.length}</em></header>{stagedChanges.map((change) => <div key={`staged:${change.path}`} className="source-change"><button className="source-change-open" onClick={() => onOpenDiff(change, "staged")} title={`View staged diff for ${change.path}`}><FileGlyph language={languageForPath(change.path)} /><span><strong>{fileName(change.path)}</strong><small>{change.originalPath ? `${change.originalPath} → ${change.path}` : parentDirectory(change.path) || "."}</small></span><em>{diffLoading === `staged:${change.path}` ? <LoaderCircle className="spin" size={12} /> : change.staged}</em></button><button className="source-change-action" onClick={() => onUnstage(change)} disabled={Boolean(mutationKey)} title={`Unstage ${change.path}`} aria-label={`Unstage ${change.path}`}>{mutationKey === `unstage:${change.path}` ? <LoaderCircle className="spin" size={13} /> : <Minus size={14} />}</button></div>)}</section>}
      <section className="source-control-history"><header><span>History</span><em>{status.history?.length ?? 0}</em></header>{(status.history ?? []).map((commit) => <div className="source-history-row" key={commit.hash} title={`${commit.hash} · ${commit.author} · ${commit.authoredAt}`}><GitCommitHorizontal size={13} /><span><strong>{commit.subject}</strong><small>{commit.shortHash} · {commit.author} · {new Date(commit.authoredAt).toLocaleDateString()}</small></span></div>)}{(status.history?.length ?? 0) === 0 && <p className="source-history-empty">No commits yet.</p>}</section>
      <section className="source-control-remotes"><header><span>Remotes</span><em>reviewed</em></header><button type="button" className="source-control-new-branch" onClick={onOpenRemoteSettings}><Settings size={13} /> Manage scoped remotes</button><button type="button" className="source-control-new-branch" onClick={onOpenPush} disabled={!status.branch || Boolean(mutationKey)}><Upload size={13} /> Review branch push</button></section>
    </div>}
    <footer className="source-control-footer"><span>User-controlled repository</span><small>Inspect, resolve conflicts, stage, commit, create branches, and open contained worktrees. Dirty worktrees cannot be removed; push remains reviewed.</small></footer>
  </aside>;
});
