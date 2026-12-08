"use client";

import { Archive, HardDrive, Laptop, Server } from "lucide-react";
import { useEffect, useRef, useState } from "react";
import { WebNodePairingSettings } from "@/components/web-node-pairing-settings";
import type { ConnectedServersPayload } from "@/lib/connected-servers-types";
import styles from "./connected-servers-settings.module.css";

type ServerAction = "archive" | "restore" | "disconnect" | "default" | "rename" | "delete";

function countLabel(count: number, unit: string) {
  return `${count.toLocaleString()} ${unit}${count === 1 ? "" : "s"}`;
}

export function ConnectedServersSettings({ workspaceKey, serverSelection, startAddingServer = false, onAddServer }: {
  workspaceKey: string;
  serverSelection?: string;
  startAddingServer?: boolean;
  onAddServer: () => void;
}) {
  const [data, setData] = useState<ConnectedServersPayload | null>(null);
  const [error, setError] = useState("");
  const [notice, setNotice] = useState("");
  const [retry, setRetry] = useState(0);
  const [saving, setSaving] = useState(false);
  const [edit, setEdit] = useState<{ id: string; action: "rename" | "disconnect" | "delete"; deleteState?: string } | null>(null);
  const [label, setLabel] = useState("");
  const editOpener = useRef<HTMLButtonElement>(null);
  const renameInput = useRef<HTMLInputElement>(null);
  const cancelButton = useRef<HTMLButtonElement>(null);
  const defaultSelect = useRef<HTMLSelectElement>(null);

  useEffect(() => {
    const controller = new AbortController();
    const query = serverSelection ? `server=${encodeURIComponent(serverSelection)}` : `workspaceKey=${encodeURIComponent(workspaceKey)}`;
    void fetch(`/api/connected-servers?${query}`, { cache: "no-store", signal: controller.signal })
      .then(async (response) => {
        if (!response.ok) throw new Error();
        setData(await response.json() as ConnectedServersPayload);
      })
      .catch(() => {
        if (!controller.signal.aborted) setError("Connected servers could not be loaded.");
      });
    return () => controller.abort();
  }, [retry, serverSelection, workspaceKey]);

  useEffect(() => {
    if (edit?.action === "rename" || edit?.action === "delete") renameInput.current?.focus();
    if (edit?.action === "disconnect") cancelButton.current?.focus();
  }, [edit]);

  const closeEdit = () => {
    setEdit(null);
    const opener = editOpener.current;
    requestAnimationFrame(() => {
      if (opener?.isConnected) opener.focus();
      else defaultSelect.current?.focus();
    });
  };

  const update = async (action: ServerAction, id: string, name?: string) => {
    setError("");
    setNotice("");
    setSaving(true);
    try {
      const response = await fetch("/api/connected-servers", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action, id, ...(serverSelection ? { server: serverSelection } : { workspaceKey }), ...(name ? { label: name } : {}),
          ...(action === "delete" && { confirmation: label, expectedState: edit?.deleteState }) }),
      });
      const payload = await response.json() as ConnectedServersPayload & { error?: string };
      if (!response.ok) {
        setError(payload.error ?? "The change could not be saved.");
        if (action === "delete") { closeEdit(); setRetry((count) => count + 1); }
        return;
      }
      setData(payload);
      setNotice({
        archive: "Workspace archived. Its notes are kept.",
        restore: "Workspace restored.",
        disconnect: "Server disconnected. Its notes are kept in the archived workspace.",
        default: "Agent default folder updated.",
        rename: "Display name updated.",
        delete: "Archived workspace permanently deleted. Chats are kept.",
      }[action]);
      if (edit) closeEdit();
      window.dispatchEvent(new CustomEvent("fusion:memory-vault-updated", { detail: "connected-servers" }));
    } catch {
      setError("The change could not be saved.");
    } finally {
      setSaving(false);
    }
  };

  const exportNotes = async (id: string) => {
    setError("");
    setSaving(true);
    try {
      const response = await fetch("/api/connected-servers", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ action: "export", id }) });
      if (!response.ok) throw new Error();
      const url = URL.createObjectURL(await response.blob());
      const link = document.createElement("a");
      link.href = url;
      link.download = "fusion-workspace-notes.json";
      link.click();
      setTimeout(() => URL.revokeObjectURL(url), 1_000);
      setNotice("Notes export downloaded. Check the file before deleting this workspace.");
    } catch { setError("Notes could not be exported. The workspace has not been deleted."); }
    finally { setSaving(false); }
  };

  const beginEdit = (opener: HTMLButtonElement, server: ConnectedServersPayload["servers"][number], action: "rename" | "disconnect" | "delete") => {
    editOpener.current = opener;
    setError("");
    setLabel(action === "delete" ? "" : server.renameLabel ?? server.label);
    setEdit({ id: server.id, action, deleteState: server.deleteState });
  };

  return <div className={`settings-hub-body ${styles.body}`}>
    {error && <p className={styles.message} role="alert">{error}</p>}
    {!data && (error ? <button type="button" className={styles.button} onClick={() => { setError(""); setRetry((count) => count + 1); }}>Try again</button> : <p role="status">Loading servers…</p>)}
    {data && <>
      {data.connectionsUnavailable && <p className={styles.message} role="status">Saved server connections could not be read. Their memory workspaces are still available.</p>}
      <ul className={styles.rows} role="list" aria-label="Server locations">
        {data.servers.map((server) => {
          const local = server.kind === "local";
          const ssh = server.kind === "ssh";
          const status = server.archived ? "Archived"
            : server.status === "connected" ? "Connected"
              : server.status === "unavailable" ? "Can’t connect" : server.statusReason ?? "Not checked";
          const Icon = local ? HardDrive : ssh ? Server : Archive;
          return <li key={server.id} className={styles.row}>
            <div className={styles.summary}>
              <Icon size={19} aria-hidden="true" />
              <div>
                <strong>{local ? "This server" : server.label}</strong>
                {local && <p>{server.host ?? server.label}</p>}
                {server.host && !local && <p>{server.host}</p>}
                {local && <p>Memory is stored in the server vault.</p>}
                {ssh && <p>{status}{!server.archived && server.status === "unavailable" && server.statusReason && <> · {server.statusReason}</>}</p>}
                {!local && !ssh && <p>{server.archived ? "Archived workspace" : "Restored memory workspace"}</p>}
              </div>
            </div>
            <div className={styles.counts}>
              <span>{countLabel(server.memoryCount, "note")}</span>
              {server.chatCount !== undefined && <span>{countLabel(server.chatCount, "chat")}</span>}
            </div>
            {!local && <div className={styles.actions}>
              <button type="button" className={styles.button} disabled={saving} onClick={(event) => beginEdit(event.currentTarget, server, "rename")}>Rename</button>
              <button type="button" className={styles.button} disabled={saving} onClick={() => void update(server.archived ? "restore" : "archive", server.id)}>{server.archived ? "Restore" : "Archive"}</button>
              {server.canDisconnect && <button type="button" className={styles.button} disabled={saving} onClick={(event) => beginEdit(event.currentTarget, server, "disconnect")}>Disconnect</button>}
              {server.deleteState && <button type="button" className={styles.button} disabled={saving} onClick={(event) => beginEdit(event.currentTarget, server, "delete")}>Delete permanently</button>}
            </div>}
            {edit?.id === server.id && (edit.action === "rename" ? <form className={styles.editor} onSubmit={(event) => { event.preventDefault(); void update("rename", server.id, label.trim()); }}>
              <label>Display name <input ref={renameInput} value={label} onChange={(event) => setLabel(event.target.value)} maxLength={80} required disabled={saving} /></label>
              <button type="submit" className={styles.button} disabled={saving || !label.trim()}>Save name</button>
              <button type="button" className={styles.button} disabled={saving} onClick={closeEdit}>Cancel</button>
            </form> : edit.action === "delete" ? <form className={styles.editor} aria-label={`Delete ${server.label}`} onSubmit={(event) => { event.preventDefault(); if (label === "DELETE") void update("delete", server.id); }}>
              <p>Permanently delete {server.label}, its notes, saved note versions, and workspace settings? Chats are kept. Deleting this workspace can make an earlier vault move impossible to undo. This deletion cannot be undone.</p>
              <button type="button" className={styles.button} disabled={saving} onClick={() => void exportNotes(server.id)}>Export notes first</button>
              <label>Type DELETE to confirm <input ref={renameInput} value={label} onChange={(event) => setLabel(event.target.value)} autoComplete="off" disabled={saving} /></label>
              <button type="button" className={styles.button} disabled={saving} onClick={closeEdit}>Cancel</button>
              <button type="submit" className={styles.button} disabled={saving || label !== "DELETE"}>Confirm permanent deletion</button>
            </form> : <div className={styles.editor} role="group" aria-label={`Disconnect ${server.label}`}>
              <p>Disconnect {server.label}? This removes the connection. Your notes are kept in an archived workspace.</p>
              <button type="button" ref={cancelButton} className={styles.button} disabled={saving} onClick={closeEdit}>Cancel</button>
              <button type="button" className={styles.button} disabled={saving} onClick={() => void update("disconnect", server.id)}>Confirm disconnect</button>
            </div>)}
          </li>;
        })}
        {data.notAssignedChatCount !== undefined && <li className={styles.row}>
          <div className={styles.summary}><div><strong>Not assigned</strong></div></div>
          <div className={styles.counts}><span>{countLabel(data.notAssignedChatCount, "chat")}</span></div>
        </li>}
        <li className={styles.row}>
          <div className={styles.summary}>
            <Laptop size={19} aria-hidden="true" />
            <div><strong>Fusion Mac app</strong><p>{data.chatSyncEnabled ? "Chats sync with the Fusion Mac app, and notes stay on this server." : "Notes stay on this server."}</p></div>
          </div>
        </li>
      </ul>
      {data.pairingScope && <WebNodePairingSettings key={data.pairingScope} scope={data.pairingScope} startAdding={startAddingServer} />}
      <div className={styles.footer}>
        {serverSelection === "all" ? <p>Select a server to change its default folder.</p> : <label className={styles.default}>
          <span>Agent writes notes to</span>
          <select ref={defaultSelect} value={data.defaultWorkspaceId ?? ""} disabled={saving} onChange={(event) => void update("default", event.target.value)}>
            {data.defaultWorkspaceId === null && <option value="" disabled>{data.defaultWorkspaceLabel}</option>}
            {data.servers.filter(({ id }) => !serverSelection || id === serverSelection).map((server) => <option value={server.id} key={server.id}>{server.kind === "local" && serverSelection ? "This server" : server.label}</option>)}
            {Boolean(data.defaultFolderOptions?.length) && <optgroup label="Folders">
              {data.defaultFolderOptions?.map((folder) => <option value={folder.id} key={folder.id}>{folder.label}</option>)}
            </optgroup>}
          </select>
        </label>}
        {data.canAddServer && <button type="button" className={styles.button} onClick={onAddServer}>Add SSH host</button>}
      </div>
      <div role="status" className={styles.notice}>{notice}</div>
    </>}
  </div>;
}
