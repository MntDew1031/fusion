"use client";

import { Ellipsis } from "lucide-react";
import { useEffect, useId, useRef, useState, type ReactNode } from "react";

interface SidebarMenuItem {
  label: string;
  icon: ReactNode;
  onSelect?: () => void;
  children?: readonly SidebarMenuItem[];
  checked?: boolean;
  separatorBefore?: boolean;
}

export function WorkspaceSidebarMenu({ label, title = label, items, triggerContent, className, disabled }: {
  label: string;
  title?: string;
  items: readonly SidebarMenuItem[];
  triggerContent?: ReactNode;
  className?: string;
  disabled?: boolean;
}) {
  const [open, setOpen] = useState(false);
  const [submenu, setSubmenu] = useState<SidebarMenuItem | null>(null);
  const root = useRef<HTMLDivElement>(null);
  const trigger = useRef<HTMLButtonElement>(null);
  const menu = useRef<HTMLDivElement>(null);
  const menuId = useId();

  useEffect(() => {
    if (!open) return;
    menu.current?.querySelector("button")?.focus();
    const dismissOutside = (event: PointerEvent) => {
      if (event.target instanceof Node && !root.current?.contains(event.target)) { setOpen(false); setSubmenu(null); }
    };
    document.addEventListener("pointerdown", dismissOutside, true);
    return () => document.removeEventListener("pointerdown", dismissOutside, true);
  }, [open, submenu]);

  const close = () => {
    setOpen(false);
    setSubmenu(null);
    trigger.current?.focus();
  };

  return (
    <div className={className ? `sidebar-options ${className}` : "sidebar-options"} ref={root} onBlur={(event) => {
      if (!event.currentTarget.contains(event.relatedTarget)) { setOpen(false); setSubmenu(null); }
    }}>
      <button
        type="button"
        ref={trigger}
        aria-label={label}
        title={title}
        aria-haspopup="menu"
        aria-expanded={open}
        aria-controls={open ? menuId : undefined}
        disabled={disabled}
        onClick={() => open ? close() : setOpen(true)}
        onKeyDown={(event) => {
          if (event.key === "ArrowDown") {
            event.preventDefault();
            setOpen(true);
          }
        }}
      >{triggerContent ?? <Ellipsis size={16} />}</button>
      {open && <div className="sidebar-options-menu" id={menuId} ref={menu} role="menu" aria-label={submenu?.label ?? label} onKeyDown={(event) => {
        if (event.key === "Escape") {
          event.preventDefault();
          event.stopPropagation();
          close();
          return;
        }
        if (!["ArrowDown", "ArrowUp", "Home", "End"].includes(event.key)) return;
        event.preventDefault();
        const buttons = Array.from(event.currentTarget.querySelectorAll("button"));
        const current = buttons.indexOf(document.activeElement as HTMLButtonElement);
        const next = event.key === "Home" ? 0 : event.key === "End" ? buttons.length - 1
          : (current + (event.key === "ArrowDown" ? 1 : -1) + buttons.length) % buttons.length;
        buttons[next]?.focus();
      }}>
        {(submenu?.children ?? items).map((item) => <div key={item.label} role="none">
          {item.separatorBefore && <div className="sidebar-options-divider" role="separator" />}
          <button type="button" role={item.checked === undefined ? "menuitem" : "menuitemradio"} aria-checked={item.checked} tabIndex={-1} onClick={() => {
          if (item.children) { setSubmenu(item); return; }
          close();
          item.onSelect?.();
        }}>{item.icon}<span>{item.label}</span></button></div>)}
      </div>}
    </div>
  );
}
