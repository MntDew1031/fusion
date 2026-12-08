"use client";

import { useCallback, useEffect, useState } from "react";
import {
  cloneFiles,
  directoryAncestors,
  normalizedWorkspacePath,
  parentDirectory,
} from "@/components/workspace/ide-workspace-utils";
import { editorSnapshotSchema, type EditorFile, type FileChange } from "@/lib/editor-types";
import { memoryWorkspaceKeySchema } from "@/lib/memory-vault-types";

export const WORKSPACE_CHECKPOINT_LIMIT = 12;
export const PORTABLE_WORKSPACE_SCHEMA = "fusion.workspace.v1" as const;

export type WorkspaceCheckpoint = {
  id: string;
  label: string;
  createdAt: number;
  files: EditorFile[];
  folders?: string[];
  activePath: string;
  source: "manual" | "agent" | "import";
  workspaceKey?: string;
};

export interface WorkspaceRestoreProjection {
  readonly files: EditorFile[];
  readonly folders: string[];
  readonly expandedFolders: string[];
  readonly activePath: string;
  readonly openPaths: string[];
  readonly selectedFolder: string;
}

export interface PortableWorkspaceBundle {
  readonly schema: typeof PORTABLE_WORKSPACE_SCHEMA;
  readonly exportedAt: string;
  readonly branch: string;
  readonly activePath: string;
  readonly folders: string[];
  readonly files: EditorFile[];
}

export interface PortableWorkspaceProjection extends WorkspaceRestoreProjection {
  readonly branch: string | null;
}

export function retainWorkspaceCheckpoints(
  checkpoints: readonly WorkspaceCheckpoint[],
): WorkspaceCheckpoint[] {
  return checkpoints.slice(0, WORKSPACE_CHECKPOINT_LIMIT);
}

export function checkpointBelongsToWorkspace(
  checkpoint: WorkspaceCheckpoint,
  workspaceKey: string,
  mode: "browser" | "server",
): boolean {
  return checkpoint.workspaceKey
    ? checkpoint.workspaceKey === workspaceKey
    : mode === "browser";
}

export function projectServerCheckpointRestore(
  checkpoint: WorkspaceCheckpoint,
  currentFiles: readonly EditorFile[],
): FileChange[] {
  const existingPaths = new Set(currentFiles.map((file) => file.path));
  return checkpoint.files.map((file) => ({
    path: file.path,
    language: file.language,
    content: file.content,
    mode: existingPaths.has(file.path) ? "overwrite" : "create",
    explanation: `Restored from checkpoint ${checkpoint.label}.`,
  }));
}

export function parseWorkspaceCheckpoints(raw: string | null): WorkspaceCheckpoint[] | null {
  if (!raw) return [];
  try {
    const parsed = JSON.parse(raw) as unknown;
    if (!Array.isArray(parsed)) return null;
    const valid = parsed.filter((candidate): candidate is WorkspaceCheckpoint => {
      if (!candidate || typeof candidate !== "object") return false;
      const checkpoint = candidate as Partial<WorkspaceCheckpoint>;
      if (
        typeof checkpoint.id !== "string" ||
        typeof checkpoint.label !== "string" ||
        typeof checkpoint.createdAt !== "number" ||
        (checkpoint.source !== "manual" && checkpoint.source !== "agent" && checkpoint.source !== "import")
      ) return false;
      if (
        checkpoint.folders !== undefined &&
        (!Array.isArray(checkpoint.folders) || checkpoint.folders.some((folder) => typeof folder !== "string"))
      ) return false;
      if (checkpoint.workspaceKey !== undefined && !memoryWorkspaceKeySchema.safeParse(checkpoint.workspaceKey).success) {
        return false;
      }
      return editorSnapshotSchema.safeParse({
        activePath: checkpoint.activePath,
        selection: null,
        files: checkpoint.files,
      }).success;
    });
    return retainWorkspaceCheckpoints(valid);
  } catch {
    return null;
  }
}

export function createWorkspaceCheckpoint({
  id,
  label,
  createdAt,
  source,
  files,
  folders,
  activePath,
  workspaceKey,
}: {
  readonly id: string;
  readonly label: string;
  readonly createdAt: number;
  readonly source: WorkspaceCheckpoint["source"];
  readonly files: readonly EditorFile[];
  readonly folders: readonly string[];
  readonly activePath: string;
  readonly workspaceKey?: string;
}): WorkspaceCheckpoint {
  return {
    id,
    label,
    createdAt,
    source,
    workspaceKey,
    files: cloneFiles([...files]),
    folders: [...folders],
    activePath,
  };
}

export function projectWorkspaceRestore({
  files,
  folders,
  activePath,
}: {
  readonly files: readonly EditorFile[];
  readonly folders?: readonly string[];
  readonly activePath: string;
}): WorkspaceRestoreProjection | null {
  const restoredFiles = cloneFiles([...files]);
  const restoredFolders = folders
    ? folders.map(normalizedWorkspacePath).filter(Boolean)
    : [...new Set(restoredFiles.flatMap((file) => directoryAncestors(file.path)))];
  const restoredPath = restoredFiles.some((file) => file.path === activePath)
    ? activePath
    : restoredFiles[0]?.path;
  if (!restoredPath) return null;
  return {
    files: restoredFiles,
    folders: restoredFolders,
    expandedFolders: restoredFolders.filter((folder) => folder.split("/").length <= 2),
    activePath: restoredPath,
    openPaths: [restoredPath],
    selectedFolder: parentDirectory(restoredPath),
  };
}

export function createPortableWorkspaceBundle({
  branch,
  activePath,
  folders,
  files,
  exportedAt = new Date().toISOString(),
}: {
  readonly branch: string;
  readonly activePath: string;
  readonly folders: readonly string[];
  readonly files: readonly EditorFile[];
  readonly exportedAt?: string;
}): PortableWorkspaceBundle {
  return {
    schema: PORTABLE_WORKSPACE_SCHEMA,
    exportedAt,
    branch,
    activePath,
    folders: [...folders],
    files: cloneFiles([...files]),
  };
}

export function parsePortableWorkspaceBundle(raw: unknown): PortableWorkspaceProjection {
  if (!raw || typeof raw !== "object") throw new Error("That is not a Fusion workspace bundle.");
  const candidate = raw as Partial<PortableWorkspaceBundle>;
  if (candidate.schema !== PORTABLE_WORKSPACE_SCHEMA) throw new Error("That is not a Fusion workspace bundle.");
  const parsed = editorSnapshotSchema.safeParse({
    activePath: candidate.activePath,
    selection: null,
    files: candidate.files,
  });
  if (!parsed.success || parsed.data.files.length === 0) {
    throw new Error("The bundle contains invalid or unsupported files.");
  }
  const projection = projectWorkspaceRestore({
    files: parsed.data.files,
    folders: Array.isArray(candidate.folders)
      ? candidate.folders.filter((entry): entry is string => typeof entry === "string")
      : [],
    activePath: parsed.data.activePath,
  });
  if (!projection) throw new Error("The bundle contains invalid or unsupported files.");
  const branch = typeof candidate.branch === "string" && candidate.branch.trim()
    ? candidate.branch.trim()
    : null;
  return { ...projection, branch };
}

export function useWorkspaceRecoveryController({
  hydrated,
  storageKey,
  workspaceFolders,
  currentWorkspaceKey,
  captureLegacy,
  allowStoredMounted,
}: {
  readonly hydrated: boolean;
  readonly storageKey: string;
  readonly workspaceFolders: readonly string[];
  readonly currentWorkspaceKey: string;
  readonly captureLegacy: boolean;
  readonly allowStoredMounted: boolean;
}) {
  const [checkpoints, setCheckpoints] = useState<WorkspaceCheckpoint[]>([]);
  const filterCheckpoints = useCallback((entries: WorkspaceCheckpoint[]) => entries.filter(({ workspaceKey }) =>
    allowStoredMounted || (workspaceKey !== "server-mounted" && !workspaceKey?.startsWith("server-mounted-")),
  ), [allowStoredMounted]);

  useEffect(() => {
    if (!hydrated) return;
    window.localStorage.setItem(storageKey, JSON.stringify(retainWorkspaceCheckpoints(checkpoints)));
  }, [checkpoints, hydrated, storageKey]);

  const hydrateCheckpoints = useCallback((raw: string | null) => {
    const parsed = parseWorkspaceCheckpoints(raw);
    if (parsed === null) return false;
    setCheckpoints(parsed);
    return true;
  }, []);

  const captureCheckpoint = useCallback((
    label: string,
    source: WorkspaceCheckpoint["source"] = "manual",
    files: readonly EditorFile[],
    activePath: string,
    folders: readonly string[] = workspaceFolders,
  ) => {
    if (!captureLegacy) return undefined;
    const checkpoint = createWorkspaceCheckpoint({
      id: globalThis.crypto?.randomUUID?.() ?? `checkpoint-${Date.now()}-${Math.random().toString(36).slice(2)}`,
      label,
      createdAt: Date.now(),
      files,
      folders,
      activePath,
      source,
      workspaceKey: currentWorkspaceKey,
    });
    setCheckpoints((current) => retainWorkspaceCheckpoints([checkpoint, ...current]));
    return checkpoint;
  }, [captureLegacy, currentWorkspaceKey, workspaceFolders]);

  return {
    checkpoints: filterCheckpoints(checkpoints),
    hydrateCheckpoints,
    captureCheckpoint,
  };
}
