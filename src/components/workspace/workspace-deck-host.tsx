"use client";

import {
  forwardRef,
  memo,
  useCallback,
  useImperativeHandle,
  useMemo,
  useRef,
  useState,
} from "react";
import type { EditorFile } from "@/lib/editor-types";
import {
  CodeSearchDeck,
  PromptReactor,
  type CodeSearchResult,
  type PromptRecipe,
} from "@/components/vibe-tools";
import {
  WorkspaceCommandDeck,
  WorkspaceQuickFileDeck,
  type WorkspaceCommand,
} from "@/components/workspace/workspace-command-decks";

export interface WorkspaceDeckHostHandle {
  readonly openCommands: () => void;
  readonly toggleCommands: () => void;
  readonly openQuickFile: () => void;
  readonly openCodeSearch: () => void;
  readonly openPromptReactor: () => void;
  readonly closeAll: () => void;
}

export interface WorkspaceDeckHostProps {
  readonly codeWorkspaceEnabled: boolean;
  readonly commands: WorkspaceCommand[];
  readonly files: EditorFile[];
  readonly promptRecipes: PromptRecipe[];
  readonly onRunCommand: (commandId: string) => void;
  readonly onOpenFile: (path: string) => void;
  readonly onOpenSearchResult: (result: CodeSearchResult) => void;
  readonly onSelectPromptRecipe: (recipe: PromptRecipe) => void;
}

/**
 * Owns command-deck and quick-file presentation state so search keystrokes and
 * open/close transitions do not rerender Monaco, browser frames, or transcripts.
 */
export const WorkspaceDeckHost = memo(forwardRef<WorkspaceDeckHostHandle, WorkspaceDeckHostProps>(function WorkspaceDeckHost({
  codeWorkspaceEnabled,
  commands,
  files,
  promptRecipes,
  onRunCommand,
  onOpenFile,
  onOpenSearchResult,
  onSelectPromptRecipe,
}, ref) {
  const [activeDeck, setActiveDeck] = useState<"commands" | "quick-file" | "code-search" | "prompt-reactor" | null>(null);
  const [commandQuery, setCommandQuery] = useState("");
  const [commandActiveIndex, setCommandActiveIndex] = useState(0);
  const [quickFileQuery, setQuickFileQuery] = useState("");
  const [codeSearchQuery, setCodeSearchQuery] = useState("");
  const restoreFocusTargetRef = useRef<HTMLElement | null>(null);

  const rememberFocusTarget = useCallback(() => {
    if (restoreFocusTargetRef.current?.isConnected) return;
    const activeElement = document.activeElement;
    if (activeElement instanceof HTMLElement && activeElement !== document.body) {
      restoreFocusTargetRef.current = activeElement;
    }
  }, []);
  const dismissWithoutFocusRestore = useCallback(() => {
    setActiveDeck(null);
    restoreFocusTargetRef.current = null;
  }, []);
  const closeAll = useCallback(() => {
    setActiveDeck(null);
    const target = restoreFocusTargetRef.current;
    restoreFocusTargetRef.current = null;
    window.requestAnimationFrame(() => {
      if (target?.isConnected) target.focus();
    });
  }, []);

  const openCommands = useCallback(() => {
    if (!codeWorkspaceEnabled) return;
    rememberFocusTarget();
    setCommandQuery("");
    setCommandActiveIndex(0);
    setActiveDeck("commands");
  }, [codeWorkspaceEnabled, rememberFocusTarget]);
  const toggleCommands = useCallback(() => {
    if (!codeWorkspaceEnabled) return;
    if (activeDeck === "commands") {
      closeAll();
      return;
    }
    rememberFocusTarget();
    setCommandQuery("");
    setCommandActiveIndex(0);
    setActiveDeck("commands");
  }, [activeDeck, closeAll, codeWorkspaceEnabled, rememberFocusTarget]);
  const openQuickFile = useCallback(() => {
    if (!codeWorkspaceEnabled) return;
    rememberFocusTarget();
    setQuickFileQuery("");
    setActiveDeck("quick-file");
  }, [codeWorkspaceEnabled, rememberFocusTarget]);
  const openCodeSearch = useCallback(() => {
    if (!codeWorkspaceEnabled) return;
    rememberFocusTarget();
    setCodeSearchQuery("");
    setActiveDeck("code-search");
  }, [codeWorkspaceEnabled, rememberFocusTarget]);
  const openPromptReactor = useCallback(() => {
    if (!codeWorkspaceEnabled) return;
    rememberFocusTarget();
    setActiveDeck("prompt-reactor");
  }, [codeWorkspaceEnabled, rememberFocusTarget]);

  useImperativeHandle(ref, () => ({
    openCommands,
    toggleCommands,
    openQuickFile,
    openCodeSearch,
    openPromptReactor,
    closeAll,
  }), [closeAll, openCodeSearch, openCommands, openPromptReactor, openQuickFile, toggleCommands]);

  const visibleCommands = useMemo(() => {
    const query = commandQuery.trim().toLowerCase();
    if (!query) return commands;
    return commands.filter((command) => `${command.label} ${command.detail}`.toLowerCase().includes(query));
  }, [commandQuery, commands]);
  const visibleFiles = useMemo(() => {
    const query = quickFileQuery.trim().toLowerCase();
    if (!query) return files;
    return files.filter((file) => file.path.toLowerCase().includes(query));
  }, [files, quickFileQuery]);
  const codeSearchResults = useMemo<CodeSearchResult[]>(() => {
    const query = codeSearchQuery.trim().toLowerCase();
    if (!query) return [];
    const results: CodeSearchResult[] = [];
    for (const file of files) {
      const lines = file.content.split("\n");
      for (let index = 0; index < lines.length; index += 1) {
        if (!lines[index].toLowerCase().includes(query) && !(index === 0 && file.path.toLowerCase().includes(query))) continue;
        results.push({ path: file.path, line: index + 1, preview: lines[index].trim() || "[blank line]" });
        if (results.length >= 80) return results;
      }
    }
    return results;
  }, [codeSearchQuery, files]);

  const runCommand = useCallback((commandId: string) => {
    dismissWithoutFocusRestore();
    onRunCommand(commandId);
  }, [dismissWithoutFocusRestore, onRunCommand]);
  const openFile = useCallback((path: string) => {
    dismissWithoutFocusRestore();
    onOpenFile(path);
  }, [dismissWithoutFocusRestore, onOpenFile]);
  const openSearchResult = useCallback((result: CodeSearchResult) => {
    dismissWithoutFocusRestore();
    onOpenSearchResult(result);
  }, [dismissWithoutFocusRestore, onOpenSearchResult]);
  const selectPromptRecipe = useCallback((recipe: PromptRecipe) => {
    dismissWithoutFocusRestore();
    onSelectPromptRecipe(recipe);
  }, [dismissWithoutFocusRestore, onSelectPromptRecipe]);

  if (activeDeck === "commands") {
    return (
      <WorkspaceCommandDeck
        codeWorkspaceEnabled={codeWorkspaceEnabled}
        query={commandQuery}
        activeIndex={commandActiveIndex}
        commands={visibleCommands}
        onQueryChange={setCommandQuery}
        onActiveIndexChange={setCommandActiveIndex}
        onRun={runCommand}
        onClose={closeAll}
      />
    );
  }

  if (activeDeck === "quick-file") {
    return (
      <WorkspaceQuickFileDeck
        query={quickFileQuery}
        files={visibleFiles}
        onQueryChange={setQuickFileQuery}
        onOpen={openFile}
        onClose={closeAll}
      />
    );
  }

  if (activeDeck === "code-search") {
    return (
      <CodeSearchDeck
        open
        query={codeSearchQuery}
        results={codeSearchResults}
        onQuery={setCodeSearchQuery}
        onOpenResult={openSearchResult}
        onClose={closeAll}
      />
    );
  }

  if (activeDeck === "prompt-reactor") {
    return (
      <PromptReactor
        open
        recipes={promptRecipes}
        onSelect={selectPromptRecipe}
        onClose={closeAll}
      />
    );
  }

  return null;
}));

WorkspaceDeckHost.displayName = "WorkspaceDeckHost";
