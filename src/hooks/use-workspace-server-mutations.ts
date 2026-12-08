"use client";

import { useCallback } from "react";
import type { HostedCheckpointSummary, ServerWorkspaceDescriptor } from "@/hooks/use-workspace-connection-controller";
import type { EditorFile, FileChange } from "@/lib/editor-types";
import type { WorkspaceConflictSnapshot } from "@/components/workspace/workspace-code-review-dialog-host";

export class WorkspaceConflictError extends Error {
  constructor(message: string, readonly conflicts: WorkspaceConflictSnapshot[]) {
    super(message);
    this.name = "WorkspaceConflictError";
  }
}

interface WorkspaceServerMutationOptions {
  readonly serverWorkspace: ServerWorkspaceDescriptor;
  readonly refreshHostedCheckpoints: (connectionId: string, workspaceRoot: string) => Promise<void>;
  readonly getServerFileBaseline: (path: string) => string | undefined;
  readonly setServerFileBaseline: (path: string, content: string | null) => void;
  readonly renameServerFileBaseline: (path: string, newPath: string) => void;
  readonly deleteServerFileBaselines: (path: string, kind: "file" | "directory") => void;
}

type WorkspaceMutationResponse = { error?: string; checkpoint?: HostedCheckpointSummary };

async function workspaceMutation(
  body: Readonly<Record<string, unknown>>,
): Promise<WorkspaceMutationResponse> {
  const response = await fetch("/api/workspace", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  const payload = await response.json() as WorkspaceMutationResponse;
  if (!response.ok) throw Object.assign(new Error(payload.error ?? "Workspace mutation failed."), { payload });
  return payload;
}

export function useWorkspaceServerMutations({
  serverWorkspace,
  refreshHostedCheckpoints,
  getServerFileBaseline,
  setServerFileBaseline,
  renameServerFileBaseline,
  deleteServerFileBaselines,
}: WorkspaceServerMutationOptions) {
  const { connectionId, workspaceRoot } = serverWorkspace;

  const mutate = useCallback(async (action: Readonly<Record<string, unknown>>) => {
    const payload = await workspaceMutation({ ...action, connectionId, workspaceRoot });
    if (payload.checkpoint && action.action !== "restore") {
      void refreshHostedCheckpoints(connectionId, workspaceRoot).catch(() => undefined);
    }
    return payload;
  }, [connectionId, refreshHostedCheckpoints, workspaceRoot]);

  const writeServerFile = useCallback(async (file: EditorFile, overwrite: boolean) => {
    try {
      if (overwrite) {
        const expectedContent = getServerFileBaseline(file.path);
        if (expectedContent === undefined) {
          throw new Error(`${file.path} has no trusted server baseline. Reload the workspace before overwriting it.`);
        }
        await mutate({
          action: "write-bundle",
          changes: [{ file, overwrite: true, expectedContent }],
        });
      } else {
        await mutate({ action: "write", file, overwrite: false });
      }
      setServerFileBaseline(file.path, file.content);
    } catch (error) {
      const payload = error && typeof error === "object" && "payload" in error
        ? (error as { payload?: { error?: string; code?: string; conflicts?: WorkspaceConflictSnapshot[] } }).payload
        : undefined;
      if (payload?.code === "stale-base" && Array.isArray(payload.conflicts)) {
        throw new WorkspaceConflictError(payload.error ?? "The file changed on the server after you opened it.", payload.conflicts);
      }
      throw new Error(payload?.error ?? (error instanceof Error && error.message !== "Workspace mutation failed."
        ? error.message
        : "File could not be saved."));
    }
  }, [getServerFileBaseline, mutate, setServerFileBaseline]);

  const writeServerFileBundle = useCallback(async (
    changes: readonly FileChange[],
    expectedByPath?: ReadonlyMap<string, string>,
  ) => {
    try {
      const prepared = changes.map((change) => {
        const expectedContent = change.mode === "overwrite"
          ? expectedByPath?.get(change.path) ?? getServerFileBaseline(change.path)
          : undefined;
        if (change.mode === "overwrite" && expectedContent === undefined) {
          throw new Error(`${change.path} has no trusted server baseline. Reload the workspace before overwriting it.`);
        }
        return {
          file: { path: change.path, language: change.language, content: change.content, version: 1 },
          overwrite: change.mode === "overwrite",
          expectedContent,
        };
      });
      const payload = await mutate({
        action: "write-bundle",
        changes: prepared,
      });
      for (const change of changes) setServerFileBaseline(change.path, change.content);
      return payload.checkpoint?.id ?? null;
    } catch (error) {
      const payload = error && typeof error === "object" && "payload" in error
        ? (error as { payload?: { error?: string; code?: string; conflicts?: WorkspaceConflictSnapshot[] } }).payload
        : undefined;
      if (payload?.code === "stale-base" && Array.isArray(payload.conflicts)) {
        throw new WorkspaceConflictError(payload.error ?? "The workspace changed after review.", payload.conflicts);
      }
      throw new Error(payload?.error ?? (error instanceof Error ? error.message : "The approved file bundle could not be saved."));
    }
  }, [getServerFileBaseline, mutate, setServerFileBaseline]);

  const writeServerFolder = useCallback(async (path: string) => {
    try {
      await mutate({ action: "mkdir", path });
    } catch (error) {
      throw new Error(error instanceof Error && error.message !== "Workspace mutation failed."
        ? error.message
        : "Folder could not be created.");
    }
  }, [mutate]);

  const renameServerPath = useCallback(async (path: string, newPath: string) => {
    try {
      await mutate({ action: "rename", path, newPath });
      renameServerFileBaseline(path, newPath);
    } catch (error) {
      throw new Error(error instanceof Error && error.message !== "Workspace mutation failed."
        ? error.message
        : "Workspace path could not be renamed.");
    }
  }, [mutate, renameServerFileBaseline]);

  const deleteServerPath = useCallback(async (
    path: string,
    kind: "file" | "directory",
    recursive: boolean,
  ) => {
    try {
      await mutate({ action: "delete", path, kind, recursive });
      deleteServerFileBaselines(path, kind);
    } catch (error) {
      throw new Error(error instanceof Error && error.message !== "Workspace mutation failed."
        ? error.message
        : "Workspace path could not be deleted.");
    }
  }, [deleteServerFileBaselines, mutate]);

  const restoreHostedCheckpoint = useCallback(async (checkpointId: string) => {
    await mutate({ action: "restore", checkpointId });
  }, [mutate]);

  return {
    writeServerFile,
    writeServerFileBundle,
    writeServerFolder,
    renameServerPath,
    deleteServerPath,
    restoreHostedCheckpoint,
  };
}
