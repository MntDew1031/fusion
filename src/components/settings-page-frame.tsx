"use client";

import { ArrowLeft, X } from "lucide-react";
import { useLayoutEffect, useRef, type ReactNode } from "react";
import { FusionWordmark } from "@/components/fusion-wordmark";

export function SettingsDialog({
  titleId,
  showSectionOnPhone,
  navigation,
  onBack,
  onClose,
  children,
}: {
  titleId?: string;
  showSectionOnPhone: boolean;
  navigation: ReactNode;
  onBack: () => void;
  onClose: () => void;
  children: ReactNode;
}) {
  const dialogRef = useRef<HTMLDialogElement>(null);
  const backRef = useRef<HTMLButtonElement>(null);

  useLayoutEffect(() => {
    const dialog = dialogRef.current;
    if (!dialog) return;
    dialog.showModal();
    return () => dialog.close();
  }, []);

  useLayoutEffect(() => {
    const back = backRef.current;
    const current = dialogRef.current?.querySelector<HTMLButtonElement>('nav button[aria-current="page"]');
    const target = back?.offsetParent ? back : current;
    target?.focus();
  }, [showSectionOnPhone, titleId]);

  return (
    <dialog
      ref={dialogRef}
      className="mac-settings-frame"
      data-phone-page={showSectionOnPhone}
      aria-label={titleId ? undefined : "Settings"}
      aria-labelledby={titleId}
      onCancel={(event) => { event.preventDefault(); onClose(); }}
      onKeyDown={(event) => {
        event.stopPropagation();
        if (event.key !== "Tab" || event.defaultPrevented) return;
        const controls = Array.from(event.currentTarget.querySelectorAll<HTMLElement>(
          "button, a[href], input, select, textarea, summary, [tabindex]",
        )).filter((control) =>
          control.tabIndex >= 0 && !control.matches(":disabled") && control.getClientRects().length > 0
          && getComputedStyle(control).visibility === "visible",
        );
        const first = controls[0];
        const last = controls.at(-1);
        if (event.shiftKey ? document.activeElement === first : document.activeElement === last) {
          event.preventDefault();
          (event.shiftKey ? last : first)?.focus();
        }
      }}
      onMouseDown={(event) => {
        if (event.target !== event.currentTarget) return;
        const { left, right, top, bottom } = event.currentTarget.getBoundingClientRect();
        if (event.clientX < left || event.clientX > right || event.clientY < top || event.clientY > bottom) onClose();
      }}
    >
      <header className="mac-settings-titlebar">
        <button ref={backRef} type="button" className="mac-settings-back" aria-label="Back to Settings sections" onClick={onBack}>
          <ArrowLeft size={18} aria-hidden="true" />
        </button>
        <FusionWordmark />
        <span>Settings</span>
        <button type="button" className="mac-settings-close" aria-label="Close settings" onClick={onClose}>
          <X size={18} aria-hidden="true" />
        </button>
      </header>
      {navigation}
      {children}
    </dialog>
  );
}

export function SettingsPageFrame({ className, children }: { className: string; children: ReactNode }) {
  return <div className={`mac-settings-page ${className}`}>{children}</div>;
}
