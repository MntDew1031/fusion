"use client";

import { useCallback, useMemo, useRef, useState } from "react";
import {
  cloneFiles,
  normalizedWorkspacePath,
  type BrowserWorkspaceSnapshot,
} from "@/components/workspace/ide-workspace-utils";
import { accountStorageKey } from "@/lib/account-client-state";
import type { EditorFile } from "@/lib/editor-types";
import {
  DEFAULT_WORKSPACE_PREFERENCE,
  workspacePreferenceSchema,
  type WorkspacePreference,
} from "@/lib/workspace-config";

export interface HostedCheckpointSummary {
  readonly id: string;
  readonly label: string;
  readonly createdAt: number;
  readonly undo: boolean;
  readonly fileCount: number;
}

export interface ServerWorkspaceDescriptor {
  readonly available: boolean;
  readonly connectionId: string;
  readonly connectionKind: "mounted" | "ssh";
  readonly workspaceRoot: string;
  readonly label: string;
  readonly mountLabel: string;
  readonly gitRepository: boolean;
  readonly gitBranch: string | null;
  readonly hostedCheckpoints?: HostedCheckpointSummary[];
}

export interface ServerWorkspacePayload {
  readonly enabled?: boolean;
  readonly connectionId?: string;
  readonly connectionKind?: "mounted" | "ssh";
  readonly workspaceRoot?: string;
  readonly label?: string;
  readonly mountLabel?: string;
  readonly files?: EditorFile[];
  readonly directories?: string[];
  readonly hostedCheckpoints?: HostedCheckpointSummary[];
  readonly git?: { readonly repository?: boolean; readonly branch?: string | null };
  readonly error?: string;
  readonly code?: string;
  readonly hint?: string;
  readonly recoveryAttempts?: number;
}

export interface ServerWorkspaceLoadResult {
  readonly payload: ServerWorkspacePayload;
  readonly workspace: ServerWorkspaceDescriptor;
  readonly files: EditorFile[];
  readonly folders: string[];
  readonly expandedFolders: string[];
  readonly activePath: string;
}

export const DEFAULT_SERVER_WORKSPACE: ServerWorkspaceDescriptor = {
  available: false,
  connectionId: "mounted",
  connectionKind: "mounted",
  workspaceRoot: ".",
  label: "server workspace",
  mountLabel: "server workspace",
  gitRepository: false,
  gitBranch: null,
};

export function cloneBrowserWorkspaceSnapshot(
  snapshot: BrowserWorkspaceSnapshot,
): BrowserWorkspaceSnapshot {
  return {
    files: cloneFiles(snapshot.files),
    folders: [...snapshot.folders],
    expandedFolders: [...snapshot.expandedFolders],
    selectedFolder: snapshot.selectedFolder,
    selectedTreeEntry: { ...snapshot.selectedTreeEntry },
    activePath: snapshot.activePath,
    openPaths: [...snapshot.openPaths],
  };
}

export function createServerWorkspaceQuery(connectionId?: string, workspaceRoot = ".") {
  const query = new URLSearchParams();
  if (connectionId?.startsWith("ssh-")) query.set("connectionId", connectionId);
  if (workspaceRoot !== ".") query.set("workspaceRoot", workspaceRoot);
  return query.size ? `?${query.toString()}` : "";
}

export function parseStoredWorkspacePreference(value: string | null): WorkspacePreference | null {
  if (!value) return null;
  try {
    const parsed = workspacePreferenceSchema.safeParse(JSON.parse(value));
    return parsed.success ? parsed.data : null;
  } catch {
    return null;
  }
}

export function isTransientServerWorkspaceFailure(status: number, payload: ServerWorkspacePayload) {
  return status === 503
    && (payload.code === "network-unreachable" || payload.code === "ssh-handshake-failed");
}

export function serverWorkspaceRetryDelay(attempt: number) {
  return [350, 800, 1_600][Math.min(Math.max(attempt, 0), 2)];
}

function waitForServerWorkspaceRetry(delay: number) {
  return new Promise<void>((resolve) => window.setTimeout(resolve, delay));
}

export function projectServerWorkspaceLoad(
  payload: ServerWorkspacePayload,
  {
    connectionLabel,
    connectionId,
    workspaceRoot,
    preferenceLabel,
  }: {
    readonly connectionLabel?: string;
    readonly connectionId?: string;
    readonly workspaceRoot: string;
    readonly preferenceLabel?: string;
  },
): ServerWorkspaceLoadResult {
  if (!payload.enabled) throw new Error(payload.error ?? "Server workspace is not available.");
  const folders = (payload.directories ?? []).map(normalizedWorkspacePath).filter(Boolean);
  const files = cloneFiles(payload.files ?? []);
  const activePath = files[0]?.path ?? "";
  const resolvedConnectionId = payload.connectionId ?? connectionId ?? "mounted";
  return {
    payload,
    files,
    folders,
    expandedFolders: folders.filter((directory) => directory.split("/").length <= 2),
    activePath,
    workspace: {
      available: true,
      connectionId: resolvedConnectionId,
      connectionKind: payload.connectionKind ?? (resolvedConnectionId.startsWith("ssh-") ? "ssh" : "mounted"),
      workspaceRoot: payload.workspaceRoot ?? workspaceRoot,
      label: connectionLabel?.trim() || preferenceLabel?.trim() || payload.label || "server workspace",
      mountLabel: payload.mountLabel || payload.label || "server workspace",
      gitRepository: Boolean(payload.git?.repository),
      gitBranch: payload.git?.branch ?? null,
      hostedCheckpoints: payload.hostedCheckpoints,
    },
  };
}

export function useWorkspaceConnectionController({
  resourceId,
  initialBrowserWorkspace,
}: {
  readonly resourceId: string;
  readonly initialBrowserWorkspace: BrowserWorkspaceSnapshot;
}) {
  const [workspacePreference, setWorkspacePreference] = useState<WorkspacePreference>(DEFAULT_WORKSPACE_PREFERENCE);
  const [serverWorkspace, setServerWorkspace] = useState<ServerWorkspaceDescriptor>(DEFAULT_SERVER_WORKSPACE);
  const browserWorkspaceRef = useRef(cloneBrowserWorkspaceSnapshot(initialBrowserWorkspace));
  const serverFileBaselinesRef = useRef(new Map<string, string>());
  const checkpointRefresh = useRef(0);
  const preferenceStorageKey = accountStorageKey(resourceId, "fusion-workspace-preference");

  const persistWorkspacePreference = useCallback((preference: WorkspacePreference) => {
    setWorkspacePreference(preference);
    window.localStorage.setItem(preferenceStorageKey, JSON.stringify(preference));
  }, [preferenceStorageKey]);

  const captureBrowserWorkspace = useCallback((snapshot: BrowserWorkspaceSnapshot) => {
    browserWorkspaceRef.current = cloneBrowserWorkspaceSnapshot(snapshot);
  }, []);

  const mergeBrowserWorkspace = useCallback((snapshot: Partial<BrowserWorkspaceSnapshot>) => {
    browserWorkspaceRef.current = cloneBrowserWorkspaceSnapshot({
      ...browserWorkspaceRef.current,
      ...snapshot,
    });
  }, []);

  const restoreBrowserWorkspace = useCallback(
    () => cloneBrowserWorkspaceSnapshot(browserWorkspaceRef.current),
    [],
  );

  const loadServerWorkspace = useCallback(async ({
    connectionLabel,
    connectionId = workspacePreference.connectionId ?? serverWorkspace.connectionId,
    workspaceRoot = workspacePreference.workspaceRoot ?? serverWorkspace.workspaceRoot,
  }: {
    readonly connectionLabel?: string;
    readonly connectionId?: string;
    readonly workspaceRoot?: string;
  } = {}) => {
    let payload: ServerWorkspacePayload | null = null;
    let recoveryAttempts = 0;
    for (let attempt = 0; attempt < 4; attempt += 1) {
      const response = await fetch(`/api/workspace${createServerWorkspaceQuery(connectionId, workspaceRoot)}`, {
        cache: "no-store",
      });
      payload = await response.json() as ServerWorkspacePayload;
      if (response.ok) {
        recoveryAttempts = attempt;
        break;
      }
      if (!isTransientServerWorkspaceFailure(response.status, payload) || attempt === 3) {
        const failure = new Error(payload.error ?? "Server workspace is not available.");
        if (payload.hint) failure.message = `${failure.message} ${payload.hint}`;
        throw failure;
      }
      await waitForServerWorkspaceRetry(serverWorkspaceRetryDelay(attempt));
    }
    if (!payload) throw new Error("Server workspace is not available.");
    payload = { ...payload, recoveryAttempts };
    const result = projectServerWorkspaceLoad(payload, {
      connectionLabel,
      connectionId,
      workspaceRoot,
      preferenceLabel: workspacePreference.label,
    });
    serverFileBaselinesRef.current = new Map(result.files.map((file) => [file.path, file.content]));
    checkpointRefresh.current += 1;
    setServerWorkspace(result.workspace);
    return result;
  }, [serverWorkspace.connectionId, serverWorkspace.workspaceRoot, workspacePreference.connectionId, workspacePreference.label, workspacePreference.workspaceRoot]);

  const refreshHostedCheckpoints = useCallback(async (connectionId: string, workspaceRoot: string) => {
    const sequence = ++checkpointRefresh.current;
    const response = await fetch(`/api/workspace${createServerWorkspaceQuery(connectionId, workspaceRoot)}`, { cache: "no-store" });
    if (!response.ok) return;
    const { hostedCheckpoints } = await response.json() as ServerWorkspacePayload;
    if (!hostedCheckpoints || sequence !== checkpointRefresh.current) return;
    setServerWorkspace((current) => current.connectionId === connectionId && current.workspaceRoot === workspaceRoot
      ? { ...current, hostedCheckpoints }
      : current);
  }, []);

  const hasGitRepository = useMemo(
    () => workspacePreference.mode === "server" && serverWorkspace.gitRepository,
    [serverWorkspace.gitRepository, workspacePreference.mode],
  );

  const getServerFileBaseline = useCallback(
    (path: string) => serverFileBaselinesRef.current.get(path),
    [],
  );

  const setServerFileBaseline = useCallback((path: string, content: string | null) => {
    if (content === null) serverFileBaselinesRef.current.delete(path);
    else serverFileBaselinesRef.current.set(path, content);
  }, []);

  const renameServerFileBaseline = useCallback((path: string, newPath: string) => {
    const moved: Array<[string, string]> = [];
    for (const [candidate, content] of serverFileBaselinesRef.current) {
      if (candidate !== path && !candidate.startsWith(`${path}/`)) continue;
      const suffix = candidate.slice(path.length);
      moved.push([`${newPath}${suffix}`, content]);
      serverFileBaselinesRef.current.delete(candidate);
    }
    for (const [candidate, content] of moved) serverFileBaselinesRef.current.set(candidate, content);
  }, []);

  const deleteServerFileBaselines = useCallback((path: string, kind: "file" | "directory") => {
    if (kind === "file") {
      serverFileBaselinesRef.current.delete(path);
      return;
    }
    for (const candidate of serverFileBaselinesRef.current.keys()) {
      if (candidate === path || candidate.startsWith(`${path}/`)) serverFileBaselinesRef.current.delete(candidate);
    }
  }, []);

  return {
    workspacePreference,
    setWorkspacePreference,
    persistWorkspacePreference,
    serverWorkspace,
    setServerWorkspace,
    hasGitRepository,
    captureBrowserWorkspace,
    mergeBrowserWorkspace,
    restoreBrowserWorkspace,
    loadServerWorkspace,
    refreshHostedCheckpoints,
    getServerFileBaseline,
    setServerFileBaseline,
    renameServerFileBaseline,
    deleteServerFileBaselines,
  };
}
