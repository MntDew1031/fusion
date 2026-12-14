"use client";

import { SettingsPageFrame } from "@/components/settings-page-frame";

import {
  AlertTriangle,
  ArrowLeft,
  Check,
  Copy,
  ExternalLink,
  FolderKanban,
  HardDrive,
  KeyRound,
  LoaderCircle,
  Network,
  Plus,
  RefreshCw,
  Server,
  ShieldCheck,
  Trash2,
  Wifi,
} from "lucide-react";
import { useEffect, useState } from "react";
import type { WorkspacePreference } from "@/lib/workspace-config";

type ServerConnection = {
  id: string;
  kind: "ssh";
  label: string;
  host: string;
  port: number;
  username: string;
  rootPath: string;
  authType: "password" | "privateKey";
  fingerprint: string;
};

type ConnectionDraft = {
  label: string;
  host: string;
  port: string;
  username: string;
  rootPath: string;
  authType: "password" | "privateKey";
  password: string;
  privateKey: string;
  passphrase: string;
};

type ConnectionTestStage = "route" | "ssh" | "workspace";
type SavedConnectionHealth = { state: "testing" | "online" | "offline"; detail?: string };

const EMPTY_CONNECTION: ConnectionDraft = {
  label: "",
  host: "",
  port: "22",
  username: "",
  rootPath: ".",
  authType: "privateKey",
  password: "",
  privateKey: "",
  passphrase: "",
};

export function WorkspaceSettings({
  value,
  serverAvailable,
  serverLabel,
  onClose,
  onSave,
}: {
  value: WorkspacePreference;
  serverAvailable: boolean;
  serverLabel: string;
  onClose: () => void;
  onSave: (value: WorkspacePreference, load: boolean) => Promise<void>;
}) {
  const [draft, setDraft] = useState(value);
  const [saving, setSaving] = useState(false);
  const [connections, setConnections] = useState<ServerConnection[]>([]);
  const [connectionHealth, setConnectionHealth] = useState<Record<string, SavedConnectionHealth>>({});
  const [loadingConnections, setLoadingConnections] = useState(true);
  const [addingConnection, setAddingConnection] = useState(false);
  const [connectionDraft, setConnectionDraft] = useState<ConnectionDraft>(EMPTY_CONNECTION);
  const [connectionError, setConnectionError] = useState<string | null>(null);
  const [connectionHint, setConnectionHint] = useState<string | null>(null);
  const [connectionErrorCode, setConnectionErrorCode] = useState<string | null>(null);
  const [connectionVaultUnreadable, setConnectionVaultUnreadable] = useState(false);
  const [confirmVaultArchive, setConfirmVaultArchive] = useState(false);
  const [connectionRecoveryNotice, setConnectionRecoveryNotice] = useState<string | null>(null);
  const [testingConnection, setTestingConnection] = useState(false);
  const [connectionTestStage, setConnectionTestStage] = useState<ConnectionTestStage | null>(null);
  const [testedConnection, setTestedConnection] = useState<{ fingerprint: string; rootPath: string; timing?: { tcpMs?: number; sshMs: number } } | null>(null);
  const [deployment, setDeployment] = useState<{
    gateway?: { enabled?: boolean; url?: string | null; implementation?: string };
    identity?: { enabled?: boolean; provider?: string };
  } | null>(null);

  useEffect(() => {
    Promise.all([
      fetch("/api/deployment", { cache: "no-store" }).then((response) => response.json()),
      fetch("/api/connections", { cache: "no-store" }).then(async (response) => ({
        status: response.status,
        payload: await response.json() as { connections?: ServerConnection[]; error?: string; code?: string },
      })),
    ]).then(([deploymentPayload, connectionPayload]) => {
      setDeployment(deploymentPayload);
      setConnections(Array.isArray(connectionPayload.payload.connections) ? connectionPayload.payload.connections : []);
      if (connectionPayload.payload.error) setConnectionError(connectionPayload.payload.error);
      if (connectionPayload.status === 409 && connectionPayload.payload.code === "connection-vault-unreadable") {
        setConnectionVaultUnreadable(true);
      }
    }).catch(() => setConnectionError("Connections could not be loaded."))
      .finally(() => setLoadingConnections(false));
  }, []);

  useEffect(() => {
    if (!testingConnection) return;
    const sshTimer = window.setTimeout(() => setConnectionTestStage("ssh"), 6_100);
    const workspaceTimer = window.setTimeout(() => setConnectionTestStage("workspace"), 7_200);
    return () => {
      window.clearTimeout(sshTimer);
      window.clearTimeout(workspaceTimer);
    };
  }, [testingConnection]);

  const invalidateConnectionTest = (change?: Partial<ConnectionDraft>) => {
    if (change) setConnectionDraft((current) => ({ ...current, ...change }));
    setTestedConnection(null);
    setConnectionError(null);
    setConnectionHint(null);
    setConnectionErrorCode(null);
  };

  const save = async () => {
    setSaving(true);
    try { await onSave(draft, draft.mode === "server"); } finally { setSaving(false); }
  };

  const connectionPayload = () => ({
    label: connectionDraft.label.trim(),
    host: connectionDraft.host.trim(),
    port: Number(connectionDraft.port),
    username: connectionDraft.username.trim(),
    rootPath: connectionDraft.rootPath.trim() || ".",
    authType: connectionDraft.authType,
    password: connectionDraft.authType === "password" ? connectionDraft.password : undefined,
    privateKey: connectionDraft.authType === "privateKey" ? connectionDraft.privateKey : undefined,
    passphrase: connectionDraft.authType === "privateKey" ? connectionDraft.passphrase || undefined : undefined,
  });

  const parsedPort = Number(connectionDraft.port);
  const connectionDraftReady = Boolean(
    connectionDraft.label.trim()
    && connectionDraft.host.trim()
    && Number.isInteger(parsedPort)
    && parsedPort >= 1
    && parsedPort <= 65_535
    && connectionDraft.username.trim()
    && connectionDraft.rootPath.trim()
    && (connectionDraft.authType === "password" ? connectionDraft.password : connectionDraft.privateKey.trim()),
  );

  const testConnection = async () => {
    if (!connectionDraftReady) {
      setConnectionError("Complete the required server and authentication fields.");
      setConnectionHint("Use a TCP port from 1–65535 and provide either an SSH password or private key.");
      setConnectionErrorCode("connection-details-incomplete");
      return;
    }
    setConnectionTestStage("route");
    setTestingConnection(true);
    setConnectionError(null);
    setConnectionHint(null);
    setConnectionErrorCode(null);
    setTestedConnection(null);
    try {
      const response = await fetch("/api/connections", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action: "test", connection: connectionPayload() }),
      });
      const payload = await response.json() as { fingerprint?: string; rootPath?: string; timing?: { tcpMs?: number; sshMs: number }; error?: string; hint?: string; code?: string };
      if (payload.hint) setConnectionHint(payload.hint);
      if (payload.code) setConnectionErrorCode(payload.code);
      if (!response.ok || !payload.fingerprint || !payload.rootPath) throw new Error(payload.error ?? "SSH connection test failed.");
      setTestedConnection({ fingerprint: payload.fingerprint, rootPath: payload.rootPath, timing: payload.timing });
    } catch (error) {
      setConnectionError(error instanceof Error ? error.message : "SSH connection test failed.");
    } finally {
      setTestingConnection(false);
      setConnectionTestStage(null);
    }
  };

  const trustAndSaveConnection = async () => {
    if (!testedConnection) return;
    setSaving(true);
    setConnectionError(null);
    setConnectionHint(null);
    setConnectionErrorCode(null);
    try {
      const response = await fetch("/api/connections", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action: "save", connection: { ...connectionPayload(), fingerprint: testedConnection.fingerprint } }),
      });
      const payload = await response.json() as { connection?: ServerConnection; error?: string; hint?: string; code?: string };
      if (payload.hint) setConnectionHint(payload.hint);
      if (payload.code) setConnectionErrorCode(payload.code);
      if (!response.ok || !payload.connection) throw new Error(payload.error ?? "Connection could not be saved.");
      setConnections((current) => [...current, payload.connection!]);
      await onSave({ mode: "server", connectionId: payload.connection.id, label: payload.connection.label }, true);
    } catch (error) {
      setConnectionError(error instanceof Error ? error.message : "Connection could not be saved.");
    } finally {
      setSaving(false);
    }
  };

  const deleteConnection = async (connection: ServerConnection) => {
    setConnectionError(null);
    try {
      const response = await fetch("/api/connections", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action: "delete", connectionId: connection.id }),
      });
      const payload = await response.json() as { error?: string };
      if (!response.ok) throw new Error(payload.error ?? "Connection could not be removed.");
      setConnections((current) => current.filter((candidate) => candidate.id !== connection.id));
      if (draft.connectionId === connection.id) setDraft({ mode: "browser" });
    } catch (error) {
      setConnectionError(error instanceof Error ? error.message : "Connection could not be removed.");
    }
  };

  const testSavedConnection = async (connection: ServerConnection) => {
    setConnectionHealth((current) => ({ ...current, [connection.id]: { state: "testing" } }));
    try {
      const response = await fetch("/api/connections", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action: "health", connectionId: connection.id }),
      });
      const payload = await response.json() as { timing?: { tcpMs?: number; sshMs: number }; error?: string; hint?: string };
      if (!response.ok) throw new Error(payload.hint ?? payload.error ?? "Connection health check failed.");
      const latency = payload.timing ? payload.timing.sshMs + (payload.timing.tcpMs ?? 0) : null;
      setConnectionHealth((current) => ({ ...current, [connection.id]: { state: "online", detail: latency === null ? "Reachable" : `${latency} ms` } }));
    } catch (error) {
      setConnectionHealth((current) => ({ ...current, [connection.id]: { state: "offline", detail: error instanceof Error ? error.message : "Connection unavailable" } }));
    }
  };

  const recoverConnectionVault = async () => {
    if (!confirmVaultArchive) {
      setConfirmVaultArchive(true);
      return;
    }
    setSaving(true);
    try {
      const response = await fetch("/api/connections", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action: "archive-unreadable" }),
      });
      const payload = await response.json() as { error?: string };
      if (!response.ok) throw new Error(payload.error ?? "The old connection vault could not be archived.");
      setConnectionVaultUnreadable(false);
      setConfirmVaultArchive(false);
      setConnectionError(null);
      setConnectionErrorCode(null);
      setConnectionHint(null);
      setConnections([]);
      setConnectionDraft(EMPTY_CONNECTION);
      setAddingConnection(true);
      setConnectionRecoveryNotice("Old encrypted vault archived. Paste your existing SSH key to create the new connection.");
    } catch (error) {
      setConnectionError(error instanceof Error ? error.message : "The old connection vault could not be archived.");
    } finally {
      setSaving(false);
    }
  };

  const copyFingerprint = async () => {
    if (testedConnection) await navigator.clipboard.writeText(testedConnection.fingerprint);
  };

  return (
    <SettingsPageFrame className="workspace-settings">
        <header className="settings-header"><div><span className="settings-kicker">Code source</span><h2 id="workspace-connections-title">Workspaces & servers</h2></div></header>

        {addingConnection ? (
          <div className="ssh-connection-setup">
            <button className="connection-back" type="button" onClick={() => { setAddingConnection(false); invalidateConnectionTest(); }}><ArrowLeft size={14} /> All workspaces</button>
            {connectionRecoveryNotice && <div className="connection-recovery-success" role="status"><Check size={16} /><span>{connectionRecoveryNotice}</span></div>}
            <div className="connection-setup-heading"><span><Server size={19} /></span><div><strong>Add SSH server</strong><p>Connect Fusion’s file explorer and direct terminal to a directory on another machine.</p></div></div>
            <ol className="connection-steps" aria-label="SSH connection setup progress">
              <li className={testingConnection || testedConnection ? "complete" : "active"}><span>1</span><div><strong>Server details</strong><small>Host and credentials</small></div></li>
              <li className={testedConnection ? "complete" : testingConnection ? "active" : ""}><span>2</span><div><strong>Verify route</strong><small>Network and SSH</small></div></li>
              <li className={testedConnection ? "active" : ""}><span>3</span><div><strong>Trust host</strong><small>Pin fingerprint</small></div></li>
            </ol>
            <div className="ssh-form-grid">
              <label className="wide"><span>Connection label</span><input required value={connectionDraft.label} onChange={(event) => invalidateConnectionTest({ label: event.target.value })} placeholder="example-compute-5 development" /></label>
              <label className="wide"><span>Host or IP address</span><input required value={connectionDraft.host} onChange={(event) => invalidateConnectionTest({ host: event.target.value })} placeholder="192.0.2.105" autoCapitalize="none" autoCorrect="off" /></label>
              <label><span>SSH port</span><input required inputMode="numeric" min={1} max={65_535} value={connectionDraft.port} onChange={(event) => invalidateConnectionTest({ port: event.target.value })} /></label>
              <label><span>Username</span><input required value={connectionDraft.username} onChange={(event) => invalidateConnectionTest({ username: event.target.value })} placeholder="example" autoCapitalize="none" /></label>
              <label className="wide"><span>Workspace directory</span><input required value={connectionDraft.rootPath} onChange={(event) => invalidateConnectionTest({ rootPath: event.target.value })} placeholder="/srv/projects/my-app" autoCapitalize="none" /></label>
            </div>
            <fieldset className="ssh-auth-method">
              <legend>Authentication</legend>
              <div><button type="button" className={connectionDraft.authType === "privateKey" ? "active" : ""} onClick={() => invalidateConnectionTest({ authType: "privateKey" })}><KeyRound size={15} /> Private key</button><button type="button" className={connectionDraft.authType === "password" ? "active" : ""} onClick={() => invalidateConnectionTest({ authType: "password" })}><ShieldCheck size={15} /> Password</button></div>
              {connectionDraft.authType === "privateKey" ? <>
                <label><span>Private key</span><textarea required value={connectionDraft.privateKey} onChange={(event) => invalidateConnectionTest({ privateKey: event.target.value })} placeholder="-----BEGIN OPENSSH PRIVATE KEY-----" spellCheck={false} /></label>
                <label><span>Key passphrase <small>optional</small></span><input type="password" value={connectionDraft.passphrase} onChange={(event) => invalidateConnectionTest({ passphrase: event.target.value })} autoComplete="new-password" /></label>
              </> : <label><span>SSH password</span><input required type="password" value={connectionDraft.password} onChange={(event) => invalidateConnectionTest({ password: event.target.value })} autoComplete="new-password" /></label>}
            </fieldset>
            <div className="credential-security-note"><ShieldCheck size={16} /><p>Credentials are sent only to this Fusion origin and encrypted at rest with AES-256-GCM. Move Fusion to HTTPS before using this outside a trusted LAN.</p></div>
            {testingConnection && <div className="connection-test-progress" role="status" aria-live="polite"><LoaderCircle className="spin" size={16} /><div><strong>{connectionTestStage === "workspace" ? "Validating workspace" : connectionTestStage === "ssh" ? "Negotiating SSH" : "Opening network route"}</strong><small>Fusion is testing this from the deployed runtime, not your browser.</small></div></div>}
            {connectionError && <div className="connection-inline-error" role="alert"><AlertTriangle size={16} /><div><strong>{connectionError}</strong>{connectionHint && <p>{connectionHint}</p>}{connectionErrorCode && <code>{connectionErrorCode}</code>}</div></div>}
            {testedConnection && <div className="host-trust-card"><div><Wifi size={17} /><span><strong>Server reached</strong><small>Resolved workspace: {testedConnection.rootPath}{testedConnection.timing ? ` · ${testedConnection.timing.sshMs + (testedConnection.timing.tcpMs ?? 0)} ms` : ""}</small></span></div><p>Confirm this SHA-256 host fingerprint before trusting the server.</p><code>{testedConnection.fingerprint}</code><button type="button" onClick={() => void copyFingerprint()}><Copy size={13} /> Copy fingerprint</button></div>}
            <footer className="settings-footer"><span>{testedConnection ? "The host key is pinned when you save." : connectionDraftReady ? "Ready to test from the Fusion runtime." : "Complete the required fields to test."}</span><button className="settings-cancel" onClick={() => setAddingConnection(false)}>Cancel</button>{testedConnection ? <button className="settings-save" onClick={() => void trustAndSaveConnection()} disabled={saving}>{saving && <LoaderCircle className="spin" size={14} />} Trust host & connect</button> : <button className="settings-save" onClick={() => void testConnection()} disabled={testingConnection || !connectionDraftReady}>{testingConnection && <LoaderCircle className="spin" size={14} />} {testingConnection ? "Testing…" : "Test connection"}</button>}</footer>
          </div>
        ) : <>
          <div className="workspace-source-list">
            <button className={draft.mode === "browser" ? "active" : ""} onClick={() => setDraft({ mode: "browser" })}><span className="workspace-source-icon"><HardDrive size={19} /></span><span><strong>Browser workspace</strong><small>Private virtual project saved in this browser</small></span>{draft.mode === "browser" && <Check size={16} />}</button>
            {serverAvailable && <button className={draft.mode === "server" && (!draft.connectionId || draft.connectionId === "mounted") ? "active" : ""} onClick={() => setDraft({ mode: "server", connectionId: "mounted", label: value.connectionId === "mounted" ? value.label : serverLabel })}><span className="workspace-source-icon"><FolderKanban size={19} /></span><span><strong>{value.connectionId === "mounted" ? value.label ?? serverLabel : serverLabel}</strong><small>Storage mounted into this Fusion deployment</small></span>{draft.mode === "server" && (!draft.connectionId || draft.connectionId === "mounted") && <Check size={16} />}</button>}
            {loadingConnections && <div className="connection-loading"><LoaderCircle className="spin" size={16} /> Loading saved servers…</div>}
            {connectionVaultUnreadable && <div className="connection-recovery-card" role="alert"><AlertTriangle size={18} /><div><strong>Saved server vault needs recovery</strong><p>The previous encryption key is no longer available. Archive the unreadable record, then enroll the server again with your existing SSH key. The encrypted record is retained as a backup.</p><button type="button" onClick={() => void recoverConnectionVault()} disabled={saving}>{saving && <LoaderCircle className="spin" size={14} />}{confirmVaultArchive ? "Confirm archive & start fresh" : "Archive old vault & reconnect"}</button>{confirmVaultArchive && <button type="button" className="settings-cancel" onClick={() => setConfirmVaultArchive(false)}>Keep old vault</button>}</div></div>}
            {connections.map((connection) => {
              const health = connectionHealth[connection.id];
              return <div key={connection.id} className={`workspace-source-row ${draft.mode === "server" && draft.connectionId === connection.id ? "active" : ""}`}><button className="workspace-source-main" type="button" onClick={() => setDraft({ mode: "server", connectionId: connection.id, label: connection.label })}><span className={`workspace-source-icon remote ${health?.state ?? "unknown"}`}><Server size={19} /></span><span><strong>{connection.label}</strong><small>{connection.username}@{connection.host}:{connection.port} · {connection.rootPath}</small>{health && <em className={`saved-connection-health ${health.state}`}><i />{health.state === "testing" ? "Testing from Fusion…" : health.state === "online" ? `Online${health.detail ? ` · ${health.detail}` : ""}` : `Offline${health.detail ? ` · ${health.detail}` : ""}`}</em>}</span>{draft.mode === "server" && draft.connectionId === connection.id && <Check size={16} />}</button><span className="connection-row-actions"><button type="button" aria-label={`Test ${connection.label}`} title={`Test ${connection.label}`} onClick={() => void testSavedConnection(connection)} disabled={health?.state === "testing"}><RefreshCw className={health?.state === "testing" ? "spin" : ""} size={14} /></button><button className="connection-delete" type="button" aria-label={`Remove ${connection.label}`} title={`Remove ${connection.label}`} onClick={() => void deleteConnection(connection)}><Trash2 size={14} /></button></span></div>;
            })}
            <button className="add-server-source" type="button" disabled={connectionVaultUnreadable} onClick={() => { setAddingConnection(true); setConnectionDraft(EMPTY_CONNECTION); invalidateConnectionTest(); }}><span className="workspace-source-icon"><Plus size={19} /></span><span><strong>Add SSH server</strong><small>{connectionVaultUnreadable ? "Recover the saved connection vault first" : "Use remote files and a direct terminal"}</small></span></button>
          </div>
          {draft.mode === "server" && (!draft.connectionId || draft.connectionId === "mounted") && serverAvailable && <div className="workspace-connection-form"><label><span>Connection label</span><input value={draft.label ?? serverLabel} onChange={(event) => setDraft({ mode: "server", connectionId: "mounted", label: event.target.value })} placeholder="Development server" /></label><div className="workspace-mounted-target"><span>Mounted target</span><code>{serverLabel}</code><em>Available</em></div></div>}
          {connectionError && <div className="connection-inline-error workspace-list-error" role="alert"><AlertTriangle size={15} />{connectionError}</div>}
          <div className="workspace-security-note"><FolderKanban size={18} /><div><strong>Choose only the context you need</strong><p>Browser files stay local to this browser. Deployment mounts use Kubernetes storage. SSH servers use SFTP for the explorer and an approval-free direct terminal for your own commands; AI-initiated commands remain approval-gated.</p></div></div>
          <div className="connection-infrastructure">
            <div className="infrastructure-card"><Network size={18} /><div><span className="settings-kicker">Traffic gateway</span><strong>{deployment?.gateway?.implementation ?? "Envoy Gateway"}</strong><p>{deployment?.gateway?.enabled ? "Active. Envoy routes LAN traffic to Fusion." : "No gateway URL was supplied to this deployment."}</p>{deployment?.gateway?.url && <a href={deployment.gateway.url} target="_blank" rel="noreferrer">{deployment.gateway.url}<ExternalLink size={12} /></a>}</div></div>
            <div className="infrastructure-card"><ShieldCheck size={18} /><div><span className="settings-kicker">Identity</span><strong>{deployment?.identity?.provider ?? "WorkOS AuthKit"}</strong><p>{deployment?.identity?.enabled ? "Enabled. Saved SSH connections are isolated by WorkOS user." : "Optional and currently disabled."}</p></div></div>
          </div>
          <footer className="settings-footer"><span /><button className="settings-cancel" onClick={onClose}>Cancel</button><button className="settings-save" onClick={() => void save()} disabled={saving || (draft.mode === "server" && ((!draft.connectionId || draft.connectionId === "mounted") && (!serverAvailable || !draft.label?.trim())))}>{saving && <LoaderCircle className="spin" size={14} />} {draft.mode === "server" ? "Open workspace" : "Use browser workspace"}</button></footer>
        </>}
      </SettingsPageFrame>
  );
}
