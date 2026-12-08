"use client";

import { LoaderCircle, Server } from "lucide-react";
import { useEffect, useRef, useState } from "react";
import {
  disconnectWebNode,
  pairedServers,
  pairWebNode,
  renameWebNode,
  storageKey,
  WebNodePairingError,
  type PairedServerRow,
} from "@/lib/web-node-pairing";
import styles from "./connected-servers-settings.module.css";

const statusLabel = { paired: "Paired", unavailable: "Unavailable", revoked: "Not paired" };

type Edit = { action: "add" } | { action: "rename" | "disconnect"; row: PairedServerRow };

export function WebNodePairingSettings({ scope, startAdding = false }: { scope: string; startAdding?: boolean }) {
  const [rows, setRows] = useState<PairedServerRow[]>([]);
  const [edit, setEdit] = useState<Edit | null>(startAdding ? { action: "add" } : null);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState("");
  const [notice, setNotice] = useState("");
  const [sessionValid, setSessionValid] = useState(true);
  const [revision, setRevision] = useState(0);
  const submitInProgress = useRef(false);
  const code = useRef<HTMLInputElement>(null);
  const opener = useRef<HTMLButtonElement>(null);
  const addButton = useRef<HTMLButtonElement>(null);
  const firstField = useRef<HTMLInputElement>(null);
  const cancelButton = useRef<HTMLButtonElement>(null);
  const pairResult = useRef<HTMLParagraphElement>(null);

  useEffect(() => {
    const refresh = () => setRevision((current) => current + 1);
    const onStorage = (event: StorageEvent) => {
      if (event.key === null || event.key === storageKey(scope)) refresh();
    };
    const onVisible = () => {
      if (document.visibilityState === "visible") refresh();
    };
    window.addEventListener("storage", onStorage);
    window.addEventListener("focus", refresh);
    window.addEventListener("pageshow", refresh);
    document.addEventListener("visibilitychange", onVisible);
    return () => {
      window.removeEventListener("storage", onStorage);
      window.removeEventListener("focus", refresh);
      window.removeEventListener("pageshow", refresh);
      document.removeEventListener("visibilitychange", onVisible);
    };
  }, [scope]);

  const mounted = useRef(false);
  useEffect(() => {
    mounted.current = true;
    return () => { mounted.current = false; };
  }, []);

  useEffect(() => {
    if (!sessionValid) return;
    let active = true;
    void pairedServers(scope).then((servers) => {
      if (active && !submitInProgress.current) setRows(servers);
    }).catch((error: unknown) => {
      if (!active || submitInProgress.current) return;
      if (error instanceof WebNodePairingError && error.reason === "session") {
        setSessionValid(false);
        setRows([]);
        setEdit((current) => current?.action === "add" ? current : null);
      }
      setError((current) => current || (error instanceof WebNodePairingError ? error.message : "Could not check paired servers. Try again."));
    });
    return () => { active = false; };
  }, [revision, scope, sessionValid]);

  useEffect(() => {
    if (edit?.action === "disconnect") cancelButton.current?.focus();
    else if (edit) firstField.current?.focus();
  }, [edit]);

  useEffect(() => {
    if (error || notice) pairResult.current?.scrollIntoView({ block: "nearest" });
  }, [error, notice]);

  function closeEdit() {
    setEdit(null);
    requestAnimationFrame(() => {
      const target = opener.current?.isConnected ? opener.current : addButton.current;
      target?.focus({ preventScroll: true });
    });
  }

  function beginEdit(next: Edit, button: HTMLButtonElement) {
    opener.current = button;
    setError("");
    setNotice("");
    setEdit(next);
  }

  async function run(action: () => Promise<void | PairedServerRow>, success = "") {
    if (submitInProgress.current) return;
    submitInProgress.current = true;
    setSaving(true);
    setError("");
    setNotice("");
    try {
      const paired = await action();
      if (!mounted.current) return;
      if (paired) {
        setRows((current) => [...current.filter((row) => row.origin !== paired.origin), paired]);
        if (paired.status !== "paired") {
          setError(paired.status === "revoked" ? "Pairing was revoked on the server." : new WebNodePairingError("unconfirmed").message);
          return;
        }
        setNotice(`Paired with ${paired.label}.`);
        closeEdit();
        return;
      }
      if (edit?.action === "disconnect") {
        const id = edit.row.id;
        setRows((current) => current.filter((row) => row.id !== id));
      }
      setNotice(success);
      setRevision((current) => current + 1);
      closeEdit();
    } catch (error) {
      if (!mounted.current) return;
      if (error instanceof WebNodePairingError && error.reason === "session") {
        setSessionValid(false);
        setRows([]);
        if (edit?.action !== "add") setEdit(null);
      }
      if (error instanceof WebNodePairingError && (error.reason === "duplicate" || error.reason === "changed")) {
        setRevision((current) => current + 1);
        if (edit?.action !== "add") closeEdit();
      }
      setError(error instanceof WebNodePairingError ? error.message : "The change could not be saved. Try again.");
    } finally {
      submitInProgress.current = false;
      if (mounted.current) setSaving(false);
    }
  }

  return <section className={styles.pairing}>
    {notice && <p ref={pairResult} role="status" className={styles.message}>{notice}</p>}
    {!!rows.length && <ul className={styles.rows} role="list" aria-label="Paired servers">
      {rows.map((row) => <li key={row.id} className={styles.row}>
        <div className={styles.summary}>
          <Server size={19} aria-hidden="true" />
          <div>
            <strong>{row.label}</strong>
            <p>{row.origin}</p>
            <p>{statusLabel[row.status]}</p>
            {row.status === "revoked" && <p>Pairing was revoked on the server.</p>}
          </div>
        </div>
        <div className={styles.actions}>
          <button type="button" className={styles.button} disabled={saving} onClick={(event) => beginEdit({ action: "rename", row }, event.currentTarget)}>Rename</button>
          <button type="button" className={styles.button} disabled={saving} onClick={(event) => beginEdit({ action: "disconnect", row }, event.currentTarget)}>Disconnect</button>
        </div>
        {edit?.action === "rename" && edit.row.id === row.id && <form className={styles.editor} onSubmit={(event) => {
          event.preventDefault();
          const value = String(new FormData(event.currentTarget).get("label") ?? "");
          void run(() => renameWebNode(scope, row.id, value), "Display name updated.");
        }}>
          <label>Display name <input ref={firstField} name="label" defaultValue={row.label} maxLength={80} required disabled={saving} /></label>
          <button type="submit" className={styles.button} disabled={saving}>Save name</button>
          <button type="button" className={styles.button} disabled={saving} onClick={closeEdit}>Cancel</button>
        </form>}
        {edit?.action === "disconnect" && edit.row.id === row.id && <div className={styles.editor} role="group" aria-label={`Disconnect ${row.label}`}>
          <p>{row.status === "revoked" ? `Remove ${row.label} from this browser?` : `Revoke this browser’s pairing with ${row.label}?`}</p>
          <button type="button" ref={cancelButton} className={styles.button} disabled={saving} onClick={closeEdit}>Cancel</button>
          <button type="button" className={styles.button} disabled={saving} onClick={() => void run(() => disconnectWebNode(scope, row.id), "Server disconnected.")}>Confirm disconnect</button>
        </div>}
      </li>)}
    </ul>}
    {rows.length === 0 && edit?.action !== "add" && <p>No servers paired yet. Add one with its address and six-character code.</p>}
    {sessionValid && edit?.action !== "add" && <button ref={addButton} type="button" className={styles.button} disabled={saving} onClick={(event) => beginEdit({ action: "add" }, event.currentTarget)}>Add server</button>}
    {edit?.action === "add" && <form className={`${styles.editor} ${styles.pairForm}`} aria-label="Pair a control node" method="post" noValidate onSubmit={(event) => {
      event.preventDefault();
      if (!sessionValid || submitInProgress.current) return;
      const address = firstField.current?.value ?? "";
      const value = code.current?.value ?? "";
      if (code.current) code.current.value = "";
      firstField.current?.blur();
      code.current?.blur();
      void run(() => pairWebNode(scope, address, value));
    }}>
      <p>Use the server address and pairing code from the node’s owner CLI.</p>
      <label>Server address <input ref={firstField} placeholder="https://machine.tailnet.ts.net" autoCapitalize="none" spellCheck={false} maxLength={160} required disabled={saving} /></label>
      <label>Pairing code <input ref={code} type="text" autoComplete="one-time-code" autoCapitalize="characters" inputMode="text" placeholder="ABC123" spellCheck={false} maxLength={7} required disabled={saving} /></label>
      <div className={styles.pairActions}>
        <button type="submit" className={styles.button} disabled={saving || !sessionValid} aria-busy={saving}>
          {saving && <LoaderCircle size={16} className="spin" aria-hidden="true" />}
          {saving ? "Pairing…" : "Pair server"}
        </button>
        <button type="button" className={styles.button} disabled={saving} onClick={closeEdit}>Cancel</button>
      </div>
      {error && <p ref={pairResult} role="alert" className={styles.message}>{error}</p>}
    </form>}
    {error && edit?.action !== "add" && <p role="alert" className={styles.message}>{error}</p>}
  </section>;
}
