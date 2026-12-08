"use client";

import { useCallback, useEffect, useMemo, useState } from "react";
import {
  preferenceToProviderConfig,
  preferenceToSubscriptionRuntime,
  type ProviderPreference,
} from "@/lib/provider-config";
import type { AgentAccessMode } from "@/lib/agent-access";
import type { ProviderModel } from "@/lib/provider-model";
import { sameProviderConnection } from "@/lib/model-status-presentation";

export type StatusPayload = {
  online: boolean;
  model: string;
  modelAvailable: boolean;
  provider?: string;
  reason?: string;
  statusCode?: number;
  message?: string;
  models?: string[];
  catalog?: ProviderModel[];
  stale?: boolean;
  lastUpdated?: string | null;
  selectedModelId?: string;
  deploymentModelId?: string;
};

export type DeploymentPayload = {
  gateway?: { enabled?: boolean; url?: string | null; implementation?: string };
  identity?: { enabled?: boolean; provider?: string };
  publicExposure?: {
    mode?: "off" | "staged" | "enabled";
    ready?: boolean;
    publicUrl?: string | null;
    blockers?: string[];
  };
  browserRuntime?: {
    enabled?: boolean;
    implementation?: string;
    isolation?: string;
    approval?: string;
    tools?: string[];
  };
  agentPolicy?: { maximumAccess?: AgentAccessMode };
};

export function useDeploymentStatusController(
  providerPreference: ProviderPreference,
  deploymentEnabled: boolean,
) {
  // Context overrides change model presentation, but not the status request.
  // Keep polling tied to the fields the status endpoints actually read.
  const statusPreference = useMemo<ProviderPreference>(() => ({
    mode: providerPreference.mode,
    providerId: providerPreference.providerId,
    modelId: providerPreference.modelId,
    reasoningEffort: providerPreference.reasoningEffort,
    baseUrl: providerPreference.baseUrl,
    apiKey: providerPreference.apiKey,
  }), [
    providerPreference.mode, providerPreference.providerId, providerPreference.modelId,
    providerPreference.reasoningEffort, providerPreference.baseUrl, providerPreference.apiKey,
  ]);
  const [deploymentPayload, setDeploymentPayload] = useState<DeploymentPayload | null>(null);
  const [status, setStatus] = useState<{ preference: ProviderPreference; payload: StatusPayload } | null>(null);

  const refreshDeployment = useCallback(async () => {
    if (!deploymentEnabled) return;
    try {
      const response = await fetch("/api/deployment", { cache: "no-store" });
      const payload = await response.json() as DeploymentPayload;
      setDeploymentPayload(payload);
    } catch {
      setDeploymentPayload(null);
    }
  }, [deploymentEnabled]);

  useEffect(() => {
    const timeout = window.setTimeout(() => void refreshDeployment(), 0);
    return () => window.clearTimeout(timeout);
  }, [refreshDeployment]);

  useEffect(() => {
    if (!deploymentEnabled) return;
    let cancelled = false;
    const publish = (payload: StatusPayload) => {
      if (!cancelled) setStatus({ preference: statusPreference, payload });
    };
    const offline = () => {
      if (cancelled) return;
      setStatus((current) => current && sameProviderConnection(current.preference, statusPreference)
        ? { preference: statusPreference, payload: {
          ...current.payload, online: false, modelAvailable: false, reason: "network", stale: Boolean(current.payload.lastUpdated),
        } }
        : { preference: statusPreference, payload: {
          online: false, modelAvailable: false, model: statusPreference.modelId, reason: "network",
        } });
    };
    const readStatus = async () => {
      const selectedSubscription = preferenceToSubscriptionRuntime(statusPreference);
      if (selectedSubscription) {
        try {
          const response = await fetch(`/api/subscriptions/status?runtime=${encodeURIComponent(selectedSubscription)}`, {
            cache: "no-store",
          });
          const payload = await response.json() as { authenticated?: boolean; message?: string; models?: string[] };
          if (!cancelled) {
            publish({
              online: Boolean(payload.authenticated),
              modelAvailable: Boolean(payload.authenticated),
              model: selectedSubscription === "codex-subscription"
                ? statusPreference.modelId === "codex-auto" ? "ChatGPT / Automatic" : `ChatGPT / ${statusPreference.modelId}`
                : statusPreference.modelId === "claude-code-auto" ? "Claude / Automatic" : `Claude / ${statusPreference.modelId}`,
              provider: selectedSubscription,
              message: payload.message,
              models: payload.models ?? [],
            });
          }
        } catch {
          offline();
        }
        return;
      }

      let providerConfig;
      try {
        providerConfig = preferenceToProviderConfig(statusPreference);
      } catch {
        offline();
        return;
      }
      const statusUrl = !providerConfig && statusPreference.modelId
        ? `/api/status?modelId=${encodeURIComponent(statusPreference.modelId)}`
        : "/api/status";
      try {
        const response = await fetch(statusUrl, {
          method: providerConfig ? "POST" : "GET",
          headers: providerConfig ? { "Content-Type": "application/json" } : undefined,
          body: providerConfig ? JSON.stringify(providerConfig) : undefined,
          cache: "no-store",
        });
        if (!response.ok) { offline(); return; }
        const payload = await response.json() as StatusPayload;
        publish(payload);
      } catch {
        offline();
      }
    };

    void readStatus();
    const interval = window.setInterval(() => void readStatus(), 30_000);
    return () => {
      cancelled = true;
      window.clearInterval(interval);
    };
  }, [deploymentEnabled, statusPreference]);

  const statusPayload = status && sameProviderConnection(status.preference, providerPreference) ? status.payload : null;
  return { deploymentPayload, statusPayload, refreshDeployment };
}
