import { Command, Keyboard, X } from "lucide-react";
import { useEffect, useRef, useState } from "react";

export interface ComposerShortcutGuideProps {
  readonly codeWorkspaceEnabled: boolean;
  onOpenCommandDeck: () => void;
}

const SHORTCUTS = [
  { keys: ["Enter"], label: "Send message" },
  { keys: ["Shift", "Enter"], label: "Start a new line" },
  { keys: ["⌘/Ctrl", "Enter"], label: "Open Live Preview" },
  { keys: ["⌘/Ctrl", "K"], label: "Open Command Deck" },
] as const;

export function ComposerShortcutGuide({ codeWorkspaceEnabled, onOpenCommandDeck }: ComposerShortcutGuideProps) {
  const [open, setOpen] = useState(false);
  const openerRef = useRef<HTMLButtonElement>(null);
  const closeRef = useRef<HTMLButtonElement>(null);
  const wasOpenRef = useRef(false);
  const restoreOnCloseRef = useRef(true);

  useEffect(() => {
    if (open) {
      wasOpenRef.current = true;
      restoreOnCloseRef.current = true;
      const frame = window.requestAnimationFrame(() => closeRef.current?.focus());
      return () => window.cancelAnimationFrame(frame);
    }

    if (wasOpenRef.current) {
      wasOpenRef.current = false;
      if (restoreOnCloseRef.current) openerRef.current?.focus();
    }
  }, [open]);

  const openCommandDeck = () => {
    restoreOnCloseRef.current = false;
    setOpen(false);
    onOpenCommandDeck();
  };

  return (
    <div
      className="composer-shortcut-guide"
      onKeyDown={(event) => {
        if (event.key !== "Escape") return;
        event.preventDefault();
        event.stopPropagation();
        setOpen(false);
      }}
    >
      {open && <button type="button" className="composer-shortcut-dismiss" aria-label="Close keyboard shortcuts" onClick={() => setOpen(false)} />}
      <button
        ref={openerRef}
        type="button"
        className="composer-shortcut-trigger"
        aria-haspopup="dialog"
        aria-expanded={open}
        aria-label="Keyboard shortcuts"
        title="Keyboard shortcuts"
        onClick={() => setOpen((current) => !current)}
      >
        <Keyboard size={16} />
      </button>
      {open && (
        <section className="composer-shortcut-popover" role="dialog" aria-modal="true" aria-label="Composer keyboard shortcuts">
          <header>
            <span><strong>Keyboard shortcuts</strong><small>Composer and workspace actions</small></span>
            <button ref={closeRef} type="button" aria-label="Close keyboard shortcuts" title="Close" onClick={() => setOpen(false)}><X size={15} /></button>
          </header>
          <dl>
            {SHORTCUTS.filter((shortcut) => codeWorkspaceEnabled || shortcut.label !== "Open Live Preview").map((shortcut) => (
              <div key={shortcut.label}>
                <dt>{shortcut.keys.map((key) => <kbd key={key}>{key}</kbd>)}</dt>
                <dd>{shortcut.label}</dd>
              </div>
            ))}
          </dl>
          <button type="button" className="composer-shortcut-command" onClick={openCommandDeck}>
            <Command size={15} /><span><strong>Open Command Deck</strong><small>Search every Fusion action</small></span>
          </button>
        </section>
      )}
    </div>
  );
}
