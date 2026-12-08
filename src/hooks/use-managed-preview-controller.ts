"use client";

import { useCallback, useState } from "react";
import { memoryWorkspaceKey } from "@/lib/memory-vault-types";
import type { WorkspacePreference } from "@/lib/workspace-config";

export type PreviewSessionSummary = {
  id: string;
  script: string;
  status: "starting" | "running" | "stopped" | "failed";
  logs: string;
  proxyPath: string;
};

export type DevContainerSummary = {
  configured: boolean;
  configurationPath: string | null;
  name: string | null;
  image: string | null;
  build: { dockerfile: string; context: string } | null;
  workspaceFolder: string | null;
  forwardPorts: number[];
  postCreateCommand: string | null;
  blockedFeatures: string[];
  execution: string;
};

type ManagedPreviewWorkspace = {
  connectionKind: "mounted" | "ssh";
  workspaceRoot: string;
};

type PreviewDiscovery = {
  packageManager: "npm" | "pnpm" | "yarn" | "bun";
  scripts: string[];
};

type PreviewListPayload = {
  discovery?: PreviewDiscovery;
  devContainer?: DevContainerSummary;
  runtime?: { preview?: { enabled: boolean; implementation: string } };
  previews?: PreviewSessionSummary[];
  error?: string;
};

export function useManagedPreviewController({
  workspacePreference,
  serverWorkspace,
}: {
  workspacePreference: WorkspacePreference;
  serverWorkspace: ManagedPreviewWorkspace;
}) {
  const [previewDiscovery, setPreviewDiscovery] = useState<PreviewDiscovery | null>(null);
  const [previewSessions, setPreviewSessions] = useState<PreviewSessionSummary[]>([]);
  const [selectedPreviewId, setSelectedPreviewId] = useState<string | null>(null);
  const [previewBusy, setPreviewBusy] = useState(false);
  const [previewError, setPreviewError] = useState<string | null>(null);
  const [devContainer, setDevContainer] = useState<DevContainerSummary | null>(null);
  const [devContainerRuntime, setDevContainerRuntime] = useState<{ enabled: boolean; implementation: string } | null>(null);

  const refreshPreviewProcesses = useCallback(async () => {
    if (workspacePreference.mode !== "server" || serverWorkspace.connectionKind !== "mounted") {
      setPreviewDiscovery(null);
      setPreviewSessions([]);
      return;
    }
    setPreviewBusy(true);
    setPreviewError(null);
    try {
      const query = new URLSearchParams({
        workspaceKey: memoryWorkspaceKey(
          workspacePreference.mode,
          workspacePreference.connectionId,
          workspacePreference.workspaceRoot,
        ),
      });
      if (serverWorkspace.workspaceRoot !== ".") query.set("workspaceRoot", serverWorkspace.workspaceRoot);
      const response = await fetch(`/api/previews?${query}`, { cache: "no-store" });
      const payload = await response.json() as PreviewListPayload;
      if (!response.ok) throw new Error(payload.error ?? "Preview processes could not be loaded.");
      setPreviewDiscovery(payload.discovery ?? null);
      setDevContainer(payload.devContainer ?? null);
      setDevContainerRuntime(payload.runtime?.preview ?? null);
      setPreviewSessions(payload.previews ?? []);
      setSelectedPreviewId((current) => payload.previews?.some((session) => session.id === current)
        ? current
        : payload.previews?.[0]?.id ?? null);
    } catch (error) {
      setPreviewError(error instanceof Error ? error.message : "Preview processes could not be loaded.");
    } finally {
      setPreviewBusy(false);
    }
  }, [
    serverWorkspace.connectionKind,
    serverWorkspace.workspaceRoot,
    workspacePreference.connectionId,
    workspacePreference.mode,
    workspacePreference.workspaceRoot,
  ]);

  const startPreviewProcess = useCallback(async (script: string) => {
    if (!previewDiscovery) return;
    setPreviewBusy(true);
    setPreviewError(null);
    try {
      const response = await fetch("/api/previews", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          action: "start",
          workspaceRoot: serverWorkspace.workspaceRoot,
          workspaceKey: memoryWorkspaceKey(
            workspacePreference.mode,
            workspacePreference.connectionId,
            workspacePreference.workspaceRoot,
          ),
          packageManager: previewDiscovery.packageManager,
          script,
        }),
      });
      const payload = await response.json() as PreviewSessionSummary & { error?: string };
      if (!response.ok) throw new Error(payload.error ?? "Preview could not be started.");
      setSelectedPreviewId(payload.id);
      await refreshPreviewProcesses();
    } catch (error) {
      setPreviewError(error instanceof Error ? error.message : "Preview could not be started.");
    } finally {
      setPreviewBusy(false);
    }
  }, [previewDiscovery, refreshPreviewProcesses, serverWorkspace.workspaceRoot, workspacePreference]);

  const stopPreviewProcess = useCallback(async (id: string) => {
    setPreviewBusy(true);
    setPreviewError(null);
    try {
      const response = await fetch("/api/previews", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action: "stop", id }),
      });
      const payload = await response.json() as { error?: string };
      if (!response.ok) throw new Error(payload.error ?? "Preview could not be stopped.");
      await refreshPreviewProcesses();
    } catch (error) {
      setPreviewError(error instanceof Error ? error.message : "Preview could not be stopped.");
    } finally {
      setPreviewBusy(false);
    }
  }, [refreshPreviewProcesses]);

  return {
    devContainer,
    devContainerRuntime,
    previewBusy,
    previewDiscovery,
    previewError,
    previewSessions,
    refreshPreviewProcesses,
    selectedPreviewId,
    setSelectedPreviewId,
    startPreviewProcess,
    stopPreviewProcess,
  };
}
