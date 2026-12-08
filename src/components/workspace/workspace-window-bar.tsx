"use client";

import {
  Activity,
  ArrowLeft,
  ArrowRight,
  Code2,
  Command,
  Globe2,
  Maximize2,
  Menu,
  PanelLeft,
  Settings,
} from "lucide-react";
import { PrimaryChatActions } from "@/components/chat/primary-chat-chrome";
import type { WorkspaceLayout, WorkspacePaneKind } from "@/lib/workspace-layout";
import { WorkspaceLayoutMenu } from "@/components/workspace/workspace-layout-menu";

type WorkspaceWindowBarProps = {
  codeWorkspaceEnabled: boolean;
  modelReady: boolean;
  title: string;
  chat?: {
    events: { shareChat: () => void; focusChat: () => void };
    hasMessages: boolean;
  };
  focusMode: boolean;
  sidebarOpen: boolean;
  browserOpen: boolean;
  ideOpen: boolean;
  layoutMenuOpen: boolean;
  layout: WorkspaceLayout;
  draggedPane: WorkspacePaneKind | null;
  onToggleSidebar: () => void;
  onOpenPulse: (opener: HTMLElement) => void;
  onOpenCommands: () => void;
  onFocusModeChange: (active: boolean) => void;
  onLayoutMenuOpenChange: (open: boolean) => void;
  onLayoutPreset: (panes: WorkspacePaneKind[]) => void;
  onTogglePane: (kind: WorkspacePaneKind) => void;
  onMovePane: (kind: WorkspacePaneKind, direction: -1 | 1) => void;
  onMovePaneTo: (source: WorkspacePaneKind, target: WorkspacePaneKind) => void;
  onDraggedPaneChange: (kind: WorkspacePaneKind | null) => void;
  onOpenSettings: (opener?: HTMLElement | null) => void;
};

export function WorkspaceWindowBar({
  codeWorkspaceEnabled,
  modelReady,
  title,
  chat,
  focusMode,
  sidebarOpen,
  browserOpen,
  ideOpen,
  layoutMenuOpen,
  layout,
  draggedPane,
  onToggleSidebar,
  onOpenPulse,
  onOpenCommands,
  onFocusModeChange,
  onLayoutMenuOpenChange,
  onLayoutPreset,
  onTogglePane,
  onMovePane,
  onMovePaneTo,
  onDraggedPaneChange,
  onOpenSettings,
}: WorkspaceWindowBarProps) {
  if (!codeWorkspaceEnabled) return (
    <header className="window-bar">
      <div className="window-nav">
        <button type="button" className="window-button sidebar-toggle" onClick={onToggleSidebar} title="Toggle navigation" aria-label="Toggle navigation" aria-expanded={sidebarOpen}>
          <PanelLeft size={17} aria-hidden />
        </button>
      </div>
      <span className="window-title">{title}</span>
      {chat && <PrimaryChatActions companion canShare={chat.hasMessages} canFocusChat={browserOpen}
        onShare={chat.events.shareChat} onFocusChat={chat.events.focusChat} />}
    </header>
  );
  return (
    <header className="window-bar">
      <div className="window-nav">
        <button className="window-button sidebar-toggle" onClick={onToggleSidebar} title="Toggle navigation"><Menu size={15} /></button>
        <button className="window-button history-back" title="Back" onClick={() => window.history.back()}><ArrowLeft size={15} /></button>
        <button className="window-button muted history-forward" title="Forward" onClick={() => window.history.forward()}><ArrowRight size={15} /></button>
      </div>
      <button className="window-title" onClick={(event) => onOpenPulse(event.currentTarget)} title="Open Status" aria-label="Open Status">
        <span className={`connection-dot ${modelReady ? "online" : ""}`} />
        {title}
        <Activity size={12} />
      </button>
      <div className="window-controls">
        <button
          className="window-button"
          title="Open Command Deck"
          onClick={(event) => {
            event.currentTarget.focus();
            onOpenCommands();
          }}
        ><Command size={15} /></button>
        <button className={`window-button focus-toggle ${focusMode ? "selected" : ""}`} title={focusMode ? "Leave focus field" : "Enter focus field"} onClick={() => onFocusModeChange(!focusMode)}><Maximize2 size={15} /></button>
        <WorkspaceLayoutMenu
          codeWorkspaceEnabled={codeWorkspaceEnabled}
          open={layoutMenuOpen}
          layout={layout}
          draggedPane={draggedPane}
          onOpenChange={onLayoutMenuOpenChange}
          onPreset={onLayoutPreset}
          onTogglePane={onTogglePane}
          onMovePane={onMovePane}
          onMovePaneTo={onMovePaneTo}
          onDraggedPaneChange={onDraggedPaneChange}
        />
        <button className={`window-button ${browserOpen ? "selected" : ""}`} onClick={() => onTogglePane("browser")} title={browserOpen ? "Close agent browser" : "Open agent browser"} aria-label={browserOpen ? "Show agent browser" : "Open agent browser"}><Globe2 size={15} /></button>
        {codeWorkspaceEnabled && <button className={`window-button ${ideOpen ? "selected" : ""}`} onClick={() => onTogglePane("ide")} title={ideOpen ? "Close IDE" : "Open IDE"} aria-label={ideOpen ? "Show IDE" : "Open IDE"}><Code2 size={15} /></button>}
        <button
          className="window-button"
          title="Open Settings"
          aria-label="Open Settings"
          onClick={(event) => {
            // Keep focus recovery deterministic in Safari, where pointer-activated
            // buttons do not receive focus unless the application requests it.
            event.currentTarget.focus();
            onOpenSettings(event.currentTarget);
          }}
        ><Settings size={15} /></button>
      </div>
    </header>
  );
}
