"use client";

import { GitBranch, GitFork, LoaderCircle, Trash2, X } from "lucide-react";
import {
  forwardRef,
  useCallback,
  useEffect,
  useImperativeHandle,
  useState,
} from "react";

type SourceControlDialog =
  | { kind: "branch"; draft: string }
  | { kind: "create-worktree"; name: string; branch: string }
  | { kind: "remove-worktree"; name: string };

export interface WorkspaceSourceControlDialogHostHandle {
  openBranch(initialBranch: string): void;
  openCreateWorktree(initialName: string, initialBranch: string): void;
  openRemoveWorktree(name: string): void;
  close(): void;
}

interface WorkspaceSourceControlDialogHostProps {
  branches: string[];
  currentBranch: string | null;
  mutationKey: string | null;
  mutationError: string | null;
  onSaveBranch(name: string): Promise<boolean>;
  onCreateWorktree(name: string, branch: string): Promise<boolean>;
  onRemoveWorktree(name: string): Promise<boolean>;
}

export const WorkspaceSourceControlDialogHost = forwardRef<
  WorkspaceSourceControlDialogHostHandle,
  WorkspaceSourceControlDialogHostProps
>(function WorkspaceSourceControlDialogHost({
  branches,
  currentBranch,
  mutationKey,
  mutationError,
  onSaveBranch,
  onCreateWorktree,
  onRemoveWorktree,
}, ref) {
  const [dialog, setDialog] = useState<SourceControlDialog | null>(null);
  const [errorDismissed, setErrorDismissed] = useState(false);
  const [actionError, setActionError] = useState<string | null>(null);
  const busy = Boolean(mutationKey);

  const open = useCallback((next: SourceControlDialog) => {
    setDialog(next);
    setErrorDismissed(false);
    setActionError(null);
  }, []);

  const close = useCallback(() => {
    if (busy) return;
    setDialog(null);
    setErrorDismissed(false);
    setActionError(null);
  }, [busy]);

  useImperativeHandle(ref, () => ({
    openBranch: (initialBranch) => open({ kind: "branch", draft: initialBranch }),
    openCreateWorktree: (initialName, initialBranch) => open({ kind: "create-worktree", name: initialName, branch: initialBranch }),
    openRemoveWorktree: (name) => open({ kind: "remove-worktree", name }),
    close,
  }), [close, open]);

  useEffect(() => {
    if (!dialog) return;
    const onKeyDown = (event: globalThis.KeyboardEvent) => {
      if (event.key !== "Escape" || busy) return;
      event.preventDefault();
      setDialog(null);
      setErrorDismissed(false);
      setActionError(null);
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [busy, dialog]);

  if (!dialog) return null;

  const visibleError = actionError ?? (errorDismissed ? null : mutationError);
  const invoke = async (operation: () => Promise<boolean>) => {
    try {
      return await operation();
    } catch (cause) {
      setActionError(cause instanceof Error ? cause.message : "The source-control operation could not be completed.");
      return false;
    }
  };
  const submitBranch = async () => {
    if (dialog.kind !== "branch" || busy || !dialog.draft.trim()) return;
    if (await invoke(() => onSaveBranch(dialog.draft))) close();
    else setErrorDismissed(false);
  };
  const submitWorktree = async () => {
    if (dialog.kind !== "create-worktree" || busy || !dialog.name.trim() || !dialog.branch.trim()) return;
    if (await invoke(() => onCreateWorktree(dialog.name, dialog.branch))) close();
    else setErrorDismissed(false);
  };
  const submitRemoval = async () => {
    if (dialog.kind !== "remove-worktree" || busy) return;
    if (await invoke(() => onRemoveWorktree(dialog.name))) close();
    else setErrorDismissed(false);
  };

  if (dialog.kind === "branch") {
    const trimmed = dialog.draft.trim();
    const exists = branches.includes(trimmed);
    return (
      <div className="settings-backdrop" onMouseDown={close}>
        <section className="branch-settings" role="dialog" aria-modal="true" aria-labelledby="branch-settings-title" aria-busy={busy} onMouseDown={(event) => event.stopPropagation()}>
          <header className="settings-header">
            <div><span className="settings-kicker">Source control</span><h2 id="branch-settings-title">Create or switch branch</h2></div>
            <button type="button" onClick={close} disabled={busy} aria-label="Close branch settings"><X size={17} /></button>
          </header>
          <label className="branch-field"><span>Branch name</span><input autoFocus value={dialog.draft} disabled={busy} onChange={(event) => { setDialog({ kind: "branch", draft: event.target.value }); setErrorDismissed(true); setActionError(null); }} onKeyDown={(event) => { if (event.key === "Enter") void submitBranch(); }} list="fusion-git-branches" /></label>
          <datalist id="fusion-git-branches">{branches.map((branch) => <option value={branch} key={branch} />)}</datalist>
          {visibleError ? <p className="file-dialog-error" role="alert">{visibleError}</p> : <p className="branch-note">An existing name switches branches. A new valid Git ref creates and checks out the branch. Uncommitted conflicts fail without changing the workspace.</p>}
          <footer className="settings-footer"><span>{exists ? "Existing branch" : "New branch"}</span><button type="button" className="settings-cancel" disabled={busy} onClick={close}>Cancel</button><button type="button" className="settings-save" disabled={!trimmed || busy} onClick={() => void submitBranch()}>{mutationKey?.startsWith("branch:") ? <LoaderCircle className="spin" size={13} /> : <GitBranch size={13} />}{exists ? "Switch branch" : "Create branch"}</button></footer>
        </section>
      </div>
    );
  }

  if (dialog.kind === "create-worktree") {
    return (
      <div className="settings-backdrop" onMouseDown={close}>
        <section className="branch-settings" role="dialog" aria-modal="true" aria-labelledby="worktree-settings-title" aria-busy={busy} onMouseDown={(event) => event.stopPropagation()}>
          <header className="settings-header">
            <div><span className="settings-kicker">Source control</span><h2 id="worktree-settings-title">Create isolated worktree</h2></div>
            <button type="button" onClick={close} disabled={busy} aria-label="Close worktree settings"><X size={17} /></button>
          </header>
          <label className="branch-field"><span>Worktree name</span><input autoFocus value={dialog.name} disabled={busy} onChange={(event) => { setDialog({ ...dialog, name: event.target.value }); setErrorDismissed(true); setActionError(null); }} maxLength={64} /></label>
          <label className="branch-field compact"><span>New branch</span><input value={dialog.branch} disabled={busy} onChange={(event) => { setDialog({ ...dialog, branch: event.target.value }); setErrorDismissed(true); setActionError(null); }} maxLength={120} onKeyDown={(event) => { if (event.key === "Enter") void submitWorktree(); }} /></label>
          {visibleError ? <p className="file-dialog-error" role="alert">{visibleError}</p> : <p className="branch-note">Fusion creates a new branch from the current commit and stores the worktree under Git&apos;s ignored metadata. The new workspace receives independent chat, Memory, browser, terminal history, and extension scope.</p>}
          <footer className="settings-footer"><span>{currentBranch ? `From ${currentBranch}` : "From HEAD"}</span><button type="button" className="settings-cancel" disabled={busy} onClick={close}>Cancel</button><button type="button" className="settings-save" disabled={!dialog.name.trim() || !dialog.branch.trim() || busy} onClick={() => void submitWorktree()}>{mutationKey?.startsWith("worktree:create:") ? <LoaderCircle className="spin" size={13} /> : <GitFork size={13} />} Create &amp; open</button></footer>
        </section>
      </div>
    );
  }

  return (
    <div className="settings-backdrop" onMouseDown={close}>
      <section className="branch-settings" role="dialog" aria-modal="true" aria-labelledby="remove-worktree-title" aria-busy={busy} onMouseDown={(event) => event.stopPropagation()}>
        <header className="settings-header"><div><span className="settings-kicker">Source control</span><h2 id="remove-worktree-title">Remove worktree?</h2></div><button type="button" onClick={close} disabled={busy} aria-label="Close remove worktree confirmation"><X size={17} /></button></header>
        <p className="branch-note worktree-remove-note">Fusion will remove <code>{dialog.name}</code> only if Git reports it clean. The branch and commits remain in the repository.</p>
        {visibleError && <p className="file-dialog-error" role="alert">{visibleError}</p>}
        <footer className="settings-footer"><span>No force removal</span><button type="button" className="settings-cancel" disabled={busy} onClick={close}>Cancel</button><button type="button" className="settings-save danger" disabled={busy} onClick={() => void submitRemoval()}>{mutationKey === `worktree:remove:${dialog.name}` ? <LoaderCircle className="spin" size={13} /> : <Trash2 size={13} />} Remove worktree</button></footer>
      </section>
    </div>
  );
});
