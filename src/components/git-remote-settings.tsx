"use client";

import { Check, GitFork, LoaderCircle, Plus, ShieldCheck, Trash2, X } from "lucide-react";
import { useCallback, useEffect, useState } from "react";

type GitRemoteSummary = {
  id: string;
  name: string;
  provider: "github" | "gitea";
  baseUrl: string;
  repository: string;
  username: string;
  enabledWorkspaceKeys: string[];
  hasToken: boolean;
  remoteUrl: string;
};

type GitRemoteDraft = { name: string; provider: "github" | "gitea"; baseUrl: string; repository: string; username: string; token: string };
const EMPTY: GitRemoteDraft = { name: "", provider: "gitea", baseUrl: "", repository: "", username: "", token: "" };

export function GitRemoteSettings({ workspaceKey, onClose }: { workspaceKey: string; onClose: () => void }) {
  const [remotes, setRemotes] = useState<GitRemoteSummary[]>([]);
  const [draft, setDraft] = useState(EMPTY);
  const [busy, setBusy] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const [deleteTarget, setDeleteTarget] = useState<string | null>(null);

  const load = useCallback(async () => {
    try {
      const response = await fetch("/api/git-remotes", { cache: "no-store" });
      const payload = await response.json() as { remotes?: GitRemoteSummary[]; error?: string };
      if (!response.ok) throw new Error(payload.error ?? "Git remotes could not be loaded.");
      setRemotes(payload.remotes ?? []);
      setError(null);
    } catch (nextError) {
      setError(nextError instanceof Error ? nextError.message : "Git remotes could not be loaded.");
    }
  }, []);

  useEffect(() => {
    const timer = window.setTimeout(() => void load(), 0);
    return () => window.clearTimeout(timer);
  }, [load]);

  const create = async () => {
    setBusy("create"); setError(null); setNotice(null);
    try {
      const response = await fetch("/api/git-remotes", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ ...draft, workspaceKey, enabled: true }) });
      const payload = await response.json() as { remote?: GitRemoteSummary; error?: string };
      if (!response.ok || !payload.remote) throw new Error(payload.error ?? "Git remote could not be saved.");
      setDraft(EMPTY);
      await load();
      setNotice("Git remote saved and enabled for this workspace.");
    } catch (nextError) { setError(nextError instanceof Error ? nextError.message : "Git remote could not be saved."); }
    finally { setBusy(null); }
  };

  const toggle = async (remote: GitRemoteSummary) => {
    const enabled = !remote.enabledWorkspaceKeys.includes(workspaceKey);
    setBusy(remote.id); setError(null); setNotice(null);
    try {
      const response = await fetch("/api/git-remotes", { method: "PATCH", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ id: remote.id, workspaceKey, enabled }) });
      const payload = await response.json() as { error?: string };
      if (!response.ok) throw new Error(payload.error ?? "Git remote access could not be updated.");
      await load();
      setNotice(enabled ? "Git remote enabled for this workspace." : "Git remote disabled for this workspace.");
    } catch (nextError) { setError(nextError instanceof Error ? nextError.message : "Git remote access could not be updated."); }
    finally { setBusy(null); }
  };

  const remove = async (id: string) => {
    setBusy(id); setError(null);
    try {
      const response = await fetch("/api/git-remotes", { method: "DELETE", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ id }) });
      const payload = await response.json() as { error?: string };
      if (!response.ok) throw new Error(payload.error ?? "Git remote could not be deleted.");
      setDeleteTarget(null);
      await load();
      setNotice("Git remote deleted.");
    } catch (nextError) { setError(nextError instanceof Error ? nextError.message : "Git remote could not be deleted."); }
    finally { setBusy(null); }
  };

  return <div className="settings-backdrop" onMouseDown={onClose}>
    <section className="git-remote-settings" role="dialog" aria-modal="true" aria-labelledby="git-remote-title" onMouseDown={(event) => event.stopPropagation()}>
      <header className="settings-header"><div><span className="settings-kicker">Identity-owned Git</span><h2 id="git-remote-title">Scoped remotes</h2></div><button onClick={onClose} aria-label="Close Git remotes"><X size={17} /></button></header>
      <div className="git-remote-intro"><ShieldCheck size={18} /><div><strong>Review before every push</strong><span>Tokens are encrypted, never returned to the browser, and only enabled remotes appear in this workspace.</span></div></div>
      <div className="git-remote-list">
        {remotes.map((remote) => {
          const enabled = remote.enabledWorkspaceKeys.includes(workspaceKey);
          return <article key={remote.id}><GitFork size={16} /><div><strong>{remote.name}</strong><span>{remote.provider} · {remote.repository}</span><code>{remote.remoteUrl}</code></div><button className={enabled ? "active" : ""} disabled={Boolean(busy)} onClick={() => void toggle(remote)}>{enabled ? <Check size={13} /> : null}{enabled ? "Enabled" : "Enable"}</button><button aria-label={`Delete Git remote ${remote.name}`} disabled={Boolean(busy)} onClick={() => setDeleteTarget(remote.id)}><Trash2 size={14} /></button>{deleteTarget === remote.id && <div className="git-remote-delete"><span>Delete encrypted credentials?</span><button onClick={() => setDeleteTarget(null)}>Cancel</button><button onClick={() => void remove(remote.id)}>Delete</button></div>}</article>;
        })}
        {remotes.length === 0 && <p>No saved Git remotes.</p>}
      </div>
      <div className="git-remote-form">
        <label><span>Name</span><input value={draft.name} onChange={(event) => setDraft({ ...draft, name: event.target.value })} placeholder="project-origin" /></label>
        <label><span>Provider</span><select value={draft.provider} onChange={(event) => setDraft({ ...draft, provider: event.target.value as "github" | "gitea" })}><option value="gitea">Gitea</option><option value="github">GitHub</option></select></label>
        <label><span>HTTPS provider URL</span><input value={draft.baseUrl} onChange={(event) => setDraft({ ...draft, baseUrl: event.target.value })} placeholder="https://git.example.com" /></label>
        <label><span>Repository</span><input value={draft.repository} onChange={(event) => setDraft({ ...draft, repository: event.target.value })} placeholder="owner/repository" /></label>
        <label><span>Username</span><input value={draft.username} onChange={(event) => setDraft({ ...draft, username: event.target.value })} /></label>
        <label><span>Scoped token</span><input type="password" value={draft.token} onChange={(event) => setDraft({ ...draft, token: event.target.value })} autoComplete="new-password" /></label>
        <button disabled={Boolean(busy) || !draft.name || !draft.baseUrl || !draft.repository || !draft.username || !draft.token} onClick={() => void create()}>{busy === "create" ? <LoaderCircle className="spin" size={14} /> : <Plus size={14} />} Save remote</button>
      </div>
      {error && <p className="git-remote-message error" role="alert">{error}</p>}{notice && <p className="git-remote-message" role="status">{notice}</p>}
    </section>
  </div>;
}
