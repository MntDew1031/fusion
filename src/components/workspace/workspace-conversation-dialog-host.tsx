"use client";

import { Archive, ArchiveRestore, ChevronRight, Pin, Share2, Trash2, X } from "lucide-react";
import {
  forwardRef,
  useCallback,
  useEffect,
  useImperativeHandle,
  useState,
} from "react";
import type { DeletedThreadUndo } from "@/hooks/use-thread-index-controller";
import { ConversationImportDialog } from "@/components/conversation-import-dialog";
import { ConversationShareDialog } from "@/components/conversation-share-dialog";

export interface ConversationDialogThread {
  id: string;
  title: string;
  updatedAt: number;
  pinned?: boolean;
  archived?: boolean;
}

export interface ConversationShareTarget {
  threadId: string;
  title: string;
  messageCount: number;
}

type ConversationSurface =
  | { kind: "manager"; thread: ConversationDialogThread }
  | { kind: "deleted"; thread: ConversationDialogThread; undo: DeletedThreadUndo }
  | { kind: "share"; target: ConversationShareTarget }
  | { kind: "import" };

export interface WorkspaceConversationDialogHostHandle {
  openManager(thread: ConversationDialogThread): void;
  openShare(target: ConversationShareTarget): void;
  openImport(): void;
  closeAll(): void;
}

interface WorkspaceConversationDialogHostProps {
  presentationBusyId: string | null;
  shareTargetForThread(thread: ConversationDialogThread): ConversationShareTarget;
  onRename(thread: ConversationDialogThread, title: string): Promise<void>;
  onTogglePin(thread: ConversationDialogThread): Promise<ConversationDialogThread | null>;
  onArchive(thread: ConversationDialogThread): Promise<void>;
  onDelete(thread: ConversationDialogThread): Promise<DeletedThreadUndo | null>;
  onUndoDelete(undo: DeletedThreadUndo): Promise<void>;
  onImported(thread: { id: string; title: string; updatedAt: number }): void;
}

export const WorkspaceConversationDialogHost = forwardRef<
  WorkspaceConversationDialogHostHandle,
  WorkspaceConversationDialogHostProps
>(function WorkspaceConversationDialogHost({
  presentationBusyId,
  shareTargetForThread,
  onRename,
  onTogglePin,
  onArchive,
  onDelete,
  onUndoDelete,
  onImported,
}, ref) {
  const [surface, setSurface] = useState<ConversationSurface | null>(null);
  const [title, setTitle] = useState("");
  const [operation, setOperation] = useState<"rename" | "archive" | "delete" | "undo" | null>(null);
  const [error, setError] = useState<string | null>(null);
  const busy = Boolean(operation);

  const openManager = useCallback((thread: ConversationDialogThread) => {
    setSurface({ kind: "manager", thread });
    setTitle(thread.title);
    setOperation(null);
    setError(null);
  }, []);
  const closeAll = useCallback(() => {
    if (busy) return;
    setSurface(null);
    setError(null);
  }, [busy]);

  useImperativeHandle(ref, () => ({
    openManager,
    openShare: (target) => { setSurface({ kind: "share", target }); setError(null); },
    openImport: () => { setSurface({ kind: "import" }); setError(null); },
    closeAll,
  }), [closeAll, openManager]);

  useEffect(() => {
    if (surface?.kind !== "manager" && surface?.kind !== "deleted") return;
    const onKeyDown = (event: globalThis.KeyboardEvent) => {
      if (event.key !== "Escape" || busy) return;
      event.preventDefault();
      setSurface(null);
      setError(null);
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [busy, surface?.kind]);

  if (!surface) return null;
  if (surface.kind === "share") {
    return <ConversationShareDialog {...surface.target} onClose={closeAll} />;
  }
  if (surface.kind === "import") {
    return <ConversationImportDialog onClose={closeAll} onImported={(thread) => { closeAll(); onImported(thread); }} />;
  }

  if (surface.kind === "deleted") {
    const restore = async () => {
      if (busy) return;
      setOperation("undo"); setError(null);
      try { await onUndoDelete(surface.undo); setSurface(null); }
      catch (cause) { setError(cause instanceof Error ? cause.message : "Chat could not be restored."); }
      finally { setOperation(null); }
    };
    return <div className="settings-backdrop" onMouseDown={closeAll}>
      <section className="branch-settings session-manager" role="dialog" aria-modal="true" aria-labelledby="chat-deleted-title" aria-busy={busy} onMouseDown={(event) => event.stopPropagation()}>
        <h2 id="chat-deleted-title">Chat deleted</h2>
        <p>{surface.thread.title} was removed. You can undo this deletion now.</p>
        {error && <p role="alert">{error}</p>}
        <footer className="settings-footer"><button type="button" className="settings-cancel" disabled={busy} onClick={closeAll}>Done</button><button autoFocus type="button" className="settings-save" disabled={busy} onClick={() => void restore()}>{busy ? "Restoring…" : "Undo delete"}</button></footer>
      </section>
    </div>;
  }

  const thread = surface.thread;
  const invoke = async (nextOperation: "rename" | "archive" | "delete", callback: () => Promise<void | DeletedThreadUndo | null>) => {
    if (busy) return;
    setOperation(nextOperation);
    setError(null);
    try {
      const undo = await callback();
      setSurface(undo ? { kind: "deleted", thread, undo } : null);
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "Chat settings could not be saved.");
    } finally {
      setOperation(null);
    }
  };
  const togglePin = async () => {
    if (busy || presentationBusyId) return;
    const updated = await onTogglePin(thread);
    if (updated) setSurface({ kind: "manager", thread: updated });
  };

  return (
    <div className="settings-backdrop" onMouseDown={closeAll}>
      <section className="branch-settings session-manager" role="dialog" aria-modal="true" aria-labelledby="session-manager-title" aria-busy={busy} onMouseDown={(event) => event.stopPropagation()}>
        <header className="settings-header"><div><span className="settings-kicker">Chat settings</span><h2 id="session-manager-title">Manage chat</h2></div><button type="button" disabled={busy} onClick={closeAll} aria-label="Close session manager"><X size={17} /></button></header>
        <label className="branch-field"><span>Chat name</span><input autoFocus disabled={busy} value={title} onChange={(event) => { setTitle(event.target.value); setError(null); }} onKeyDown={(event) => { if (event.key === "Enter") void invoke("rename", () => onRename(thread, title)); }} /></label>
        <div className="session-manager-options" aria-label="Chat organization">
          <button type="button" disabled={busy || Boolean(presentationBusyId)} aria-pressed={Boolean(thread.pinned)} onClick={() => void togglePin()}>
            <Pin size={15} /><span><strong>{thread.pinned ? "Unpin chat" : "Pin chat"}</strong><small>{thread.pinned ? "Return it to chronological order" : "Keep it above other recent chats"}</small></span><ChevronRight size={14} />
          </button>
          <button type="button" disabled={busy} onClick={() => void invoke("archive", () => onArchive(thread))}>
            {thread.archived ? <ArchiveRestore size={15} /> : <Archive size={15} />}<span><strong>{thread.archived ? "Restore chat" : "Archive chat"}</strong><small>{thread.archived ? "Move it back to recent chats" : "Hide it without deleting its history"}</small></span><ChevronRight size={14} />
          </button>
          <button type="button" disabled={busy} onClick={() => setSurface({ kind: "share", target: shareTargetForThread(thread) })}>
            <Share2 size={15} /><span><strong>Share or export</strong><small>Create a revocable read-only snapshot or portable transcript</small></span><ChevronRight size={14} />
          </button>
        </div>
        <p className="branch-note">Archiving hides this chat without deleting its history. Deleting removes it from your chat list.</p>
        {error && <p className="session-manager-error" role="alert">{error}</p>}
        <footer className="settings-footer session-manager-actions"><button type="button" className="session-remove" disabled={busy} onClick={() => void invoke("delete", () => onDelete(thread))}><Trash2 size={14} /> {operation === "delete" ? "Deleting…" : "Delete chat"}</button><span /><button type="button" className="settings-cancel" disabled={busy} onClick={closeAll}>Cancel</button><button type="button" className="settings-save" disabled={busy || !title.trim()} onClick={() => void invoke("rename", () => onRename(thread, title))}>{operation === "rename" ? "Saving…" : "Save name"}</button></footer>
      </section>
    </div>
  );
});
