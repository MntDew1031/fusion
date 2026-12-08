"use client";

import { Check, ChevronDown, HardDrive, MoveRight, Server, Settings } from "lucide-react";
import type { useChatServers } from "@/hooks/use-chat-servers";
import { WorkspaceSidebarMenu } from "@/components/workspace/workspace-sidebar-menu";

type ServerControls = ReturnType<typeof useChatServers>;

export function WorkspaceServerPicker({ state, onManage }: {
  state: ServerControls;
  onManage: () => void;
}) {
  if (!state.choices.length) return null;
  return <div className="workspace-server-picker">
    <WorkspaceSidebarMenu className="workspace-server-menu" label={`Server: ${state.selectedLabel}`}
      disabled={state.busy} triggerContent={<><Server size={14} /><span>{state.selectedLabel}</span><ChevronDown size={12} /></>}
      items={[
        ...state.choices.map(({ id, label }) => ({
          label, checked: state.selection === id,
          icon: state.selection === id ? <Check size={14} /> : <Server size={14} />,
          onSelect: () => void state.select(id),
        })),
        { label: "All servers", checked: state.selection === "all", separatorBefore: true,
          icon: state.selection === "all" ? <Check size={14} /> : <HardDrive size={14} />,
          onSelect: () => void state.select("all") },
        { label: "Manage servers…", icon: <Settings size={14} />, onSelect: onManage },
      ]} />
    {state.error && <small role="alert">{state.error}</small>}
  </div>;
}

export function ChatServerChip({ state, canMove }: { state: ServerControls; canMove: boolean }) {
  const destinations = state.choices.filter(({ id }) => id !== state.chatServerId);
  const title = state.showLocalDefault ? "New chats from All servers use This server." : undefined;
  const label = <><Server size={13} /><span>{state.chatLabel}</span></>;
  return <div className="chat-server-controls">
    {canMove && state.canMove && destinations.length > 0
      ? <WorkspaceSidebarMenu className="workspace-server-menu chat-server-menu" label={`Chat server: ${state.chatLabel}`}
        title={title} disabled={state.busy} triggerContent={<>{label}<ChevronDown size={12} /></>}
        items={[{ label: "Move to server…", icon: <MoveRight size={14} />, children: destinations.map(({ id, label }) => ({
          label, icon: <Server size={14} />, onSelect: () => void state.move(id),
        })) }]} />
      : <span className="chat-server-label" aria-label={`Chat server: ${state.chatLabel}`} title={title}>{label}</span>}
    {state.assignmentLabel && <button type="button" className="chat-server-confirm" aria-label={`Assign to ${state.assignmentLabel}`} onClick={state.confirmAssignment}>
      <Check size={13} aria-hidden="true" /><span>Assign to {state.assignmentLabel}</span>
    </button>}
  </div>;
}
