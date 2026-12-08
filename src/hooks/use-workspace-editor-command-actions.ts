"use client";

import type { OnMount } from "@monaco-editor/react";
import type { Dispatch, RefObject, SetStateAction } from "react";
import type { CodeSearchResult, PromptRecipe } from "@/components/vibe-tools";
import type { ServerWorkspaceDescriptor } from "@/hooks/use-workspace-connection-controller";
import type { FusionAgentMode } from "@/hooks/use-fusion-chat";
import { useStableEvent } from "@/hooks/use-stable-event";
import { WorkspaceConflictError } from "@/hooks/use-workspace-server-mutations";
import { canFormatDocument, formatDocument } from "@/lib/document-format";
import type { EditorFile } from "@/lib/editor-types";
import type { WorkspacePreference } from "@/lib/workspace-config";
import {
  setWorkspacePaneOpen,
  type WorkspaceLayout,
  type WorkspacePaneKind,
} from "@/lib/workspace-layout";

type MonacoEditor = Parameters<OnMount>[0];

export interface WorkspaceEditorCommandActionsOptions {
  readonly files: readonly EditorFile[];
  readonly activeFile: EditorFile;
  readonly hasActiveFile: boolean;
  readonly workspacePreference: WorkspacePreference;
  readonly serverWorkspace: ServerWorkspaceDescriptor;
  readonly editorRef: RefObject<MonacoEditor | null>;
  readonly writeServerFile: (file: EditorFile, overwrite: boolean) => Promise<void>;
  readonly recordActivity: () => void;
  readonly openFile: (path: string) => void;
  readonly setActiveView: (view: "chat") => void;
  readonly setIdeOpen: Dispatch<SetStateAction<boolean>>;
  readonly setWorkspaceLayout: Dispatch<SetStateAction<WorkspaceLayout>>;
  readonly setActiveMobilePane: Dispatch<SetStateAction<WorkspacePaneKind>>;
  readonly setAgentMode: Dispatch<SetStateAction<FusionAgentMode>>;
  readonly setInput: Dispatch<SetStateAction<string>>;
  readonly setAppSidebarOpen: Dispatch<SetStateAction<boolean>>;
  readonly closeLivePreview: () => void;
  readonly showNotice: (message: string) => void;
}

export function useWorkspaceEditorCommandActions(options: WorkspaceEditorCommandActionsOptions) {
  const saveWorkspaceFile = useStableEvent(async (path: string) => {
    const file = options.files.find((candidate) => candidate.path === path);
    if (!file) {
      options.showNotice("Create or open a file before saving.");
      return;
    }
    if (options.workspacePreference.mode !== "server") {
      options.showNotice("Browser workspace changes save automatically in this browser.");
      return;
    }
    try {
      await options.writeServerFile(file, true);
      options.recordActivity();
      options.showNotice(`${file.path} saved to ${options.serverWorkspace.label}.`);
    } catch (error) {
      options.showNotice(error instanceof WorkspaceConflictError
        ? `${file.path} changed on the server. Reload the workspace before deciding which version to keep.`
        : error instanceof Error ? error.message : "File could not be saved.");
    }
  });

  const saveActiveFile = useStableEvent(async () => {
    if (!options.hasActiveFile) {
      options.showNotice("Create or open a file before saving.");
      return;
    }
    await saveWorkspaceFile(options.activeFile.path);
  });

  const runEditorAction = useStableEvent(async (
    actionId: "editor.action.quickOutline",
    unavailableMessage: string,
  ) => {
    const editor = options.editorRef.current;
    const action = editor?.getAction(actionId);
    if (!options.hasActiveFile || !editor || !action?.isSupported()) {
      options.showNotice(unavailableMessage);
      return;
    }
    editor.focus();
    try {
      await action.run();
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      if (!message.toLowerCase().includes("canceled")) {
        options.showNotice(`Editor action stopped: ${message}`);
      }
    }
  });

  const formatActiveDocument = useStableEvent(async () => {
    const editor = options.editorRef.current;
    const model = editor?.getModel();
    if (!options.hasActiveFile || !editor || !model) {
      options.showNotice("Open a file before formatting a document.");
      return;
    }
    if (!canFormatDocument(options.activeFile.language)) {
      options.showNotice(`Fusion does not have a formatter for ${options.activeFile.language} files yet.`);
      return;
    }
    try {
      const formatted = await formatDocument(model.getValue(), options.activeFile.language);
      if (formatted.content === model.getValue()) {
        options.showNotice(`${options.activeFile.path} is already formatted.`);
        return;
      }
      editor.pushUndoStop();
      editor.executeEdits("fusion.format", [{
        range: model.getFullModelRange(),
        text: formatted.content,
        forceMoveMarkers: true,
      }]);
      editor.pushUndoStop();
      options.showNotice(`Formatted ${options.activeFile.path} locally with Prettier.`);
    } catch (error) {
      options.showNotice(error instanceof Error
        ? `Formatting stopped: ${error.message}`
        : "The document could not be formatted.");
    }
  });

  const openSymbolOutline = useStableEvent(async () => {
    await runEditorAction(
      "editor.action.quickOutline",
      "No document symbols are available for this file yet.",
    );
  });

  const openCodeSearchResult = useStableEvent((result: CodeSearchResult) => {
    options.openFile(result.path);
    options.setActiveView("chat");
    options.setIdeOpen(true);
    options.setWorkspaceLayout((current) => setWorkspacePaneOpen(current, "ide", true));
    options.setActiveMobilePane("ide");
    window.setTimeout(() => {
      options.editorRef.current?.revealLineInCenter(result.line);
      options.editorRef.current?.setPosition({ lineNumber: result.line, column: 1 });
      options.editorRef.current?.focus();
    }, 120);
  });

  const selectPromptRecipe = useStableEvent((recipe: PromptRecipe) => {
    options.setAgentMode(recipe.mode);
    options.setInput(recipe.prompt);
    options.setActiveView("chat");
    if (window.matchMedia("(max-width: 1040px)").matches) options.setAppSidebarOpen(false);
    options.showNotice(`${recipe.title} loaded in ${recipe.mode} mode.`);
  });

  const requestPreviewStarter = useStableEvent(() => {
    options.setAgentMode("build");
    options.setInput("Create a polished, self-contained index.html preview for the current project. Reuse any existing CSS and JavaScript where appropriate, keep all paths workspace-relative, and make the result responsive.");
    options.closeLivePreview();
    options.showNotice("Preview starter brief loaded in Build mode.");
  });

  return {
    saveWorkspaceFile,
    saveActiveFile,
    formatActiveDocument,
    openSymbolOutline,
    openCodeSearchResult,
    selectPromptRecipe,
    requestPreviewStarter,
  };
}
