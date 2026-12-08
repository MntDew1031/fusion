"use client";

import { Globe2, MessagesSquare, Network, Settings } from "lucide-react";
import { useState } from "react";

type RailProps = {
  section: "chat" | "memory" | "browser" | null;
  onChat: () => void;
  onMemory: () => void;
  onBrowser: () => void;
  onSettings: (opener: HTMLElement) => void;
};

export function WorkspaceIconRail({ section, onChat, onMemory, onBrowser, onSettings }: RailProps) {
  return (
    <nav className="workspace-icon-rail" aria-label="Fusion">
      <button type="button" aria-label="Chat" title="Chat" aria-pressed={section === "chat"} onClick={onChat}><MessagesSquare aria-hidden size={20} strokeWidth={1.6} /></button>
      <button type="button" aria-label="Memory" title="Memory" aria-pressed={section === "memory"} onClick={onMemory}><Network aria-hidden size={20} strokeWidth={1.6} /></button>
      <button type="button" aria-label="Browser" title="Browser" aria-pressed={section === "browser"} onClick={onBrowser}><Globe2 aria-hidden size={20} strokeWidth={1.6} /></button>
      <button type="button" className="workspace-rail-settings" aria-label="Settings" title="Settings" onClick={(event) => {
        event.currentTarget.focus();
        onSettings(event.currentTarget);
      }}><Settings aria-hidden size={16} strokeWidth={1.6} /></button>
    </nav>
  );
}

export function WorkspaceSidebarResize() {
  const [value, setValue] = useState<number>();
  const [minimum, setMinimum] = useState<number>();
  const [maximum, setMaximum] = useState<number>();

  function resize(handle: HTMLDivElement, requested: (minimum: number, maximum: number, width: number) => number) {
    const shell = handle.parentElement;
    if (!shell) return;
    const style = getComputedStyle(shell);
    const lower = parseFloat(style.getPropertyValue("--spectrum-metric-sidebar-minimum"));
    const upper = parseFloat(style.getPropertyValue("--spectrum-metric-sidebar-maximum"));
    const sidebar = shell.querySelector(".app-sidebar");
    if (!sidebar || !Number.isFinite(lower) || !Number.isFinite(upper)) return;
    const width = Math.round(Math.max(lower, Math.min(upper, requested(lower, upper, sidebar.getBoundingClientRect().width))));
    shell.style.setProperty("--navigation-width", width + "px");
    setMinimum(lower);
    setMaximum(upper);
    setValue(width);
  }

  return <div
    className="navigation-resize"
    role="separator"
    aria-label="Sidebar width"
    aria-orientation="vertical"
    aria-valuemin={minimum}
    aria-valuemax={maximum}
    aria-valuenow={value}
    tabIndex={0}
    onFocus={(event) => resize(event.currentTarget, (_lower, _upper, width) => width)}
    onPointerDown={(event) => {
      if (event.button === 0) event.currentTarget.setPointerCapture(event.pointerId);
    }}
    onPointerMove={(event) => {
      if (!event.currentTarget.hasPointerCapture(event.pointerId)) return;
      const start = event.currentTarget.parentElement?.querySelector(".app-sidebar")?.getBoundingClientRect().left;
      if (start !== undefined) resize(event.currentTarget, () => event.clientX - start);
    }}
    onKeyDown={(event) => {
      const key = event.key;
      if (!["ArrowLeft", "ArrowRight", "Home", "End"].includes(key)) return;
      event.preventDefault();
      resize(event.currentTarget, (lower, upper, width) => {
        if (key === "Home") return lower;
        if (key === "End") return upper;
        return width + (key === "ArrowRight" ? 8 : -8);
      });
    }}
  />;
}
