"use client";

import { useMemo, useState } from "react";
import {
  buildExplorerRows,
  directoryAncestors,
  fileName,
  normalizedWorkspacePath,
  parentDirectory,
  type WorkspaceTreeSelection,
} from "@/components/workspace/ide-workspace-utils";
import type { EditorFile } from "@/lib/editor-types";

export interface WorkspaceTreeControllerOptions {
  readonly files: readonly EditorFile[];
  readonly initialFilePath: string;
  readonly initialFolders?: readonly string[];
}

export function projectWorkspaceTree(
  files: readonly EditorFile[],
  workspaceFolders: readonly string[],
  expandedFolders: readonly string[],
  contextExplorerQuery: string,
) {
  const directories = new Set(workspaceFolders.map(normalizedWorkspacePath).filter(Boolean));
  files.forEach((file) => directoryAncestors(file.path).forEach((directory) => directories.add(directory)));
  const availableWorkspaceFolders = [...directories].sort((left, right) => left.localeCompare(right));
  const explorerRows = buildExplorerRows([...files], availableWorkspaceFolders, [...expandedFolders]);
  const query = contextExplorerQuery.trim().toLowerCase();
  const contextExplorerRows = query
    ? [
        ...availableWorkspaceFolders
          .filter((directory) => directory.toLowerCase().includes(query))
          .map((directory) => ({ kind: "directory" as const, path: directory, name: fileName(directory), depth: 0 })),
        ...files
          .filter((file) => file.path.toLowerCase().includes(query))
          .map((file) => ({ kind: "file" as const, path: file.path, name: fileName(file.path), depth: 0 })),
      ].slice(0, 80)
    : explorerRows;

  return { availableWorkspaceFolders, explorerRows, contextExplorerRows };
}

export function useWorkspaceTreeController({
  files,
  initialFilePath,
  initialFolders = ["src"],
}: WorkspaceTreeControllerOptions) {
  const [workspaceFolders, setWorkspaceFolders] = useState<string[]>(
    () => initialFolders.map(normalizedWorkspacePath).filter(Boolean),
  );
  const [expandedFolders, setExpandedFolders] = useState<string[]>(
    () => initialFolders.map(normalizedWorkspacePath).filter(Boolean),
  );
  const [selectedFolder, setSelectedFolder] = useState(() => parentDirectory(initialFilePath));
  const [selectedTreeEntry, setSelectedTreeEntry] = useState<WorkspaceTreeSelection>({
    kind: "file",
    path: initialFilePath,
  });
  const [contextExplorerQuery, setContextExplorerQuery] = useState("");

  const { availableWorkspaceFolders, explorerRows, contextExplorerRows } = useMemo(
    () => projectWorkspaceTree(files, workspaceFolders, expandedFolders, contextExplorerQuery),
    [contextExplorerQuery, expandedFolders, files, workspaceFolders],
  );

  return {
    workspaceFolders,
    setWorkspaceFolders,
    expandedFolders,
    setExpandedFolders,
    selectedFolder,
    setSelectedFolder,
    selectedTreeEntry,
    setSelectedTreeEntry,
    contextExplorerQuery,
    setContextExplorerQuery,
    availableWorkspaceFolders,
    explorerRows,
    contextExplorerRows,
  };
}
