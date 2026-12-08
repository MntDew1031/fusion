"use client";

import { SettingsPageFrame } from "@/components/settings-page-frame";

import {
  AlertTriangle,
  Check,
  CircleOff,
  KeyRound,
  LoaderCircle,
  PlugZap,
  Plus,
  RefreshCw,
  Save,
  ShieldCheck,
  Trash2,
  Wrench,
} from "lucide-react";
import { useCallback, useEffect, useMemo, useState } from "react";

type McpAuthType = "none" | "bearer" | "header";

type ManagedMcpServer = {
  id: string;
  name: string;
  description: string;
  url: string;
  authType: McpAuthType;
  headerName?: string;
  allowedToolNames: string[];
  enabledWorkspaceKeys: string[];
  hasCredential: boolean;
  createdAt: string;
  updatedAt: string;
  enabled: boolean;
};

type DiscoveredTool = {
  name: string;
  description: string;
  readOnly: boolean;
  destructive: boolean;
};

type McpDraft = {
  name: string;
  description: string;
  url: string;
  authType: McpAuthType;
  credential: string;
  headerName: string;
  allowedToolNames: string[];
  enabled: boolean;
};

const EMPTY_DRAFT: McpDraft = {
  name: "",
  description: "",
  url: "",
  authType: "none",
  credential: "",
  headerName: "x-api-key",
  allowedToolNames: [],
  enabled: true,
};

async function payload<T>(response: Response) {
  const value = await response.json() as T & { error?: string };
  if (!response.ok) throw new Error(value.error ?? "Fusion could not update the MCP server library.");
  return value;
}

function draftFor(server: ManagedMcpServer): McpDraft {
  return {
    name: server.name,
    description: server.description,
    url: server.url,
    authType: server.authType,
    credential: "",
    headerName: server.headerName ?? "x-api-key",
    allowedToolNames: server.allowedToolNames,
    enabled: server.enabled,
  };
}

function normalizedTools(names: string[]) {
  return [...new Set(names)].sort((left, right) => left.localeCompare(right));
}

export function McpSettings({ workspaceKey, workspaceLabel }: {
  workspaceKey: string;
  workspaceLabel: string;
}) {
  const [servers, setServers] = useState<ManagedMcpServer[]>([]);
  const [selectedId, setSelectedId] = useState<string | null>(null);
  const [draft, setDraft] = useState<McpDraft>(EMPTY_DRAFT);
  const [tools, setTools] = useState<DiscoveredTool[]>([]);
  const [loading, setLoading] = useState(true);
  const [discovering, setDiscovering] = useState(false);
  const [saving, setSaving] = useState(false);
  const [deleting, setDeleting] = useState(false);
  const [deleteArmed, setDeleteArmed] = useState(false);
  const [status, setStatus] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);

  const selected = useMemo(
    () => servers.find((server) => server.id === selectedId) ?? null,
    [selectedId, servers],
  );
  const dirty = useMemo(() => {
    if (!selected) {
      return draft.name.length > 0 || draft.description.length > 0 || draft.url.length > 0 ||
        draft.credential.length > 0 || draft.allowedToolNames.length > 0 || !draft.enabled;
    }
    return draft.name !== selected.name || draft.description !== selected.description ||
      draft.url !== selected.url || draft.authType !== selected.authType ||
      draft.headerName !== (selected.headerName ?? "x-api-key") || draft.credential.length > 0 ||
      JSON.stringify(normalizedTools(draft.allowedToolNames)) !== JSON.stringify(normalizedTools(selected.allowedToolNames)) ||
      draft.enabled !== selected.enabled;
  }, [draft, selected]);
  const credentialReady = draft.authType === "none" || draft.credential.length > 0 ||
    Boolean(selected?.hasCredential && selected.authType === draft.authType);
  const valid = draft.name.length > 0 && draft.url.length > 0 && credentialReady &&
    (draft.authType !== "header" || draft.headerName.length > 0);

  const choose = useCallback((server: ManagedMcpServer) => {
    setSelectedId(server.id);
    setDraft(draftFor(server));
    setTools([]);
    setDeleteArmed(false);
    setStatus(null);
    setError(null);
  }, []);

  const load = useCallback(async () => {
    setLoading(true);
    setError(null);
    try {
      const result = await payload<{ servers: ManagedMcpServer[] }>(
        await fetch(`/api/mcp-servers?workspaceKey=${encodeURIComponent(workspaceKey)}`, { cache: "no-store" }),
      );
      const next = result.servers ?? [];
      setServers(next);
      if (next.length > 0) choose(next[0]);
      else {
        setSelectedId(null);
        setDraft(EMPTY_DRAFT);
        setTools([]);
      }
    } catch (loadError) {
      setError(loadError instanceof Error ? loadError.message : "MCP servers could not be loaded.");
    } finally {
      setLoading(false);
    }
  }, [choose, workspaceKey]);

  useEffect(() => {
    let active = true;
    void fetch(`/api/mcp-servers?workspaceKey=${encodeURIComponent(workspaceKey)}`, { cache: "no-store" })
      .then((response) => payload<{ servers: ManagedMcpServer[] }>(response))
      .then((result) => {
        if (!active) return;
        const next = result.servers ?? [];
        setServers(next);
        if (next.length > 0) choose(next[0]);
        else {
          setSelectedId(null);
          setDraft(EMPTY_DRAFT);
          setTools([]);
        }
      })
      .catch((loadError: unknown) => {
        if (active) setError(loadError instanceof Error ? loadError.message : "MCP servers could not be loaded.");
      })
      .finally(() => {
        if (active) setLoading(false);
      });
    return () => { active = false; };
  }, [choose, workspaceKey]);

  const newServer = () => {
    setSelectedId(null);
    setDraft(EMPTY_DRAFT);
    setTools([]);
    setDeleteArmed(false);
    setStatus(null);
    setError(null);
  };

  const discover = async () => {
    if (!valid || discovering) return;
    setDiscovering(true);
    setError(null);
    setStatus("Connecting with an 8 second discovery timeout…");
    try {
      const result = await payload<{ tools: DiscoveredTool[] }>(await fetch("/api/mcp-servers/discover", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          ...(selected ? { id: selected.id } : {}),
          name: draft.name,
          description: draft.description,
          url: draft.url,
          authType: draft.authType,
          ...(draft.credential ? { credential: draft.credential } : {}),
          ...(draft.authType === "header" ? { headerName: draft.headerName } : {}),
          workspaceKey,
        }),
      }));
      setTools(result.tools ?? []);
      setStatus(result.tools.length === 0
        ? "Connection succeeded, but the server advertised no tools."
        : `${result.tools.length} tools discovered. Select only the tools this workspace needs.`);
    } catch (discoverError) {
      setError(discoverError instanceof Error ? discoverError.message : "The MCP server could not be reached.");
      setStatus(null);
    } finally {
      setDiscovering(false);
    }
  };

  const save = async () => {
    if (!valid || !dirty || saving) return;
    setSaving(true);
    setError(null);
    setStatus(null);
    try {
      const result = await payload<{ server: ManagedMcpServer }>(await fetch("/api/mcp-servers", {
        method: selected ? "PATCH" : "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          ...(selected ? { id: selected.id } : {}),
          name: draft.name,
          description: draft.description,
          url: draft.url,
          authType: draft.authType,
          ...(draft.credential ? { credential: draft.credential } : {}),
          ...(draft.authType === "header" ? { headerName: draft.headerName } : {}),
          allowedToolNames: normalizedTools(draft.allowedToolNames),
          workspaceKey,
          enabled: draft.enabled,
        }),
      }));
      const saved = result.server;
      setServers((current) => {
        const next = selected
          ? current.map((server) => server.id === saved.id ? saved : server)
          : [...current, saved];
        return next.sort((left, right) => left.name.localeCompare(right.name));
      });
      choose(saved);
      setStatus(selected ? "MCP server saved." : "MCP server created for this Fusion identity.");
    } catch (saveError) {
      setError(saveError instanceof Error ? saveError.message : "The MCP server could not be saved.");
    } finally {
      setSaving(false);
    }
  };

  const remove = async () => {
    if (!selected || deleting) return;
    if (!deleteArmed) {
      setDeleteArmed(true);
      setStatus("Confirm permanent deletion below.");
      return;
    }
    setDeleting(true);
    setError(null);
    try {
      await payload<{ deleted: boolean }>(await fetch("/api/mcp-servers", {
        method: "DELETE",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ id: selected.id }),
      }));
      const next = servers.filter((server) => server.id !== selected.id);
      setServers(next);
      if (next.length > 0) choose(next[0]);
      else newServer();
      setStatus("MCP server deleted.");
    } catch (deleteError) {
      setError(deleteError instanceof Error ? deleteError.message : "The MCP server could not be deleted.");
    } finally {
      setDeleting(false);
      setDeleteArmed(false);
    }
  };

  const toggleTool = (toolName: string) => setDraft((current) => ({
    ...current,
    allowedToolNames: current.allowedToolNames.includes(toolName)
      ? current.allowedToolNames.filter((name) => name !== toolName)
      : [...current.allowedToolNames, toolName],
  }));

  return (
    <SettingsPageFrame className="skill-settings mcp-settings">
        <header className="settings-header">
          <div><span className="settings-kicker">Identity-owned remote tools</span><h2 id="mcp-settings-title">MCP servers</h2></div>
        </header>

        <div className="skill-settings-intro mcp-settings-intro">
          <ShieldCheck size={18} aria-hidden="true" />
          <div><strong>Explicit access, every time</strong><span>Fusion encrypts credentials per identity. A server must be allowed by the operator, enabled for this workspace, and limited to selected tools. Every MCP call still asks for approval. User MCP tools currently attach to Mastra-backed local and API models; the official Codex and Claude bridges remain isolated.</span></div>
        </div>

        <div className="skill-settings-body">
          <aside className="skill-library" aria-label="MCP server library">
            <div className="skill-library-heading">
              <div><span>Workspace</span><strong title={workspaceKey}>{workspaceLabel}</strong></div>
              <button type="button" onClick={newServer}><Plus size={15} /> New server</button>
            </div>
            {loading ? (
              <div className="skill-library-state" role="status"><LoaderCircle className="spin" size={18} /> Loading servers</div>
            ) : error && servers.length === 0 ? (
              <div className="skill-library-state skill-library-error" role="alert"><CircleOff size={18} /><strong>Servers unavailable</strong><span>{error}</span><button type="button" onClick={() => void load()}>Try again</button></div>
            ) : servers.length === 0 ? (
              <div className="skill-library-state"><PlugZap size={18} /><strong>No remote tools yet</strong><span>Add a Streamable HTTP or SSE MCP endpoint approved by your Fusion operator.</span></div>
            ) : (
              <div className="skill-library-list">
                {servers.map((server) => (
                  <button type="button" key={server.id} className={server.id === selectedId ? "active" : ""} aria-pressed={server.id === selectedId} onClick={() => choose(server)}>
                    <PlugZap size={16} aria-hidden="true" />
                    <span><strong>{server.name}</strong><small>{server.allowedToolNames.length} selected tools · {server.description || new URL(server.url).host}</small></span>
                    <em className={server.enabled ? "enabled" : ""}>{server.enabled ? "On" : "Off"}</em>
                  </button>
                ))}
              </div>
            )}
          </aside>

          <form className="skill-editor mcp-editor" onSubmit={(event) => { event.preventDefault(); void save(); }}>
            <div className="skill-editor-heading">
              <div><span>{selected ? "Edit server" : "New server"}</span><strong>{selected?.name ?? "Connect a remote capability"}</strong></div>
              <button type="button" role="switch" aria-checked={draft.enabled} className={draft.enabled ? "enabled" : ""} onClick={() => setDraft((current) => ({ ...current, enabled: !current.enabled }))}>
                <i aria-hidden="true"><Check size={12} /></i><span>{draft.enabled ? `Enabled for ${workspaceLabel}` : `Disabled for ${workspaceLabel}`}</span>
              </button>
            </div>

            <div className="mcp-field-grid">
              <label htmlFor="mcp-name"><span>Server ID</span><input id="mcp-name" autoComplete="off" spellCheck={false} value={draft.name} placeholder="project-tools" onChange={(event) => setDraft((current) => ({ ...current, name: event.target.value.toLowerCase().replace(/[^a-z0-9-]/g, "-").replace(/-+/g, "-") }))} /><small>Lowercase letters, numbers, and hyphens.</small></label>
              <label htmlFor="mcp-auth"><span>Authentication</span><select id="mcp-auth" value={draft.authType} onChange={(event) => setDraft((current) => ({ ...current, authType: event.target.value as McpAuthType, credential: "" }))}><option value="none">None</option><option value="bearer">Bearer token</option><option value="header">API-key header</option></select><small>Credentials are encrypted at rest and never returned to the browser.</small></label>
            </div>
            <label htmlFor="mcp-url"><span>Streamable HTTP or SSE endpoint</span><input id="mcp-url" autoComplete="url" spellCheck={false} value={draft.url} placeholder="https://tools.example.com/mcp" onChange={(event) => setDraft((current) => ({ ...current, url: event.target.value }))} /><small>The deployment operator must explicitly allow this host. Redirects are not followed.</small></label>
            <label htmlFor="mcp-description"><span>Description <em>optional</em></span><input id="mcp-description" value={draft.description} maxLength={400} placeholder="Repository and issue tools for this team" onChange={(event) => setDraft((current) => ({ ...current, description: event.target.value }))} /><small>Use a human-readable purpose; remote server text is treated as untrusted.</small></label>
            {draft.authType !== "none" && (
              <div className="mcp-field-grid">
                {draft.authType === "header" && <label htmlFor="mcp-header"><span>Header name</span><input id="mcp-header" autoComplete="off" spellCheck={false} value={draft.headerName} placeholder="x-api-key" onChange={(event) => setDraft((current) => ({ ...current, headerName: event.target.value.toLowerCase().replace(/[^a-z0-9-]/g, "") }))} /><small>Forwarded and transport headers are blocked.</small></label>}
                <label htmlFor="mcp-credential"><span>{draft.authType === "bearer" ? "Bearer token" : "API key"}</span><input id="mcp-credential" type="password" autoComplete="new-password" value={draft.credential} placeholder={selected?.hasCredential ? "Saved — enter only to replace" : "Required"} onChange={(event) => setDraft((current) => ({ ...current, credential: event.target.value }))} /><small>{selected?.hasCredential ? "Leave blank to keep the saved credential." : "Required before testing or saving."}</small></label>
              </div>
            )}

            <section className="mcp-tool-access" aria-labelledby="mcp-tool-access-title">
              <header>
                <div><Wrench size={16} /><span><strong id="mcp-tool-access-title">Tool access</strong><small>{draft.allowedToolNames.length} selected · annotations are advisory</small></span></div>
                <button type="button" disabled={!valid || discovering} onClick={() => void discover()}>{discovering ? <LoaderCircle className="spin" size={14} /> : <RefreshCw size={14} />}{discovering ? "Discovering" : tools.length ? "Refresh tools" : "Test & discover"}</button>
              </header>
              {tools.length > 0 ? (
                <div className="mcp-tool-list">
                  {tools.map((tool) => {
                    const checked = draft.allowedToolNames.includes(tool.name);
                    return <label key={tool.name} className={checked ? "selected" : ""}><input type="checkbox" checked={checked} onChange={() => toggleTool(tool.name)} /><span><strong>{tool.name}</strong><small>{tool.description}</small><em>{tool.destructive ? "Destructive" : tool.readOnly ? "Read-only" : "Unclassified"}</em></span></label>;
                  })}
                </div>
              ) : draft.allowedToolNames.length > 0 ? (
                <div className="mcp-selected-tools"><KeyRound size={15} /><span><strong>{draft.allowedToolNames.length} saved tools</strong><small>{draft.allowedToolNames.join(", ")}</small></span><button type="button" onClick={() => setDraft((current) => ({ ...current, allowedToolNames: [] }))}>Clear</button></div>
              ) : (
                <div className="mcp-tools-empty"><AlertTriangle size={16} /><span><strong>No tools selected</strong><small>The server cannot act in this workspace until you test it and explicitly select tools.</small></span></div>
              )}
            </section>

            <div className="skill-editor-status" aria-live="polite">{error ? <span role="alert" className="error">{error}</span> : <span>{status ?? (dirty ? "Unsaved changes" : selected ? "Server settings saved" : "Complete the connection fields, then test the server")}</span>}</div>
            <footer className="skill-editor-actions">
              {selected ? (deleteArmed ? <div className="skill-delete-confirm"><span>Delete this server and its credential permanently?</span><button type="button" onClick={() => { setDeleteArmed(false); setStatus(null); }}>Cancel</button><button type="button" className="danger" disabled={deleting} onClick={() => void remove()}>{deleting ? <LoaderCircle className="spin" size={14} /> : <Trash2 size={14} />} Delete</button></div> : <button type="button" className="skill-delete" onClick={() => void remove()}><Trash2 size={14} /> Delete server</button>) : <span />}
              <button type="submit" className="settings-save" disabled={!valid || !dirty || saving}>{saving ? <LoaderCircle className="spin" size={14} /> : <Save size={14} />}{saving ? "Saving" : selected ? "Save server" : "Create server"}</button>
            </footer>
          </form>
        </div>
      </SettingsPageFrame>
  );
}
