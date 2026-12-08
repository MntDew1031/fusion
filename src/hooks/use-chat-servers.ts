"use client";

import { useEffect, useMemo, useState, type Dispatch, type SetStateAction } from "react";
import type { PersistedThreadSummary } from "@/lib/chat-threads";
import type { ConnectedServersPayload } from "@/lib/connected-servers-types";
import { useStableEvent } from "@/hooks/use-stable-event";

export type ChatServerChoice = { id: string; label: string };
type ServerSnapshot = Pick<ConnectedServersPayload, "servers"> & { selection?: string };

function choicesFor(snapshot: ServerSnapshot | null): ChatServerChoice[] {
  return (snapshot?.servers ?? []).flatMap((server) => {
    if (server.archived || server.kind === "archived") return [];
    return [{ id: server.id, label: server.kind === "local" ? "This server" : server.label }];
  });
}

export function useChatServers({ enabled, threadId, threads, setThreads, legacyKey, legacyLabel }: {
  enabled: boolean;
  threadId: string;
  threads: readonly PersistedThreadSummary[];
  setThreads: Dispatch<SetStateAction<PersistedThreadSummary[]>>;
  legacyKey?: string;
  legacyLabel?: string;
}) {
  const [snapshot, setSnapshot] = useState<ServerSnapshot | null>(null);
  const [detail, setDetail] = useState<PersistedThreadSummary | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [confirmation, setConfirmation] = useState<{ threadId: string; serverId: string } | null>(null);
  const [draft, setDraft] = useState<{ threadId: string; target: ChatServerChoice } | null>(null);
  const choices = useMemo(() => choicesFor(snapshot), [snapshot]);
  const selection = snapshot?.selection ?? choices[0]?.id;
  const selected = choices.find(({ id }) => id === selection);
  const newTarget = selected ?? choices[0];
  const assignmentTarget = legacyKey ?? newTarget?.id;
  const active = threads.find(({ id }) => id === threadId) ?? (detail?.id === threadId ? detail : null);
  const draftTarget = draft?.threadId === threadId ? draft.target : newTarget;
  const confirmed = confirmation?.threadId === threadId && confirmation.serverId === assignmentTarget;

  useEffect(() => {
    if (!enabled || legacyKey) return;
    const controller = new AbortController();
    const load = async () => {
      try {
        const response = await fetch("/api/connected-servers", { cache: "no-store", signal: controller.signal });
        if (response.ok) {
          const next = await response.json();
          if (!controller.signal.aborted) setSnapshot(next);
        }
      } catch {
        // Chat can still use the server's saved selection if this read is unavailable.
      }
    };
    void load();
    window.addEventListener("fusion:memory-vault-updated", load);
    return () => { controller.abort(); window.removeEventListener("fusion:memory-vault-updated", load); };
  }, [enabled, legacyKey]);

  useEffect(() => {
    if (!enabled || !threadId) return;
    const controller = new AbortController();
    const query = new URLSearchParams({ threadId, server: "1" });
    void fetch(`/api/chat?${query}`, { cache: "no-store", signal: controller.signal }).then(async (response) => {
      if (response.ok) {
        const result = await response.json();
        if (!controller.signal.aborted && result.thread?.id === threadId) setDetail(result.thread);
      }
    }).catch(() => undefined);
    return () => controller.abort();
  }, [enabled, threadId]);

  const select = useStableEvent(async (id: string) => {
    if (busy || id === selection) return;
    setBusy(true);
    setError(null);
    try {
      const response = await fetch("/api/connected-servers", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action: "select", id }),
      });
      if (!response.ok) throw new Error();
      const next = await response.json() as ServerSnapshot;
      setSnapshot(next);
    } catch {
      setError("The server selection could not be saved.");
    } finally {
      setBusy(false);
    }
  });

  const move = useStableEvent(async (id: string) => {
    if (busy || !active || id === active.serverId) return;
    setBusy(true);
    setError(null);
    try {
      const response = await fetch("/api/chat", {
        method: "PATCH",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ threadId, moveToServerId: id }),
      });
      const result = await response.json() as { thread?: PersistedThreadSummary; error?: string };
      if (!response.ok || !result.thread || result.thread.id !== threadId) throw new Error(result.error);
      const updated = result.thread;
      setDetail(updated);
      setThreads((current) => current.map((thread) => thread.id === threadId ? { ...thread, ...updated } : thread));
    } catch (reason) {
      setError(reason instanceof Error && reason.message ? reason.message : "This chat could not be moved.");
    } finally {
      setBusy(false);
    }
  });

  const startDraft = useStableEvent((id: string) => {
    setDraft(newTarget ? { threadId: id, target: newTarget } : null);
    setConfirmation(null);
  });
  const confirmAssignment = useStableEvent(() => {
    if (assignmentTarget) setConfirmation({ threadId, serverId: assignmentTarget });
  });
  const requestTarget = useStableEvent((id: string) => {
    if (legacyKey) return id === threadId && active?.serverId === null && confirmed
      ? { confirmServerAssignment: true }
      : {};
    if (id === threadId && active) {
      return active.serverId === null && confirmed
        ? { serverId: confirmation?.serverId, confirmServerAssignment: true }
        : {};
    }
    return { serverId: draft?.threadId === id ? draft.target.id : newTarget?.id };
  });

  return useMemo(() => ({
    choices, selection, selectedLabel: selection === "all" ? "All servers" : selected?.label ?? "This server",
    chatLabel: active ? active.serverLabel ?? "Not assigned" : draftTarget?.label ?? "This server",
    chatServerId: active?.serverId, notices: active?.serverNotices, showLocalDefault: !active && selection === "all",
    browserServerId: active ? active.serverId ?? undefined : draftTarget?.id,
    assignmentLabel: active?.serverId === null && !confirmed ? legacyLabel ?? newTarget?.label : undefined,
    canMove: Boolean(active?.serverId), busy, error, select, move, startDraft, confirmAssignment, requestTarget,
  }), [active, busy, choices, confirmAssignment, confirmed, draftTarget, error, legacyLabel, move, newTarget, requestTarget, select, selected, selection, startDraft]);
}
