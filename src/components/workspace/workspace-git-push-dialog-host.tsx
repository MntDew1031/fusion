"use client";

import {
  ArrowRight,
  Eye,
  GitCommitHorizontal,
  GitFork,
  LoaderCircle,
  ShieldCheck,
  Upload,
  X,
} from "lucide-react";
import {
  forwardRef,
  useCallback,
  useEffect,
  useImperativeHandle,
  useRef,
  useState,
} from "react";

export interface GitPushRemoteSummary {
  id: string;
  name: string;
  provider: "github" | "gitea";
  repository: string;
  enabledWorkspaceKeys: string[];
  remoteUrl: string;
}

export interface GitPushReview {
  remoteId: string;
  remoteName: string;
  remoteUrl: string;
  branch: string;
  localHead: string;
  remoteHead: string | null;
  commits: Array<{
    hash: string;
    shortHash: string;
    subject: string;
    author: string;
    authoredAt: string;
  }>;
  truncated: boolean;
  reviewToken: string;
}

export interface WorkspaceGitPushDialogHostHandle {
  open(): void;
  close(): void;
}

interface WorkspaceGitPushDialogHostProps {
  onLoadRemotes(): Promise<GitPushRemoteSummary[]>;
  onPreview(remoteId: string): Promise<GitPushReview>;
  onApply(review: GitPushReview): Promise<void>;
  onManageRemotes(): void;
}

export const WorkspaceGitPushDialogHost = forwardRef<
  WorkspaceGitPushDialogHostHandle,
  WorkspaceGitPushDialogHostProps
>(function WorkspaceGitPushDialogHost({ onLoadRemotes, onPreview, onApply, onManageRemotes }, ref) {
  const [open, setOpen] = useState(false);
  const [remotes, setRemotes] = useState<GitPushRemoteSummary[]>([]);
  const [remoteId, setRemoteId] = useState("");
  const [review, setReview] = useState<GitPushReview | null>(null);
  const [operation, setOperation] = useState<"load" | "preview" | "apply" | null>(null);
  const [error, setError] = useState<string | null>(null);
  const operationIdRef = useRef(0);
  const busy = operation !== null;
  const applying = operation === "apply";

  const close = useCallback(() => {
    if (applying) return;
    operationIdRef.current += 1;
    setOpen(false);
    setOperation(null);
    setReview(null);
    setError(null);
  }, [applying]);

  const openDialog = useCallback(() => {
    const operationId = operationIdRef.current + 1;
    operationIdRef.current = operationId;
    setOpen(true);
    setOperation("load");
    setReview(null);
    setError(null);
    void onLoadRemotes()
      .then((nextRemotes) => {
        if (operationIdRef.current !== operationId) return;
        setRemotes(nextRemotes);
        setRemoteId((current) => nextRemotes.some((remote) => remote.id === current) ? current : nextRemotes[0]?.id ?? "");
      })
      .catch((cause) => {
        if (operationIdRef.current === operationId) setError(cause instanceof Error ? cause.message : "Git remotes could not be loaded.");
      })
      .finally(() => {
        if (operationIdRef.current === operationId) setOperation(null);
      });
  }, [onLoadRemotes]);

  useImperativeHandle(ref, () => ({ open: openDialog, close }), [close, openDialog]);

  useEffect(() => {
    if (!open) return;
    const onKeyDown = (event: globalThis.KeyboardEvent) => {
      if (event.key !== "Escape" || applying) return;
      event.preventDefault();
      close();
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [applying, close, open]);

  if (!open) return null;

  const previewPush = async () => {
    if (busy || !remoteId) return;
    const operationId = operationIdRef.current + 1;
    operationIdRef.current = operationId;
    setOperation("preview");
    setReview(null);
    setError(null);
    try {
      const nextReview = await onPreview(remoteId);
      if (operationIdRef.current === operationId) setReview(nextReview);
    } catch (cause) {
      if (operationIdRef.current === operationId) setError(cause instanceof Error ? cause.message : "Push preview could not be prepared.");
    } finally {
      if (operationIdRef.current === operationId) setOperation(null);
    }
  };

  const applyPush = async () => {
    if (busy || !review) return;
    const operationId = operationIdRef.current + 1;
    operationIdRef.current = operationId;
    setOperation("apply");
    setError(null);
    try {
      await onApply(review);
      if (operationIdRef.current === operationId) {
        setOpen(false);
        setReview(null);
      }
    } catch (cause) {
      if (operationIdRef.current === operationId) setError(cause instanceof Error ? cause.message : "The reviewed push failed.");
    } finally {
      if (operationIdRef.current === operationId) setOperation(null);
    }
  };

  return (
    <div className="settings-backdrop" onMouseDown={close}>
      <section className="git-push-dialog" role="dialog" aria-modal="true" aria-labelledby="git-push-title" aria-busy={busy} onMouseDown={(event) => event.stopPropagation()}>
        <header className="settings-header"><div><span className="settings-kicker">Explicit network mutation</span><h2 id="git-push-title">Review branch push</h2></div><button type="button" disabled={applying} onClick={close} aria-label="Close push review"><X size={17} /></button></header>
        <div className="git-push-body">
          <label><span>Enabled remote</span><select value={remoteId} onChange={(event) => { setRemoteId(event.target.value); setReview(null); setError(null); }} disabled={busy}>{remotes.map((remote) => <option value={remote.id} key={remote.id}>{remote.name} · {remote.repository}</option>)}</select></label>
          {remotes.length === 0 && !busy && <div className="git-push-empty"><GitFork size={20} /><strong>No enabled remote</strong><span>Save a scoped GitHub or Gitea token and enable it for this workspace first.</span><button type="button" onClick={() => { close(); onManageRemotes(); }}>Manage remotes</button></div>}
          {!review && remotes.length > 0 && <div className="git-push-intro"><ShieldCheck size={20} /><strong>Fast-forward only</strong><span>Fusion reads the remote head, verifies ancestry, and lists every outgoing commit before any push. Force push is unavailable.</span></div>}
          {review && <div className="git-push-review">
            <div><span>Destination</span><strong>{review.remoteName}</strong><code>{review.remoteUrl}</code></div>
            <div className="git-push-heads"><span><small>Remote</small><code>{review.remoteHead?.slice(0, 12) ?? "new branch"}</code></span><ArrowRight size={15} /><span><small>Local</small><code>{review.localHead.slice(0, 12)}</code></span></div>
            <section><header><span>Outgoing commits</span><em>{review.commits.length}{review.truncated ? "+" : ""}</em></header>{review.commits.map((commit) => <article key={commit.hash}><GitCommitHorizontal size={13} /><span><strong>{commit.subject}</strong><small>{commit.shortHash} · {commit.author}</small></span></article>)}</section>
          </div>}
          {error && <p className="git-push-error" role="alert">{error}</p>}
        </div>
        <footer className="settings-footer"><span>{review ? "Review token binds remote + heads" : "No force push · no stored .git credential"}</span><button type="button" className="settings-cancel" disabled={applying} onClick={close}>Cancel</button>{review ? <button type="button" className="settings-save" disabled={busy} onClick={() => void applyPush()}>{busy ? <LoaderCircle className="spin" size={13} /> : <Upload size={13} />} Push reviewed commits</button> : <button type="button" className="settings-save" disabled={busy || !remoteId} onClick={() => void previewPush()}>{busy ? <LoaderCircle className="spin" size={13} /> : <Eye size={13} />} Preview push</button>}</footer>
      </section>
    </div>
  );
});
