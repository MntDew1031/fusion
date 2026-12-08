"use client";

import {
  AlignLeft,
  CircleAlert,
  Code2,
  Database,
  Download,
  Eye,
  FileDiff,
  FilePlus2,
  FileSearch,
  FolderPlus,
  Gauge,
  Globe2,
  History,
  Import,
  ListTree,
  Maximize2,
  MessageSquarePlus,
  Network,
  Orbit,
  PanelLeft,
  PanelRight,
  Search,
  Share2,
  UserRound,
} from "lucide-react";
import { useEffect, useMemo } from "react";
import type { WorkspaceCommand } from "@/components/workspace/workspace-command-decks";
import { useStableEvent } from "@/hooks/use-stable-event";
import type { WorkspacePaneKind } from "@/lib/workspace-layout";

export interface WorkspaceCommandActions {
  readonly newChat: () => void;
  readonly togglePane: (pane: WorkspacePaneKind) => void;
  readonly toggleIdeShortcut: () => void;
  readonly flipEditor: () => void;
  readonly createFile: () => void;
  readonly createFolder: () => void;
  readonly openModels: () => void;
  readonly openConnections: () => void;
  readonly openProfile: () => void;
  readonly openPulse: () => void;
  readonly openChanges: () => void;
  readonly openProblems: () => void;
  readonly formatDocument: () => void;
  readonly openSymbols: () => void;
  readonly exportSession: () => void;
  readonly shareConversation: () => void;
  readonly openQuickFile: () => void;
  readonly openCodeSearch: () => void;
  readonly openPromptReactor: () => void;
  readonly openPreview: () => void;
  readonly openWorkspaceVault: () => void;
  readonly exportWorkspace: () => void;
  readonly importWorkspace: () => void;
  readonly openRunLedger: () => void;
  readonly toggleFocus: () => void;
  readonly toggleCommands: () => void;
  readonly saveActiveFile: () => void;
  readonly closeTransientSurfaces: () => void;
}

export interface WorkspaceCommandControllerOptions {
  readonly codeWorkspaceEnabled: boolean;
  readonly ideOpen: boolean;
  readonly browserOpen: boolean;
  readonly editorSide: "left" | "right";
  readonly focusMode: boolean;
  readonly problemCount: number;
  readonly actions: WorkspaceCommandActions;
}

const codeWorkspaceCommands = new Set([
  "toggle-ide", "flip-editor", "new-file", "new-folder", "prompt-reactor", "preview",
  "search-code", "workspace-vault", "changes", "problems", "format-document",
  "symbol-outline", "connections", "export-workspace", "import-workspace", "quick-file", "focus",
]);

export function useWorkspaceCommandController({
  codeWorkspaceEnabled,
  ideOpen,
  browserOpen,
  editorSide,
  focusMode,
  problemCount,
  actions,
}: WorkspaceCommandControllerOptions) {
  const runCommand = useStableEvent((command: string) => {
    if (!codeWorkspaceEnabled && codeWorkspaceCommands.has(command)) return;
    switch (command) {
      case "new-chat": actions.newChat(); break;
      case "toggle-ide": actions.togglePane("ide"); break;
      case "toggle-browser": actions.togglePane("browser"); break;
      case "flip-editor": actions.flipEditor(); break;
      case "new-file": actions.createFile(); break;
      case "new-folder": actions.createFolder(); break;
      case "models": actions.openModels(); break;
      case "connections": actions.openConnections(); break;
      case "profile": actions.openProfile(); break;
      case "pulse": actions.openPulse(); break;
      case "changes": actions.openChanges(); break;
      case "problems": actions.openProblems(); break;
      case "format-document": actions.formatDocument(); break;
      case "symbol-outline": actions.openSymbols(); break;
      case "export": actions.exportSession(); break;
      case "share": actions.shareConversation(); break;
      case "quick-file": actions.openQuickFile(); break;
      case "search-code": actions.openCodeSearch(); break;
      case "prompt-reactor": actions.openPromptReactor(); break;
      case "preview": actions.openPreview(); break;
      case "workspace-vault": actions.openWorkspaceVault(); break;
      case "export-workspace": actions.exportWorkspace(); break;
      case "import-workspace": actions.importWorkspace(); break;
      case "ledger": actions.openRunLedger(); break;
      case "focus": actions.toggleFocus(); break;
    }
  });

  const commands = useMemo<WorkspaceCommand[]>(() => ([
    { id: "new-chat", label: "Ignite new session", detail: "Create a clean Mastra memory thread", shortcut: "⌘N", icon: MessageSquarePlus },
    { id: "toggle-ide", label: ideOpen ? "Close code chamber" : "Open code chamber", detail: "Toggle the Monaco workbench", shortcut: "⌘⇧I", icon: Code2 },
    { id: "toggle-browser", label: browserOpen ? "Close agent browser" : "Open agent browser", detail: "Watch and operate the agent's isolated Chromium session", shortcut: "", icon: Globe2 },
    { id: "flip-editor", label: `Move IDE to the ${editorSide === "left" ? "right" : "left"}`, detail: "Flip the code and conversation panes", shortcut: "", icon: editorSide === "left" ? PanelRight : PanelLeft },
    { id: "new-file", label: "Create workspace file", detail: "Add a contained file without a browser prompt", shortcut: "", icon: FilePlus2 },
    { id: "new-folder", label: "Create workspace folder", detail: "Add a real browser or server directory", shortcut: "", icon: FolderPlus },
    { id: "prompt-reactor", label: "Open Prompt Reactor", detail: "Load a strong brief for a common vibe-coding job", shortcut: "⌘J", icon: Code2 },
    { id: "preview", label: "Open Live Preview", detail: "Render the HTML workspace entry inside a sandbox", shortcut: "⌘↵", icon: Eye },
    { id: "search-code", label: "Search workspace contents", detail: "Find exact text across every loaded file", shortcut: "⌘⇧G", icon: Search },
    { id: "workspace-vault", label: "Open browser backup & restore", detail: "Local snapshots and portable browser-workspace bundles", shortcut: "", icon: Database },
    { id: "pulse", label: "Open Status", detail: "View model, memory, browser, and approval status", shortcut: "", icon: Gauge },
    { id: "changes", label: "Inspect change lattice", detail: "Review modified files in the current workspace", shortcut: "", icon: FileDiff },
    { id: "problems", label: "Open Problems panel", detail: `${problemCount} diagnostic${problemCount === 1 ? "" : "s"} across loaded editor files`, shortcut: "⌘⇧M", icon: CircleAlert },
    { id: "format-document", label: "Format active document", detail: "Run the editor formatter without using AI", shortcut: "⇧⌥F", icon: AlignLeft },
    { id: "symbol-outline", label: "Go to symbol in active file", detail: "Navigate functions, classes, and declarations", shortcut: "⌘⇧O", icon: ListTree },
    { id: "models", label: "Configure model reactor", detail: "Ollama, LiteLLM, llama.cpp, or hosted APIs", shortcut: "", icon: Orbit },
    { id: "connections", label: "Configure workspace and gateway", detail: "Browser/server files and Envoy status", shortcut: "", icon: Network },
    { id: "export", label: "Export session transcript", detail: "Download the current session as Markdown", shortcut: "", icon: Download },
    { id: "share", label: "Share or export conversation", detail: "Create a revocable private snapshot or portable JSON", shortcut: "", icon: Share2 },
    { id: "export-workspace", label: "Export workspace bundle", detail: "Download every browser-workspace file as .fusion.json", shortcut: "", icon: Download },
    { id: "import-workspace", label: "Import workspace bundle", detail: "Open a portable .fusion.json browser workspace", shortcut: "", icon: Import },
    { id: "profile", label: "Open profile and activity", detail: "Identity, streaks, and the activity heatmap", shortcut: "", icon: UserRound },
    { id: "quick-file", label: "Quick-open workspace file", detail: "Jump across the code field by path", shortcut: "⌘P", icon: FileSearch },
    { id: "ledger", label: "Open Run Ledger", detail: "Inspect tool calls, approvals, and message flow", shortcut: "", icon: History },
    { id: "focus", label: focusMode ? "Leave focus field" : "Enter focus field", detail: "Collapse navigation and maximize the active workspace", shortcut: "⌘⇧F", icon: Maximize2 },
  ] satisfies WorkspaceCommand[]).filter(({ id }) => codeWorkspaceEnabled || !codeWorkspaceCommands.has(id)), [browserOpen, codeWorkspaceEnabled, editorSide, focusMode, ideOpen, problemCount]);

  const handleShortcut = useStableEvent((event: globalThis.KeyboardEvent) => {
    const commandKey = event.metaKey || event.ctrlKey;
    const key = event.key.toLowerCase();
    if (commandKey && key === "n") { event.preventDefault(); actions.newChat(); }
    if (event.key === "Escape") actions.closeTransientSurfaces();
    if (!codeWorkspaceEnabled) return;
    if (commandKey && key === "k") { event.preventDefault(); actions.toggleCommands(); }
    if (commandKey && event.shiftKey && key === "f") { event.preventDefault(); actions.toggleFocus(); }
    if (commandKey && event.shiftKey && key === "i") { event.preventDefault(); actions.toggleIdeShortcut(); }
    if (commandKey && key === "p") { event.preventDefault(); actions.openQuickFile(); }
    if (commandKey && key === "j") { event.preventDefault(); actions.openPromptReactor(); }
    if (commandKey && event.shiftKey && key === "g") { event.preventDefault(); actions.openCodeSearch(); }
    if (commandKey && key === "s") { event.preventDefault(); actions.saveActiveFile(); }
    if (commandKey && event.shiftKey && key === "m") { event.preventDefault(); actions.openProblems(); }
    if (event.shiftKey && event.altKey && key === "f") { event.preventDefault(); actions.formatDocument(); }
    if (commandKey && event.shiftKey && key === "o") { event.preventDefault(); actions.openSymbols(); }
  });

  useEffect(() => {
    window.addEventListener("keydown", handleShortcut);
    return () => window.removeEventListener("keydown", handleShortcut);
  }, [handleShortcut]);

  return { commands, runCommand } as const;
}
