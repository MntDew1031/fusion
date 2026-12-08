"use client";

import {
  Archive,
  ArchiveRestore,
  ChevronDown,
  ChevronRight,
  Code2,
  Command,
  FilePlus2,
  Files,
  Folder,
  FolderOpen,
  FolderPlus,
  Globe2,
  HardDrive,
  History,
  Import,
  LoaderCircle,
  MemoryStick,
  MessageSquarePlus,
  Orbit,
  Pencil,
  Pin,
  Plus,
  RefreshCw,
  Search,
  Server,
  Settings,
  SquarePen,
  TerminalSquare,
  Trash2,
  Upload,
  X,
} from "lucide-react";
import { memo, useId, useRef, useState } from "react";
import { FusionWordmark } from "@/components/fusion-wordmark";
import { MemoryVaultSidebar } from "@/components/memory-vault-sidebar";
import { WorkspaceFileGlyph as FileGlyph } from "@/components/workspace/workspace-file-glyph";
import { WorkspaceSidebarMenu } from "@/components/workspace/workspace-sidebar-menu";
import { WorkspaceServerPicker } from "@/components/workspace/workspace-server-controls";
import styles from "./workspace-app-sidebar.module.css";
import type { useChatServers } from "@/hooks/use-chat-servers";
import type { ExplorerRow, WorkspaceTreeSelection } from "@/components/workspace/ide-workspace-utils";
import type { ThreadIndexRecord } from "@/hooks/use-thread-index-controller";
import type { EditorFile } from "@/lib/editor-types";
import type { WorkspacePreference } from "@/lib/workspace-config";

export type WorkspaceSidebarSection = "sessions" | "files" | "memories";
export type WorkspaceActiveView = "chat" | "profile" | "galaxy" | "memory";

export interface WorkspaceAppSidebarProps {
  readonly codeWorkspaceEnabled: boolean;
  readonly showScrim?: boolean;
  readonly activeView: WorkspaceActiveView;
  readonly sidebarSection: WorkspaceSidebarSection;
  readonly browserOpen: boolean;
  readonly showArchivedChats: boolean;
  readonly archivedThreadCount: number;
  readonly sessionQuery: string;
  readonly visibleThreads: readonly ThreadIndexRecord[];
  readonly currentThreadId: string;
  readonly threadLoadingId: string | null;
  readonly runningThreadIds: ReadonlySet<string>;
  readonly threadPresentationBusyId: string | null;
  readonly workspacePreference: WorkspacePreference;
  readonly serverWorkspaceLabel: string;
  readonly uploadMenuOpen: boolean;
  readonly selectedTreeEntry: WorkspaceTreeSelection;
  readonly explorerRows: readonly ExplorerRow[];
  readonly expandedFolders: readonly string[];
  readonly files: readonly EditorFile[];
  readonly activePath: string | null;
  readonly activeWorkspaceKey: string;
  readonly profileDisplayName: string;
  readonly onOpenCommands: () => void;
  readonly onOpenSettings: (opener?: HTMLElement | null) => void;
  readonly onClose: () => void;
  readonly onNewChat: () => void;
  readonly onOpenCodeWorkspace: () => void;
  readonly onOpenAgentBrowser: () => void;
  readonly onOpenMemoryGalaxy: () => void;
  readonly onSidebarSectionChange: (section: WorkspaceSidebarSection) => void;
  readonly onOpenConversationImport: () => void;
  readonly onSessionQueryChange: (query: string) => void;
  readonly onToggleArchivedChats: () => void;
  readonly onOpenThread: (thread: ThreadIndexRecord) => void;
  readonly onToggleThreadPin: (thread: ThreadIndexRecord) => void;
  readonly onManageThread: (thread: ThreadIndexRecord) => void;
  readonly onOpenWorkspaceSettings: () => void;
  readonly onRefreshServerWorkspace: () => void;
  readonly onUploadMenuOpenChange: (open: boolean) => void;
  readonly onUploadFiles: () => void;
  readonly onUploadFolder: () => void;
  readonly onRenameSelected: () => void;
  readonly onDeleteSelected: () => void;
  readonly onCreateFolder: () => void;
  readonly onCreateFile: () => void;
  readonly onOpenTerminal: () => void;
  readonly onToggleFolder: (path: string) => void;
  readonly onOpenFile: (path: string) => void;
  readonly onOpenMemory: (workspaceKey: string, path?: string) => void;
  readonly memoryTreeRef?: React.Ref<HTMLDivElement>;
  readonly serverPicker?: ReturnType<typeof useChatServers>;
  readonly onManageServers?: () => void;
  readonly onConnectServer?: () => void;
  readonly onOpenProfile: () => void;
}

export const WorkspaceAppSidebar = memo(function WorkspaceAppSidebar({
  codeWorkspaceEnabled,
  showScrim,
  activeView,
  sidebarSection,
  browserOpen,
  showArchivedChats,
  archivedThreadCount,
  sessionQuery,
  visibleThreads,
  currentThreadId,
  threadLoadingId,
  runningThreadIds,
  threadPresentationBusyId,
  workspacePreference,
  serverWorkspaceLabel,
  uploadMenuOpen,
  selectedTreeEntry,
  explorerRows,
  expandedFolders,
  files,
  activePath,
  activeWorkspaceKey,
  profileDisplayName,
  onOpenCommands,
  onOpenSettings,
  onClose,
  onNewChat,
  onOpenCodeWorkspace,
  onOpenAgentBrowser,
  onOpenMemoryGalaxy,
  onSidebarSectionChange,
  onOpenConversationImport,
  onSessionQueryChange,
  onToggleArchivedChats,
  onOpenThread,
  onToggleThreadPin,
  onManageThread,
  onOpenWorkspaceSettings,
  onRefreshServerWorkspace,
  onUploadMenuOpenChange,
  onUploadFiles,
  onUploadFolder,
  onRenameSelected,
  onDeleteSelected,
  onCreateFolder,
  onCreateFile,
  onOpenTerminal,
  onToggleFolder,
  onOpenFile,
  onOpenMemory,
  memoryTreeRef,
  serverPicker,
  onManageServers,
  onConnectServer,
  onOpenProfile,
}: WorkspaceAppSidebarProps) {
  const serverMode = workspacePreference.mode === "server";
  const profileInitial = profileDisplayName.slice(0, 1).toUpperCase();
  const showChats = codeWorkspaceEnabled ? sidebarSection === "sessions" : activeView !== "memory";
  const [searchOpen, setSearchOpen] = useState(false);
  const searchButton = useRef<HTMLButtonElement>(null);
  const searchId = useId();
  const allServers = serverPicker?.selection === "all";
  const scoped = Boolean(serverPicker?.selection && !allServers);
  const assigned = scoped ? visibleThreads.filter((thread) => thread.serverId === serverPicker?.selection) : visibleThreads;
  const unassigned = scoped ? visibleThreads.filter((thread) => !thread.serverId) : [];
  const renderThread = (thread: ThreadIndexRecord) => (
    <div key={thread.id} className={`session-record ${thread.id === currentThreadId ? "current" : ""} ${threadLoadingId === thread.id ? "loading" : ""}`}>
      <button className="session-open" aria-current={thread.id === currentThreadId ? "page" : undefined}
        title={!codeWorkspaceEnabled ? thread.title : undefined} onClick={() => onOpenThread(thread)}>
        {(codeWorkspaceEnabled || threadLoadingId === thread.id || threadPresentationBusyId === thread.id) &&
          <span className="session-orbit" aria-hidden="true">{threadLoadingId === thread.id || threadPresentationBusyId === thread.id ? <LoaderCircle className="spin" size={13} /> : <i />}</span>}
        <span><strong>{thread.title}</strong>{!codeWorkspaceEnabled && runningThreadIds.has(thread.id) &&
          <span className="session-live-dot" role="img" aria-label="Running" title="Running" />}{codeWorkspaceEnabled
          ? <small>{thread.pinned ? "Pinned · " : ""}{showArchivedChats ? "Archived · " : ""}{new Date(thread.updatedAt).toLocaleDateString(undefined, { month: "short", day: "numeric" })}</small>
          : allServers && <small className="session-server-label">{thread.serverLabel ?? "Not assigned"}</small>}</span>
      </button>
      <div className="session-actions">
        <button disabled={Boolean(threadPresentationBusyId)} className={thread.pinned ? "pinned" : ""} onClick={() => onToggleThreadPin(thread)} title={thread.pinned ? "Unpin chat" : "Pin chat"} aria-label={thread.pinned ? `Unpin ${thread.title}` : `Pin ${thread.title}`}><Pin size={13} /></button>
        <button disabled={Boolean(threadPresentationBusyId)} onClick={() => onManageThread(thread)} title="Manage chat" aria-label={`Manage ${thread.title}`}><Pencil size={13} /></button>
      </div>
    </div>
  );

  const closeSearch = () => {
    setSearchOpen(false);
    onSessionQueryChange("");
    searchButton.current?.focus();
  };

  const sidebar = (
    <aside className="app-sidebar">
      <div className="app-sidebar-top">
        <div className="sidebar-logo"><FusionWordmark /></div>
        <div className="sidebar-mini-actions">
          {codeWorkspaceEnabled ? <>
            <button
              title="Open Command Deck"
              onClick={(event) => {
                event.currentTarget.focus();
                onOpenCommands();
              }}
            ><Command size={15} /></button>
            <button
              title="Open Settings"
              aria-label="Open Settings"
              onClick={(event) => {
                // Focus the opener before the settings host captures it on Safari.
                event.currentTarget.focus();
                onOpenSettings(event.currentTarget);
              }}
            ><Settings size={15} /></button>
          </> : showChats && <>
            <button type="button" title="New chat" aria-label="Start a new chat" onClick={onNewChat}><SquarePen size={15} /></button>
            <button type="button" ref={searchButton} title="Search chats" aria-label="Search chats"
              aria-expanded={searchOpen} aria-controls={searchOpen ? searchId : undefined}
              onClick={() => searchOpen ? closeSearch() : setSearchOpen(true)}
            ><Search size={15} /></button>
            <WorkspaceSidebarMenu label="Chat options" items={[
              { label: "Import chat", icon: <Import size={15} />, onSelect: onOpenConversationImport },
            ]} />
          </>}
          <button className="sidebar-close" title="Close navigation" aria-label="Close navigation" onClick={onClose}><X size={17} /></button>
        </div>
      </div>

      {serverPicker && onManageServers && <WorkspaceServerPicker state={serverPicker} onManage={onManageServers} />}
      {serverPicker && onConnectServer && <button type="button" className={styles.connectServer} onClick={onConnectServer}>
        <Server size={16} aria-hidden="true" /><span>Connect a server</span>
      </button>}
      {(codeWorkspaceEnabled || showChats) && <nav className="primary-nav" aria-label="Primary navigation">
        <button
          data-action="new-chat"
          className={codeWorkspaceEnabled && activeView === "chat" ? "active" : ""}
          aria-label="New chat"
          aria-keyshortcuts="Meta+N Control+N"
          onClick={onNewChat}
        >{codeWorkspaceEnabled ? <MessageSquarePlus size={15} /> : <SquarePen size={15} />}<span>New chat</span>{codeWorkspaceEnabled && <kbd>⌘N</kbd>}</button>
        {codeWorkspaceEnabled && <>
          <button onClick={onOpenCodeWorkspace}><Code2 size={15} /><span>Code workspace</span></button>
          <button className={browserOpen ? "active" : ""} onClick={onOpenAgentBrowser}><Globe2 size={15} /><span>Agent browser</span></button>
          <button className={activeView === "galaxy" ? "active" : ""} onClick={onOpenMemoryGalaxy}><Orbit size={15} /><span>Memory Galaxy</span></button>
        </>}
      </nav>}

      <div className="sidebar-scroll">
        {codeWorkspaceEnabled && <div className="sidebar-view-tabs" role="tablist" aria-label="Sidebar content">
          <button role="tab" aria-selected={sidebarSection === "sessions"} className={sidebarSection === "sessions" ? "active" : ""} onClick={() => onSidebarSectionChange("sessions")}><History size={14} /> Chats</button>
          <button role="tab" aria-selected={sidebarSection === "files"} className={sidebarSection === "files" ? "active" : ""} onClick={() => onSidebarSectionChange("files")}><Files size={14} /> Files</button>
          <button role="tab" aria-selected={sidebarSection === "memories"} className={sidebarSection === "memories" ? "active" : ""} onClick={() => onSidebarSectionChange("memories")}><MemoryStick size={14} /> Memory</button>
        </div>}

        {showChats ? (
          <section className="sidebar-panel" role={codeWorkspaceEnabled ? "tabpanel" : undefined} aria-label="Chats">
            <div className="session-vault-heading">
              <span>{showArchivedChats ? "Archived chats" : "Recent chats"}</span>
              {codeWorkspaceEnabled && <span>
                <button onClick={onOpenConversationImport} title="Import portable conversation" aria-label="Import portable conversation"><Import size={15} /></button>
                <button onClick={onNewChat} title="New chat" aria-label="Start a new chat"><Plus size={15} /></button>
              </span>}
            </div>
            {(codeWorkspaceEnabled || searchOpen) && <label className="session-search"><Search size={14} />
              <input id={searchId} autoFocus={!codeWorkspaceEnabled} value={sessionQuery}
                onChange={(event) => onSessionQueryChange(event.target.value)} placeholder="Search chats" aria-label="Search chats"
                onKeyDown={(event) => {
                  if (!codeWorkspaceEnabled && event.key === "Escape") {
                    event.preventDefault();
                    event.stopPropagation();
                    closeSearch();
                  }
                }}
              />
            </label>}
            {(archivedThreadCount > 0 || showArchivedChats) && (
              <button type="button" className="session-archive-toggle" aria-pressed={showArchivedChats} onClick={onToggleArchivedChats}>
                {showArchivedChats ? <ArchiveRestore size={14} /> : <Archive size={14} />}
                <span>{showArchivedChats ? "Back to recent chats" : "Archived chats"}</span>
                <small>{archivedThreadCount}</small>
                <ChevronRight size={13} />
              </button>
            )}
            <div className="session-vault" aria-label={showArchivedChats ? "Archived Fusion chats" : "Recent Fusion chats"} aria-busy={Boolean(threadLoadingId || threadPresentationBusyId)}>
              {assigned.map(renderThread)}
              {unassigned.length > 0 && <div role="group" aria-label="Not assigned" className="session-unassigned">
                <div className="session-unassigned-title">Not assigned</div>
                {unassigned.map(renderThread)}
              </div>}
              {assigned.length === 0 && unassigned.length === 0 && (sessionQuery.trim() || showArchivedChats || codeWorkspaceEnabled) &&
                <p>{sessionQuery.trim() ? "No chats match that search." : showArchivedChats ? "No archived chats." : "Start a chat to see it here."}</p>}
            </div>
          </section>
        ) : codeWorkspaceEnabled && sidebarSection === "files" ? (
          <section className="sidebar-panel sidebar-files" role="tabpanel" aria-label="Workspace files">
            <button className="sidebar-workspace-picker" onClick={onOpenWorkspaceSettings}>
              {serverMode ? <Server size={16} /> : <HardDrive size={16} />}
              <span><strong>{serverMode ? serverWorkspaceLabel : "Browser workspace"}</strong><small>{serverMode ? "Mounted server files" : "Saved in this browser"}</small></span>
              <ChevronDown size={14} />
            </button>
            <div className="sidebar-file-toolbar" aria-label="File actions">
              {serverMode && <button onClick={onRefreshServerWorkspace} title="Refresh server files" aria-label="Refresh server files"><RefreshCw size={15} /></button>}
              <div className="sidebar-upload-menu">
                <button className={uploadMenuOpen ? "active" : ""} onClick={() => onUploadMenuOpenChange(!uploadMenuOpen)} title="Upload from this device" aria-label="Upload files or a folder from this device" aria-expanded={uploadMenuOpen}><Upload size={16} /></button>
                {uploadMenuOpen && <div role="menu" aria-label="Laptop upload options">
                  <button role="menuitem" onClick={onUploadFiles}><Upload size={15} /><span><strong>Upload files</strong><small>Select one or more text files</small></span></button>
                  <button role="menuitem" onClick={onUploadFolder}><FolderOpen size={15} /><span><strong>Upload folder</strong><small>Preserve a codebase structure</small></span></button>
                </div>}
              </div>
              <button onClick={onRenameSelected} disabled={!selectedTreeEntry.path} title={selectedTreeEntry.path ? `Rename ${selectedTreeEntry.path}` : "Select a file or folder to rename"} aria-label="Rename selected file or folder"><Pencil size={15} /></button>
              <button onClick={onDeleteSelected} disabled={!selectedTreeEntry.path} title={selectedTreeEntry.path ? `Delete ${selectedTreeEntry.path}` : "Select a file or folder to delete"} aria-label="Delete selected file or folder"><Trash2 size={15} /></button>
              <button onClick={onCreateFolder} title="New folder" aria-label="Create folder"><FolderPlus size={16} /></button>
              <button onClick={onCreateFile} title="New file" aria-label="Create file"><FilePlus2 size={16} /></button>
              {serverMode && <button className="terminal-launch" onClick={onOpenTerminal} title="Open server terminal" aria-label="Open server terminal"><TerminalSquare size={16} /></button>}
            </div>
            <nav className="sidebar-file-tree file-tree" aria-label="Workspace file explorer" role="tree">
              {explorerRows.map((row) => {
                if (row.kind === "directory") {
                  const expanded = expandedFolders.includes(row.path);
                  return (
                    <button type="button" role="treeitem" aria-expanded={expanded} aria-selected={selectedTreeEntry.kind === "directory" && selectedTreeEntry.path === row.path} key={`sidebar-directory:${row.path}`} className={`tree-row directory ${selectedTreeEntry.kind === "directory" && selectedTreeEntry.path === row.path ? "selected" : ""}`} style={{ paddingLeft: 8 + row.depth * 16 }} title={row.path} onClick={() => onToggleFolder(row.path)}>
                      {expanded ? <ChevronDown className="tree-chevron" size={14} /> : <ChevronRight className="tree-chevron" size={14} />}
                      {expanded ? <FolderOpen className="tree-folder" size={16} /> : <Folder className="tree-folder" size={16} />}
                      <span>{row.name}</span>
                    </button>
                  );
                }
                const file = files.find((candidate) => candidate.path === row.path);
                if (!file) return null;
                return (
                  <button type="button" role="treeitem" aria-selected={selectedTreeEntry.kind === "file" && selectedTreeEntry.path === file.path} key={`sidebar-file:${file.path}`} className={`tree-row file ${file.path === activePath ? "active" : ""} ${selectedTreeEntry.kind === "file" && selectedTreeEntry.path === file.path ? "selected" : ""}`} style={{ paddingLeft: 24 + row.depth * 16 }} title={file.path} onClick={() => onOpenFile(file.path)}>
                    <FileGlyph language={file.language} /><span>{row.name}</span>{file.version > 1 && <i />}
                  </button>
                );
              })}
              {explorerRows.length === 0 && <p>This workspace is empty. Create a file or connect another workspace.</p>}
            </nav>
          </section>
        ) : activeView === "memory" ? (
          <div className="sidebar-panel sidebar-memory-editor-tree" ref={memoryTreeRef} />
        ) : (
          <MemoryVaultSidebar activeWorkspaceKey={activeWorkspaceKey} onOpen={onOpenMemory} />
        )}
      </div>

      {codeWorkspaceEnabled && <>
        <button
          className="sidebar-settings-row"
          onClick={(event) => {
            event.currentTarget.focus();
            onOpenSettings(event.currentTarget);
          }}
        ><Settings size={16} /><span>Settings</span></button>
        <button className="account-row" onClick={onOpenProfile}>
          <div className="account-avatar">{profileInitial}</div>
          <span>{profileDisplayName}</span>
          <ChevronRight className="account-help" size={14} />
        </button>
      </>}
    </aside>
  );

  return (
    <div className="sidebar-layer">
      {sidebar}
      {showScrim && <button type="button" className="sidebar-scrim" onClick={onClose} aria-label="Close navigation" />}
    </div>
  );
});
