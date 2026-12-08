"use client";

import { ChevronRight, Command, FileSearch, FileText, Search, X, type LucideIcon } from "lucide-react";
import type { EditorFile } from "@/lib/editor-types";

export type WorkspaceCommand = {
  id: string;
  label: string;
  detail: string;
  shortcut: string;
  icon: LucideIcon;
};

type WorkspaceCommandDeckProps = {
  codeWorkspaceEnabled: boolean;
  query: string;
  activeIndex: number;
  commands: WorkspaceCommand[];
  onQueryChange: (query: string) => void;
  onActiveIndexChange: (index: number) => void;
  onRun: (id: string) => void;
  onClose: () => void;
};

export function WorkspaceCommandDeck({
  codeWorkspaceEnabled,
  query,
  activeIndex,
  commands,
  onQueryChange,
  onActiveIndexChange,
  onRun,
  onClose,
}: WorkspaceCommandDeckProps) {
  return (
    <div className="command-deck-backdrop" onMouseDown={onClose}>
      <section className="command-deck" role="dialog" aria-modal="true" aria-labelledby="command-deck-title" onMouseDown={(event) => event.stopPropagation()}>
        <header><Command size={16} /><div><span>&gt;_ FUSION</span><small id="command-deck-title">Command palette</small></div><button type="button" className="command-deck-close" onClick={onClose} aria-label="Close command palette" title="Close command palette"><X size={17} /></button></header>
        <label><Search size={15} /><input
          autoFocus
          role="combobox"
          aria-expanded="true"
          aria-controls="fusion-command-results"
          aria-activedescendant={commands[activeIndex] ? `command-${commands[activeIndex].id}` : undefined}
          value={query}
          onChange={(event) => { onQueryChange(event.target.value); onActiveIndexChange(0); }}
          onKeyDown={(event) => {
            if (event.key === "ArrowDown") {
              event.preventDefault();
              onActiveIndexChange(Math.min(activeIndex + 1, Math.max(commands.length - 1, 0)));
            }
            if (event.key === "ArrowUp") {
              event.preventDefault();
              onActiveIndexChange(Math.max(activeIndex - 1, 0));
            }
            if (event.key === "Enter" && commands[activeIndex]) {
              event.preventDefault();
              onRun(commands[activeIndex].id);
            }
          }}
          placeholder={codeWorkspaceEnabled ? "Search commands, files, and settings…" : "Search commands and settings…"}
        /></label>
        <div className="command-results" id="fusion-command-results" role="listbox" aria-label="Fusion commands">
          {commands.map(({ id, label, detail, shortcut, icon: Icon }, index) => (
            <button id={`command-${id}`} role="option" aria-selected={index === activeIndex} className={index === activeIndex ? "active" : ""} key={id} onMouseEnter={() => onActiveIndexChange(index)} onClick={() => onRun(id)}>
              <span className="command-icon"><Icon size={16} /></span>
              <span><strong>{label}</strong><small>{detail}</small></span>
              {shortcut && <kbd>{shortcut}</kbd>}
              <ChevronRight size={14} />
            </button>
          ))}
          {commands.length === 0 && <p>No route matches that signal.</p>}
        </div>
        <footer><span>↑↓ navigate · ↵ select · esc close</span><span>⌘K</span></footer>
      </section>
    </div>
  );
}

type WorkspaceQuickFileDeckProps = {
  query: string;
  files: EditorFile[];
  onQueryChange: (query: string) => void;
  onOpen: (path: string) => void;
  onClose: () => void;
};

function displayName(path: string) {
  return path.split("/").filter(Boolean).at(-1) ?? path;
}

export function WorkspaceQuickFileDeck({ query, files, onQueryChange, onOpen, onClose }: WorkspaceQuickFileDeckProps) {
  return (
    <div className="command-deck-backdrop" onMouseDown={onClose}>
      <section className="quick-file-deck" role="dialog" aria-modal="true" aria-labelledby="quick-file-title" onMouseDown={(event) => event.stopPropagation()}>
        <header><FileSearch size={18} /><div><span>Code field index</span><small id="quick-file-title">Quick-open a workspace file</small></div><button type="button" className="command-deck-close" onClick={onClose} aria-label="Close quick file"><X size={17} /></button></header>
        <label><Search size={15} /><input autoFocus value={query} onChange={(event) => onQueryChange(event.target.value)} onKeyDown={(event) => { if (event.key === "Enter" && files[0]) onOpen(files[0].path); }} placeholder="Type a path or filename…" /></label>
        <div className="quick-file-results">
          {files.map((file) => <button key={file.path} onClick={() => onOpen(file.path)}><FileText size={15} /><span><strong>{displayName(file.path)}</strong><small>{file.path}</small></span>{file.version > 1 && <em>R{file.version}</em>}<ChevronRight size={14} /></button>)}
          {files.length === 0 && <p>No file matches that path.</p>}
        </div>
      </section>
    </div>
  );
}
