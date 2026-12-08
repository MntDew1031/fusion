"use client";

import {
  Check,
  Clock3,
  Copy,
  Download,
  ExternalLink,
  FileJson2,
  Link2,
  LoaderCircle,
  LockKeyhole,
  RefreshCw,
  ShieldCheck,
  Trash2,
  X,
} from "lucide-react";
import { useEffect, useMemo, useState } from "react";

type ShareExpiration = "hour" | "day" | "week" | "month";

type ConversationShareSummary = {
  id: string;
  threadId: string;
  title: string;
  createdAt: string;
  updatedAt: string;
  expiresAt: string;
  viewerPath: string;
};

const EXPIRATIONS: ReadonlyArray<{ value: ShareExpiration; label: string }> = [
  { value: "hour", label: "1 hour" },
  { value: "day", label: "1 day" },
  { value: "week", label: "7 days" },
  { value: "month", label: "30 days" },
];

async function responsePayload(response: Response) {
  return await response.json().catch(() => ({})) as { share?: ConversationShareSummary; shares?: ConversationShareSummary[]; error?: string };
}

export function ConversationShareDialog({
  threadId,
  title,
  messageCount,
  onClose,
}: {
  threadId: string;
  title: string;
  messageCount: number;
  onClose: () => void;
}) {
  const [share, setShare] = useState<ConversationShareSummary | null>(null);
  const [expiration, setExpiration] = useState<ShareExpiration>("week");
  const [loading, setLoading] = useState(true);
  const [working, setWorking] = useState<"create" | "refresh" | "revoke" | null>(null);
  const [revokeArmed, setRevokeArmed] = useState(false);
  const [copied, setCopied] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const viewerUrl = useMemo(
    () => share
      ? `${typeof window === "undefined" ? "" : window.location.origin}${share.viewerPath}`
      : "",
    [share],
  );

  useEffect(() => {
    const controller = new AbortController();
    fetch(`/api/chat/shares?threadId=${encodeURIComponent(threadId)}`, { cache: "no-store", signal: controller.signal })
      .then(async (response) => {
        const payload = await responsePayload(response);
        if (!response.ok) throw new Error(payload.error ?? "Fusion could not load conversation sharing.");
        setShare(payload.shares?.[0] ?? null);
      })
      .catch((reason) => {
        if (!controller.signal.aborted) setError(reason instanceof Error ? reason.message : "Fusion could not load conversation sharing.");
      })
      .finally(() => {
        if (!controller.signal.aborted) setLoading(false);
      });
    return () => controller.abort();
  }, [threadId]);

  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.key === "Escape" && !working) onClose();
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [onClose, working]);

  const mutateShare = async (mode: "create" | "refresh") => {
    setWorking(mode);
    setError(null);
    setCopied(false);
    try {
      const response = await fetch("/api/chat/shares", {
        method: mode === "create" ? "POST" : "PUT",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          ...(mode === "refresh" && share ? { id: share.id } : {}),
          threadId,
          expiration,
        }),
      });
      const payload = await responsePayload(response);
      if (!response.ok || !payload.share) throw new Error(payload.error ?? "Fusion could not create the private link.");
      setShare(payload.share);
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Fusion could not create the private link.");
    } finally {
      setWorking(null);
    }
  };

  const revoke = async () => {
    if (!share) return;
    if (!revokeArmed) {
      setRevokeArmed(true);
      return;
    }
    setWorking("revoke");
    setError(null);
    try {
      const response = await fetch("/api/chat/shares", {
        method: "DELETE",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ id: share.id }),
      });
      if (!response.ok) {
        const payload = await responsePayload(response);
        throw new Error(payload.error ?? "Fusion could not revoke the link.");
      }
      setShare(null);
      setRevokeArmed(false);
      setCopied(false);
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : "Fusion could not revoke the link.");
    } finally {
      setWorking(null);
    }
  };

  const copyLink = async () => {
    if (!viewerUrl) return;
    try {
      await navigator.clipboard.writeText(viewerUrl);
    } catch {
      const input = document.createElement("textarea");
      input.value = viewerUrl;
      input.style.position = "fixed";
      input.style.opacity = "0";
      document.body.appendChild(input);
      input.select();
      document.execCommand("copy");
      input.remove();
    }
    setCopied(true);
    window.setTimeout(() => setCopied(false), 1_800);
  };

  const download = (format: "markdown" | "json") => {
    const anchor = document.createElement("a");
    anchor.href = `/api/chat/export?threadId=${encodeURIComponent(threadId)}&format=${format}`;
    anchor.click();
  };

  return (
    <div className="settings-backdrop" onMouseDown={() => !working && onClose()}>
      <section className="conversation-share-dialog" role="dialog" aria-modal="true" aria-labelledby="conversation-share-title" onMouseDown={(event) => event.stopPropagation()}>
        <header className="settings-header">
          <div><span className="settings-kicker">Conversation portability</span><h2 id="conversation-share-title">Share or export</h2><p>{title}</p></div>
          <button type="button" onClick={onClose} disabled={Boolean(working)} aria-label="Close conversation sharing"><X size={18} /></button>
        </header>

        <div className="conversation-share-body">
          <div className="conversation-share-safety">
            <LockKeyhole size={18} />
            <span><strong>Private by default</strong><small>Links are read-only and require an approved account on this Fusion deployment. Tool payloads, attachment contents, workspace files, and credentials are excluded.</small></span>
          </div>

          <section className="conversation-share-section" aria-labelledby="private-link-title">
            <div className="conversation-share-heading"><Link2 size={17} /><span><h3 id="private-link-title">Private snapshot link</h3><p>Revoke it at any time. Updating replaces the snapshot without changing its URL.</p></span></div>
            {loading ? (
              <div className="conversation-share-loading" role="status"><LoaderCircle className="spin" size={18} /> Loading sharing state…</div>
            ) : share ? (
              <div className="conversation-share-active">
                <label><span>Read-only link</span><div><input readOnly value={viewerUrl} aria-label="Read-only conversation link" /><button type="button" onClick={() => void copyLink()}>{copied ? <Check size={15} /> : <Copy size={15} />}{copied ? "Copied" : "Copy"}</button></div></label>
                <div className="conversation-share-facts">
                  <span><ShieldCheck size={14} /> Snapshot {new Date(share.updatedAt).toLocaleString()}</span>
                  <span><Clock3 size={14} /> Expires {new Date(share.expiresAt).toLocaleString()}</span>
                </div>
                <div className="conversation-share-controls">
                  <label><span>Renew for</span><select value={expiration} onChange={(event) => setExpiration(event.target.value as ShareExpiration)}>{EXPIRATIONS.map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}</select></label>
                  <button type="button" onClick={() => window.open(viewerUrl, "_blank", "noopener,noreferrer")}><ExternalLink size={15} /> Open</button>
                  <button type="button" disabled={Boolean(working)} onClick={() => void mutateShare("refresh")}>{working === "refresh" ? <LoaderCircle className="spin" size={15} /> : <RefreshCw size={15} />} Update snapshot</button>
                  <button type="button" className={revokeArmed ? "danger armed" : "danger"} disabled={Boolean(working)} onClick={() => void revoke()}>{working === "revoke" ? <LoaderCircle className="spin" size={15} /> : <Trash2 size={15} />}{revokeArmed ? "Confirm revoke" : "Revoke"}</button>
                </div>
              </div>
            ) : (
              <div className="conversation-share-create">
                <label><span>Link expires after</span><select value={expiration} onChange={(event) => setExpiration(event.target.value as ShareExpiration)}>{EXPIRATIONS.map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}</select></label>
                <button type="button" className="settings-save" disabled={messageCount === 0 || Boolean(working)} onClick={() => void mutateShare("create")}>{working === "create" ? <LoaderCircle className="spin" size={15} /> : <Link2 size={15} />} Create private link</button>
                {messageCount === 0 && <p>Send at least one message before creating a snapshot.</p>}
              </div>
            )}
          </section>

          <section className="conversation-share-section" aria-labelledby="conversation-export-title">
            <div className="conversation-share-heading"><Download size={17} /><span><h3 id="conversation-export-title">Portable export</h3><p>Downloads the complete saved transcript from Mastra, not a browser-only copy.</p></span></div>
            <div className="conversation-export-options">
              <button type="button" disabled={messageCount === 0} onClick={() => download("markdown")}><Download size={17} /><span><strong>Markdown</strong><small>Readable transcript for notes and handoffs</small></span></button>
              <button type="button" disabled={messageCount === 0} onClick={() => download("json")}><FileJson2 size={17} /><span><strong>Fusion JSON</strong><small>Versioned portable conversation structure</small></span></button>
            </div>
          </section>

          {error && <p className="conversation-share-error" role="alert">{error}</p>}
        </div>

        <footer className="settings-footer"><span>Snapshot links never grant workspace or model access.</span><button type="button" className="settings-save" onClick={onClose} disabled={Boolean(working)}>Done</button></footer>
      </section>
    </div>
  );
}
