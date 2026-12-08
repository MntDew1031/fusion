"use client";

import type { OnMount } from "@monaco-editor/react";
import { useCallback, useEffect, useRef, useState } from "react";
import type { EditorProblem } from "@/lib/editor-problems";
import { getAppearance, subscribeAppearance } from "@/lib/theme";

type MonacoApi = Parameters<OnMount>[1];

type MonacoMarkerSnapshot = {
  owner: string;
  resource: { path: string };
  severity: number;
  message: string;
  source?: string;
  startLineNumber: number;
  startColumn: number;
  endLineNumber: number;
  endColumn: number;
};

const severityOrder: Record<EditorProblem["severity"], number> = {
  error: 0,
  warning: 1,
  info: 2,
  hint: 3,
};

export const WORKSPACE_EDITOR_THEME = "fusion-editor";

export function applyWorkspaceEditorTheme(monaco: MonacoApi) {
  const appearance = getAppearance();
  const dark = appearance === "dark"
    || (appearance === "system" && window.matchMedia("(prefers-color-scheme: dark)").matches);
  const swatch = document.createElement("span");
  swatch.hidden = true;
  document.body.append(swatch);
  const color = (token: string) => {
    swatch.style.color = `var(${token})`;
    const channels = getComputedStyle(swatch).color.match(/[\d.]+/g)?.map(Number) ?? [];
    return "#" + channels.map((value, index) =>
      Math.round(index === 3 ? value * 255 : value).toString(16).padStart(2, "0"),
    ).join("");
  };
  try {
    monaco.editor.defineTheme(WORKSPACE_EDITOR_THEME, {
      base: dark ? "vs-dark" : "vs",
      inherit: true,
      rules: [
        { token: "comment", foreground: color("--caption-text").slice(1) },
        { token: "keyword", foreground: color("--syntax-keyword").slice(1) },
        { token: "string", foreground: color("--warning").slice(1) },
        { token: "type.identifier", foreground: color("--success").slice(1) },
      ],
      colors: {
        "editor.background": color("--canvas"),
        "editor.foreground": color("--text"),
        "editorLineNumber.foreground": color("--caption-text"),
        "editorLineNumber.activeForeground": color("--text"),
        "editor.lineHighlightBackground": color("--surface-hover"),
        "editorCursor.foreground": color("--text"),
        "editor.selectionBackground": color("--app-accent") + "40",
        "editor.inactiveSelectionBackground": color("--sidebar-selected"),
        "editorIndentGuide.background1": color("--border-soft"),
        "editorIndentGuide.activeBackground1": color("--border-strong"),
      },
    });
    monaco.editor.setTheme(WORKSPACE_EDITOR_THEME);
  } finally {
    swatch.remove();
  }
}

export function useWorkspaceMonacoController() {
  const [problems, setProblems] = useState<EditorProblem[]>([]);
  const markerSubscriptionRef = useRef<{ dispose: () => void } | null>(null);
  const monacoRef = useRef<MonacoApi | null>(null);

  useEffect(() => {
    const scheme = window.matchMedia("(prefers-color-scheme: dark)");
    const refreshTheme = () => {
      if (monacoRef.current) applyWorkspaceEditorTheme(monacoRef.current);
    };
    scheme.addEventListener("change", refreshTheme);
    const unsubscribe = subscribeAppearance(refreshTheme);
    return () => {
      scheme.removeEventListener("change", refreshTheme);
      unsubscribe();
      markerSubscriptionRef.current?.dispose();
    };
  }, []);

  const configureWorkspaceMonaco = useCallback((monaco: MonacoApi) => {
    monacoRef.current = monaco;
    applyWorkspaceEditorTheme(monaco);

    const refreshProblems = () => {
      const next = (monaco.editor.getModelMarkers({}) as MonacoMarkerSnapshot[])
        .map((marker): EditorProblem => {
          const path = decodeURIComponent(marker.resource.path).replace(/^\/+/, "");
          const severity: EditorProblem["severity"] = marker.severity === monaco.MarkerSeverity.Error
            ? "error"
            : marker.severity === monaco.MarkerSeverity.Warning
              ? "warning"
              : marker.severity === monaco.MarkerSeverity.Info
                ? "info"
                : "hint";
          return {
            id: `${marker.owner}:${path}:${marker.startLineNumber}:${marker.startColumn}:${marker.message}`,
            path,
            severity,
            message: marker.message,
            source: marker.source ?? marker.owner,
            line: marker.startLineNumber,
            column: marker.startColumn,
            endLine: marker.endLineNumber,
            endColumn: marker.endColumn,
          };
        })
        .filter((problem) => Boolean(problem.path));
      next.sort((left, right) => severityOrder[left.severity] - severityOrder[right.severity]
        || left.path.localeCompare(right.path)
        || left.line - right.line
        || left.column - right.column);
      setProblems(next);
    };

    markerSubscriptionRef.current?.dispose();
    markerSubscriptionRef.current = monaco.editor.onDidChangeMarkers(refreshProblems);
    refreshProblems();
  }, []);

  return { problems, configureWorkspaceMonaco };
}
