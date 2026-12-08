"use client";

import type { Dispatch, SetStateAction } from "react";
import type {
  ConversationDialogThread,
  ConversationShareTarget,
  WorkspaceConversationDialogHostHandle,
} from "@/components/workspace/workspace-conversation-dialog-host";
import {
  createThreadId,
  messageText,
  shortSessionTitle,
} from "@/components/workspace/ide-workspace-utils";
import type { DeletedThreadUndo, ThreadIndexRecord } from "@/hooks/use-thread-index-controller";
import { useStableEvent } from "@/hooks/use-stable-event";
import type { ChatMessage } from "@/lib/chat-ui-types";
import {
  setWorkspacePaneOpen,
  type WorkspaceLayout,
  type WorkspacePaneKind,
} from "@/lib/workspace-layout";

type MessageSetter = (
  messages: ChatMessage[] | ((current: ChatMessage[]) => ChatMessage[]),
) => void;

interface MutableCollectionRef<T> {
  current: T;
}

export interface WorkspaceConversationActionsOptions {
  readonly threadId: string;
  readonly messages: readonly ChatMessage[];
  readonly threadHistory: readonly ThreadIndexRecord[];
  readonly ownedStorageKey: (key: string) => string;
  readonly appliedToolCalls: MutableCollectionRef<Set<string>>;
  readonly approvedToolSelections: MutableCollectionRef<Map<string, Map<string, string>>>;
  readonly conversationDialogRef: MutableCollectionRef<WorkspaceConversationDialogHostHandle | null>;
  readonly clearError: () => void;
  readonly setMessages: MessageSetter;
  readonly resetDraft: () => void;
  readonly startServerDraft?: (threadId: string) => void;
  readonly setThreadId: Dispatch<SetStateAction<string>>;
  readonly setThreadReloadToken: Dispatch<SetStateAction<number>>;
  readonly setThreadHistory: Dispatch<SetStateAction<ThreadIndexRecord[]>>;
  readonly setShowArchivedChats: Dispatch<SetStateAction<boolean>>;
  readonly setActiveView: (view: "chat") => void;
  readonly setWorkspaceLayout: Dispatch<SetStateAction<WorkspaceLayout>>;
  readonly setActiveMobilePane: Dispatch<SetStateAction<WorkspacePaneKind>>;
  readonly setAppSidebarOpen: Dispatch<SetStateAction<boolean>>;
  readonly setIdeOpen: Dispatch<SetStateAction<boolean>>;
  readonly setExplorerOpen: Dispatch<SetStateAction<boolean>>;
  readonly showNotice: (message: string) => void;
  readonly updateClientThreadId: (threadId: string) => void;
  readonly openFile: (path: string) => void;
  readonly toggleThreadPinInIndex: (thread: ThreadIndexRecord) => Promise<ThreadIndexRecord | null>;
  readonly renameThread: (thread: ThreadIndexRecord, title: string) => Promise<ThreadIndexRecord>;
  readonly setThreadArchived: (thread: ThreadIndexRecord, archived: boolean) => Promise<ThreadIndexRecord>;
  readonly deleteThread: (threadId: string) => Promise<DeletedThreadUndo | null>;
}

export function useWorkspaceConversationActions({
  threadId,
  messages,
  threadHistory,
  ownedStorageKey,
  appliedToolCalls,
  approvedToolSelections,
  conversationDialogRef,
  clearError,
  setMessages,
  resetDraft,
  startServerDraft,
  setThreadId,
  setThreadReloadToken,
  setThreadHistory,
  setShowArchivedChats,
  setActiveView,
  setWorkspaceLayout,
  setActiveMobilePane,
  setAppSidebarOpen,
  setIdeOpen,
  setExplorerOpen,
  showNotice,
  updateClientThreadId,
  openFile,
  toggleThreadPinInIndex,
  renameThread,
  setThreadArchived,
  deleteThread,
}: WorkspaceConversationActionsOptions) {
  const closeMobileSidebar = () => {
    if (window.matchMedia("(max-width: 1040px)").matches) setAppSidebarOpen(false);
  };

  const activateChatSurface = () => {
    setActiveView("chat");
    setWorkspaceLayout((current) => setWorkspacePaneOpen(current, "chat", true));
    setActiveMobilePane("chat");
    closeMobileSidebar();
  };

  const resetConversationRuntime = () => {
    appliedToolCalls.current.clear();
    approvedToolSelections.current.clear();
    clearError();
    setMessages([]);
    resetDraft();
  };

  const newTask = useStableEvent(() => {
    const nextThread = createThreadId();
    startServerDraft?.(nextThread);
    window.localStorage.setItem(ownedStorageKey("fusion-thread-id"), nextThread);
    updateClientThreadId(nextThread);
    setThreadId(nextThread);
    resetConversationRuntime();
    setShowArchivedChats(false);
    activateChatSurface();
    if (!startServerDraft) showNotice(`New chat started · ${nextThread.slice(-6)}`);
  });

  const openThread = useStableEvent((thread: ThreadIndexRecord) => {
    if (thread.id === threadId) {
      setThreadReloadToken((current) => current + 1);
      activateChatSurface();
      return;
    }
    window.localStorage.setItem(ownedStorageKey("fusion-thread-id"), thread.id);
    updateClientThreadId(thread.id);
    setThreadId(thread.id);
    setThreadHistory((current) => [
      { ...thread, updatedAt: Date.now() },
      ...current.filter((entry) => entry.id !== thread.id),
    ]);
    resetConversationRuntime();
    activateChatSurface();
  });

  const toggleThreadPin = useStableEvent(async (thread: ThreadIndexRecord) => {
    try {
      const updated = await toggleThreadPinInIndex(thread);
      if (!updated) return null;
      showNotice(updated.pinned ? "Chat pinned." : "Chat unpinned.");
      return updated;
    } catch (error) {
      showNotice(error instanceof Error ? error.message : "Chat pin could not be saved.");
      return null;
    }
  });

  const openSessionManager = useStableEvent((thread: ThreadIndexRecord) => {
    conversationDialogRef.current?.openManager(thread);
  });

  const renameManagedSession = useStableEvent(async (session: ConversationDialogThread, title: string) => {
    if (!title.trim()) throw new Error("Add a chat name before saving.");
    await renameThread(session, shortSessionTitle(title));
    showNotice("Chat renamed.");
  });

  const archiveManagedSession = useStableEvent(async (session: ConversationDialogThread) => {
    const archiving = !session.archived;
    await setThreadArchived(session, archiving);
    if (archiving && session.id === threadId) newTask();
    else showNotice(archiving ? "Chat moved to the archive." : "Chat restored to recent chats.");
  });

  const removeManagedSession = useStableEvent(async (session: ConversationDialogThread) => {
    const removingActive = session.id === threadId;
    const undo = await deleteThread(session.id);
    if (removingActive) newTask();
    else if (!undo) showNotice("Chat deleted.");
    return undo;
  });

  const openQuickFile = useStableEvent((path: string) => {
    openFile(path);
    setActiveView("chat");
    setIdeOpen(true);
    setWorkspaceLayout((current) => setWorkspacePaneOpen(current, "ide", true));
    if (window.matchMedia("(max-width: 1040px)").matches) setExplorerOpen(false);
  });

  const exportSession = useStableEvent(() => {
    if (messages.length === 0) {
      showNotice("Send a message before exporting this conversation.");
      return;
    }
    const anchor = window.document.createElement("a");
    anchor.href = `/api/chat/export?threadId=${encodeURIComponent(threadId)}&format=markdown`;
    anchor.click();
    showNotice("Preparing the saved conversation export.");
  });

  const conversationShareTargetFor = useStableEvent((target?: ConversationDialogThread): ConversationShareTarget => {
    const selected = target ?? threadHistory.find((thread) => thread.id === threadId);
    return {
      threadId: selected?.id ?? threadId,
      title: selected?.title ?? "Fusion session",
      messageCount: selected?.id === threadId || !target ? messages.length : 1,
    };
  });

  const openConversationShare = useStableEvent((target?: ThreadIndexRecord) => {
    conversationDialogRef.current?.openShare(conversationShareTargetFor(target));
  });

  const copyMessage = useStableEvent(async (message: ChatMessage) => {
    const text = messageText(message);
    if (!text) return;
    try {
      await navigator.clipboard.writeText(text);
    } catch {
      const textarea = window.document.createElement("textarea");
      textarea.value = text;
      textarea.style.position = "fixed";
      textarea.style.opacity = "0";
      window.document.body.appendChild(textarea);
      textarea.select();
      window.document.execCommand("copy");
      textarea.remove();
    }
    showNotice("Message copied.");
  });

  const activateBranch = useStableEvent((thread: ThreadIndexRecord) => {
    window.localStorage.setItem(ownedStorageKey("fusion-thread-id"), thread.id);
    updateClientThreadId(thread.id);
    setMessages([]);
    setThreadHistory((current) => [thread, ...current.filter((entry) => entry.id !== thread.id)]);
    appliedToolCalls.current.clear();
    approvedToolSelections.current.clear();
    clearError();
    setThreadId(thread.id);
    setActiveView("chat");
  });

  return {
    newTask,
    openThread,
    toggleThreadPin,
    openSessionManager,
    renameManagedSession,
    archiveManagedSession,
    removeManagedSession,
    openQuickFile,
    exportSession,
    conversationShareTargetFor,
    openConversationShare,
    copyMessage,
    activateBranch,
  };
}
