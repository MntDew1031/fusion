"use client";

import Editor, { type OnMount } from "@monaco-editor/react";
import { memo } from "react";
import type { InterfaceDensity } from "@/components/settings-hub";
import { useRenderCommitDiagnostic } from "@/hooks/use-render-commit-diagnostic";
import { WORKSPACE_EDITOR_THEME } from "@/hooks/use-workspace-monaco-controller";
import type { EditorFile } from "@/lib/editor-types";
import { primaryEditorPaneIsolationEqual } from "@/lib/workspace-pane-isolation";

export interface WorkspaceMonacoEditorProps {
  readonly file: EditorFile;
  readonly density: InterfaceDensity;
  readonly onMount: OnMount;
  readonly onChange: (content: string) => void;
}

function WorkspaceMonacoEditorComponent({
  file,
  density,
  onMount,
  onChange,
}: WorkspaceMonacoEditorProps) {
  useRenderCommitDiagnostic("primary-editor");
  return (
    <Editor
      path={file.path}
      language={file.language}
      value={file.content}
      theme={WORKSPACE_EDITOR_THEME}
      onMount={onMount}
      onChange={(value) => onChange(value ?? "")}
      options={{
        automaticLayout: true,
        fontFamily: "var(--font-mono)",
        fontLigatures: true,
        fontSize: density === "comfortable" ? 15 : 13,
        lineHeight: density === "comfortable" ? 24 : 21,
        minimap: { enabled: true, scale: 0.75 },
        padding: { top: 12 },
        scrollBeyondLastLine: false,
        smoothScrolling: true,
        cursorBlinking: "smooth",
        renderLineHighlight: "all",
        bracketPairColorization: { enabled: true },
      }}
    />
  );
}

export const WorkspaceMonacoEditor = memo(WorkspaceMonacoEditorComponent, primaryEditorPaneIsolationEqual);
WorkspaceMonacoEditor.displayName = "WorkspaceMonacoEditor";
