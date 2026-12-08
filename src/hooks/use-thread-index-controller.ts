"use client";

import { useCallback, useEffect, useMemo, useState } from "react";
import type { PersistedThreadSummary } from "@/lib/chat-threads";

export type ThreadIndexRecord = PersistedThreadSummary;

export interface ThreadIndexProjection {
  readonly visibleThreads: readonly ThreadIndexRecord[];
  readonly archivedThreadCount: number;
}

export interface DeletedThreadUndo {
  readonly threadId: string;
  readonly revision: string;
}

export interface ThreadPresentationPatch {
  readonly title?: string;
  readonly pinned?: boolean;
  readonly archived?: boolean;
}

export function projectThreadIndex(
  threads: readonly ThreadIndexRecord[],
  showArchived: boolean,
  query: string,
): ThreadIndexProjection {
  const normalizedQuery = query.trim().toLowerCase();
  return {
    archivedThreadCount: threads.filter((thread) => thread.archived).length,
    visibleThreads: [...threads]
      .filter((thread) => Boolean(thread.archived) === showArchived)
      .filter((thread) => thread.title.toLowerCase().includes(normalizedQuery))
      .sort((left, right) => Number(Boolean(right.pinned)) - Number(Boolean(left.pinned)) || right.updatedAt - left.updatedAt),
  };
}

export function useThreadIndexController({ hydrated }: { readonly hydrated: boolean }) {
  const [threadHistory, setThreadHistory] = useState<ThreadIndexRecord[]>([]);
  const [sessionQuery, setSessionQuery] = useState("");
  const [showArchivedChats, setShowArchivedChats] = useState(false);
  const [threadSyncToken, setThreadSyncToken] = useState(0);
  const [threadPresentationBusyId, setThreadPresentationBusyId] = useState<string | null>(null);

  const requestThreadSync = useCallback(() => setThreadSyncToken((current) => current + 1), []);

  useEffect(() => {
    if (!hydrated) return;
    let cancelled = false;
    fetch("/api/chat?list=threads", { cache: "no-store" })
      .then(async (response) => {
        if (!response.ok) throw new Error(`Recent chats could not be loaded (${response.status}).`);
        return response.json() as Promise<{ threads?: PersistedThreadSummary[] }>;
      })
      .then((payload) => {
        if (cancelled || !Array.isArray(payload.threads)) return;
        setThreadHistory(payload.threads);
      })
      .catch(() => {
        // The active chat remains usable when the recent-thread index is
        // temporarily unavailable. Never synthesize unverifiable shortcuts.
      });
    return () => { cancelled = true; };
  }, [hydrated, threadSyncToken]);

  const persistThreadPresentation = useCallback(async (
    thread: ThreadIndexRecord,
    patch: ThreadPresentationPatch,
  ) => {
    const response = await fetch("/api/chat", {
      method: "PATCH",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ threadId: thread.id, ...patch }),
    });
    const payload = await response.json().catch(() => null) as { thread?: PersistedThreadSummary; error?: string } | null;
    if (!response.ok || !payload?.thread) {
      throw new Error(payload?.error ?? `Chat settings could not be saved (${response.status}).`);
    }
    const updated = payload.thread;
    setThreadHistory((current) => current.map((entry) => entry.id === updated.id ? updated : entry));
    return updated;
  }, []);

  const toggleThreadPin = useCallback(async (thread: ThreadIndexRecord) => {
    if (threadPresentationBusyId) return null;
    setThreadPresentationBusyId(thread.id);
    try {
      return await persistThreadPresentation(thread, { pinned: !thread.pinned });
    } finally {
      setThreadPresentationBusyId(null);
    }
  }, [persistThreadPresentation, threadPresentationBusyId]);

  const renameThread = useCallback((thread: ThreadIndexRecord, title: string) => (
    persistThreadPresentation(thread, { title })
  ), [persistThreadPresentation]);

  const setThreadArchived = useCallback((thread: ThreadIndexRecord, archived: boolean) => (
    persistThreadPresentation(thread, { archived })
  ), [persistThreadPresentation]);

  const deleteThread = useCallback(async (threadId: string) => {
    const response = await fetch("/api/chat", {
      method: "DELETE",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ threadId }),
    });
    if (!response.ok) {
      const payload = await response.json().catch(() => null) as { error?: string } | null;
      throw new Error(payload?.error ?? `Chat could not be deleted (${response.status}).`);
    }
    setThreadHistory((current) => current.filter((thread) => thread.id !== threadId));
    requestThreadSync();
    const payload = await response.json().catch(() => null) as { undo?: DeletedThreadUndo } | null;
    return payload?.undo ?? null;
  }, [requestThreadSync]);

  const undoDeleteThread = useCallback(async (undo: DeletedThreadUndo) => {
    const response = await fetch("/api/chat", {
      method: "PATCH",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ threadId: undo.threadId, undoRevision: undo.revision }),
    });
    const payload = await response.json().catch(() => null) as { thread?: PersistedThreadSummary; error?: string; code?: string } | null;
    if (!response.ok || !payload?.thread) {
      throw new Error(payload?.code === "undo_expired" ? "This deletion can no longer be undone." : payload?.error ?? "Chat could not be restored. Try again.");
    }
    const restored = payload.thread;
    setThreadHistory((current) => [restored, ...current.filter((thread) => thread.id !== restored.id)]);
    requestThreadSync();
  }, [requestThreadSync]);

  const projection = useMemo(
    () => projectThreadIndex(threadHistory, showArchivedChats, sessionQuery),
    [sessionQuery, showArchivedChats, threadHistory],
  );

  return {
    threadHistory,
    setThreadHistory,
    sessionQuery,
    setSessionQuery,
    showArchivedChats,
    setShowArchivedChats,
    threadPresentationBusyId,
    requestThreadSync,
    persistThreadPresentation,
    toggleThreadPin,
    renameThread,
    setThreadArchived,
    deleteThread,
    undoDeleteThread,
    ...projection,
  };
}
