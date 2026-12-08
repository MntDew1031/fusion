"use client";

import { FilePlus2, FolderPlus, Pencil, Trash2, X } from "lucide-react";
import {
  forwardRef,
  useCallback,
  useEffect,
  useImperativeHandle,
  useState,
} from "react";
import type { WorkspaceTreeSelection } from "@/components/workspace/ide-workspace-utils";

type WorkspaceFileDialog =
  | { kind: "create-file"; initialPath: string }
  | { kind: "create-folder"; initialPath: string }
  | { kind: "rename"; target: WorkspaceTreeSelection }
  | { kind: "delete"; target: WorkspaceTreeSelection };

export interface WorkspaceFileDialogHostHandle {
  openCreateFile(initialPath: string): void;
  openCreateFolder(initialPath: string): void;
  openRename(target: WorkspaceTreeSelection): void;
  openDelete(target: WorkspaceTreeSelection): void;
  close(): void;
}

interface WorkspaceFileDialogHostProps {
  onCreateFile(path: string): Promise<string | null>;
  onCreateFolder(path: string): Promise<string | null>;
  onRename(target: WorkspaceTreeSelection, destination: string): Promise<string | null>;
  onDelete(target: WorkspaceTreeSelection): Promise<string | null>;
}

export const WorkspaceFileDialogHost = forwardRef<
  WorkspaceFileDialogHostHandle,
  WorkspaceFileDialogHostProps
>(function WorkspaceFileDialogHost({ onCreateFile, onCreateFolder, onRename, onDelete }, ref) {
  const [dialog, setDialog] = useState<WorkspaceFileDialog | null>(null);
  const [draft, setDraft] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);

  const open = useCallback((nextDialog: WorkspaceFileDialog, nextDraft: string) => {
    setDialog(nextDialog);
    setDraft(nextDraft);
    setError(null);
    setBusy(false);
  }, []);

  const close = useCallback(() => {
    if (busy) return;
    setDialog(null);
    setError(null);
  }, [busy]);

  useImperativeHandle(ref, () => ({
    openCreateFile: (initialPath) => open({ kind: "create-file", initialPath }, initialPath),
    openCreateFolder: (initialPath) => open({ kind: "create-folder", initialPath }, initialPath),
    openRename: (target) => open({ kind: "rename", target }, target.path),
    openDelete: (target) => open({ kind: "delete", target }, ""),
    close,
  }), [close, open]);

  useEffect(() => {
    if (!dialog) return;
    const onKeyDown = (event: globalThis.KeyboardEvent) => {
      if (event.key !== "Escape" || busy) return;
      event.preventDefault();
      setDialog(null);
      setError(null);
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [busy, dialog]);

  if (!dialog) return null;

  const descriptor = dialog.kind === "create-file"
    ? {
        kicker: "Code field",
        title: "Create workspace file",
        fieldLabel: "Relative file path",
        note: "The language mode is inferred from the extension. Paths cannot escape the active workspace.",
        action: "Create file",
        closeLabel: "Close new file dialog",
        Icon: FilePlus2,
      }
    : dialog.kind === "create-folder"
      ? {
          kicker: "Workspace structure",
          title: "Create workspace folder",
          fieldLabel: "Relative folder path",
          note: "The folder is created inside the active browser or mounted server workspace. Parent folders are created as needed.",
          action: "Create folder",
          closeLabel: "Close new folder dialog",
          Icon: FolderPlus,
        }
      : dialog.kind === "rename" ? {
          kicker: "Workspace structure",
          title: `Rename ${dialog.target.kind}`,
          fieldLabel: "New relative path",
          note: "Rename the item in place or enter another relative path to move it inside the workspace.",
          action: "Rename",
          closeLabel: "Close rename dialog",
          Icon: Pencil,
        }
      : {
          kicker: "Destructive workspace action",
          title: `Delete ${dialog.target.kind}`,
          fieldLabel: "",
          note: dialog.target.kind === "directory"
            ? `Delete ${dialog.target.path} and every file and folder it contains. This cannot be undone.`
            : `Delete ${dialog.target.path}. This cannot be undone.`,
          action: "Delete",
          closeLabel: "Close delete confirmation",
          Icon: Trash2,
        };

  const submit = async () => {
    if (busy || (dialog.kind !== "delete" && !draft.trim())) return;
    setBusy(true);
    setError(null);
    try {
      const nextError = dialog.kind === "create-file"
        ? await onCreateFile(draft)
        : dialog.kind === "create-folder"
          ? await onCreateFolder(draft)
          : dialog.kind === "rename"
            ? await onRename(dialog.target, draft)
            : await onDelete(dialog.target);
      if (nextError) {
        setError(nextError);
        return;
      }
      setDialog(null);
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "The workspace operation could not be completed.");
    } finally {
      setBusy(false);
    }
  };

  const titleId = `workspace-file-dialog-${dialog.kind}`;
  const { Icon } = descriptor;

  return (
    <div className="settings-backdrop" onMouseDown={close}>
      <section
        className="branch-settings new-file-dialog"
        role="dialog"
        aria-modal="true"
        aria-labelledby={titleId}
        aria-busy={busy}
        onMouseDown={(event) => event.stopPropagation()}
      >
        <header className="settings-header">
          <div><span className="settings-kicker">{descriptor.kicker}</span><h2 id={titleId}>{descriptor.title}</h2></div>
          <button type="button" onClick={close} disabled={busy} aria-label={descriptor.closeLabel}><X size={17} /></button>
        </header>
        {dialog.kind !== "delete" && <label className="branch-field">
          <span>{descriptor.fieldLabel}</span>
          <input autoFocus value={draft} disabled={busy} onChange={(event) => { setDraft(event.target.value); setError(null); }} onKeyDown={(event) => { if (event.key === "Enter") void submit(); }} />
        </label>}
        {error
          ? <p className="file-dialog-error" role="alert">{error}</p>
          : <p className="branch-note">{descriptor.note}</p>}
        <footer className="settings-footer">
          <span />
          <button type="button" className="settings-cancel" disabled={busy} onClick={close}>Cancel</button>
          <button type="button" className={dialog.kind === "delete" ? "session-remove" : "settings-save"} disabled={busy || (dialog.kind !== "delete" && !draft.trim())} onClick={() => void submit()}>
            <Icon size={14} /> {busy ? "Working…" : descriptor.action}
          </button>
        </footer>
      </section>
    </div>
  );
});
