"use client";

import { useEffect, useRef } from "react";
import {
  ArrowLeft,
  ArrowLeftRight,
  ArrowRight,
  Check,
  Code2,
  Columns2,
  Columns3,
  Globe2,
  GripVertical,
  MessageSquarePlus,
  PanelTop,
  PanelsTopLeft,
  X,
} from "lucide-react";
import {
  WORKSPACE_PANE_KINDS,
  isCodeWorkspacePane,
  type WorkspaceLayout,
  type WorkspacePaneKind,
} from "@/lib/workspace-layout";

export const WORKSPACE_PANE_LABELS: Record<WorkspacePaneKind, string> = {
  ide: "IDE",
  chat: "Chat",
  browser: "Browser",
  "ide-secondary": "IDE 2",
  "chat-secondary": "Chat 2",
};

export function WorkspacePaneGlyph({ kind, size = 14 }: { kind: WorkspacePaneKind; size?: number }) {
  if (kind === "browser") return <Globe2 size={size} />;
  if (kind === "chat" || kind === "chat-secondary") return <MessageSquarePlus size={size} />;
  if (kind === "ide-secondary") return <PanelTop size={size} />;
  return <Code2 size={size} />;
}

type WorkspaceLayoutMenuProps = {
  codeWorkspaceEnabled: boolean;
  open: boolean;
  layout: WorkspaceLayout;
  draggedPane: WorkspacePaneKind | null;
  onOpenChange: (open: boolean) => void;
  onPreset: (panes: WorkspacePaneKind[]) => void;
  onTogglePane: (kind: WorkspacePaneKind) => void;
  onMovePane: (kind: WorkspacePaneKind, direction: -1 | 1) => void;
  onMovePaneTo: (source: WorkspacePaneKind, target: WorkspacePaneKind) => void;
  onDraggedPaneChange: (kind: WorkspacePaneKind | null) => void;
};

const PRESETS: Array<{
  panes: WorkspacePaneKind[];
  label: string;
  detail: string;
  icon: typeof Code2;
}> = [
  { panes: ["chat"], label: "Chat", detail: "Conversation only", icon: MessageSquarePlus },
  { panes: ["browser"], label: "Browser", detail: "Full-width research", icon: Globe2 },
  { panes: ["ide", "chat"], label: "Code + chat", detail: "Editor beside agent", icon: Columns2 },
  { panes: ["browser", "chat"], label: "Browser + chat", detail: "Research beside agent", icon: Globe2 },
  { panes: ["ide", "browser"], label: "Code + browser", detail: "Editor beside research", icon: PanelsTopLeft },
  { panes: ["ide", "chat", "browser"], label: "All three", detail: "Code, chat, browser", icon: Columns3 },
  { panes: ["chat", "chat-secondary"], label: "Two chats", detail: "Parallel conversations", icon: MessageSquarePlus },
  { panes: ["ide", "ide-secondary"], label: "Two editors", detail: "Independent file views", icon: Code2 },
];

export function WorkspaceLayoutMenu({
  codeWorkspaceEnabled,
  open,
  layout,
  draggedPane,
  onOpenChange,
  onPreset,
  onTogglePane,
  onMovePane,
  onMovePaneTo,
  onDraggedPaneChange,
}: WorkspaceLayoutMenuProps) {
  const openerRef = useRef<HTMLButtonElement>(null);
  const initialFocusRef = useRef<HTMLButtonElement>(null);
  const wasOpenRef = useRef(false);
  const paneOrder = codeWorkspaceEnabled ? layout.order : layout.order.filter((kind) => !isCodeWorkspacePane(kind));

  useEffect(() => {
    if (open) {
      wasOpenRef.current = true;
      const frame = window.requestAnimationFrame(() => initialFocusRef.current?.focus());
      return () => window.cancelAnimationFrame(frame);
    }
    if (wasOpenRef.current) {
      wasOpenRef.current = false;
      openerRef.current?.focus();
    }
  }, [open]);

  return (
    <div className="workspace-layout-control">
      <button
        ref={openerRef}
        className={`window-button ${open ? "selected" : ""}`}
        onClick={() => onOpenChange(!open)}
        title="Arrange workspace panes"
        aria-label="Arrange workspace panes"
        aria-haspopup="dialog"
        aria-expanded={open}
      >
        <PanelsTopLeft size={15} />
      </button>
      {open && <>
        <button
          className="workspace-layout-dismiss"
          onClick={() => onOpenChange(false)}
          aria-label="Close pane layout menu"
          tabIndex={-1}
        />
        <section
          className="workspace-layout-menu"
          role="dialog"
          aria-label="Workspace pane layout"
          onKeyDown={(event) => {
            if (event.key !== "Escape") return;
            event.preventDefault();
            event.stopPropagation();
            onOpenChange(false);
          }}
        >
          <header>
            <span><PanelsTopLeft size={14} /><strong>Workspace layout</strong></span>
            <button onClick={() => onOpenChange(false)} aria-label="Close pane layout menu"><X size={14} /></button>
          </header>
          <div className="workspace-layout-presets" role="group" aria-label="Pane layout presets">
            {PRESETS.filter(({ panes }) => codeWorkspaceEnabled || !panes.some(isCodeWorkspacePane)).map(({ panes, label, detail, icon: Icon }, index) => (
              <button
                key={panes.join("+")}
                ref={index === 0 ? initialFocusRef : undefined}
                onClick={() => onPreset(panes)}
              >
                <Icon size={15} />
                <span><strong>{label}</strong><small>{detail}</small></span>
              </button>
            ))}
          </div>
          <div className="workspace-layout-pane-list">
            <span>OPEN &amp; ORDER</span>
            {paneOrder.map((kind, index) => (
              <div
                key={kind}
                className={`${layout.open[kind] ? "open" : ""} ${draggedPane === kind ? "dragging" : ""}`}
                draggable
                onDragStart={(event) => {
                  onDraggedPaneChange(kind);
                  event.dataTransfer.effectAllowed = "move";
                  event.dataTransfer.setData("text/plain", kind);
                }}
                onDragEnd={() => onDraggedPaneChange(null)}
                onDragOver={(event) => {
                  if (draggedPane && draggedPane !== kind) event.preventDefault();
                }}
                onDrop={(event) => {
                  event.preventDefault();
                  const source = draggedPane ?? event.dataTransfer.getData("text/plain") as WorkspacePaneKind;
                  if (WORKSPACE_PANE_KINDS.includes(source)) onMovePaneTo(source, kind);
                  onDraggedPaneChange(null);
                }}
              >
                <span className="workspace-pane-grip" aria-hidden="true"><GripVertical size={13} /></span>
                <button className="workspace-pane-toggle" onClick={() => onTogglePane(kind)} aria-pressed={layout.open[kind]}>
                  <WorkspacePaneGlyph kind={kind} />
                  <span>{WORKSPACE_PANE_LABELS[kind]}</span>
                  {layout.open[kind] && <Check size={13} />}
                </button>
                <button disabled={index === 0} onClick={() => onMovePane(kind, -1)} aria-label={`Move ${kind} left`}><ArrowLeft size={13} /></button>
                <button disabled={index === paneOrder.length - 1} onClick={() => onMovePane(kind, 1)} aria-label={`Move ${kind} right`}><ArrowRight size={13} /></button>
              </div>
            ))}
          </div>
          <footer><ArrowLeftRight size={13} /><span>Drag separators to resize. Your layout is saved to this account.</span></footer>
        </section>
      </>}
    </div>
  );
}
