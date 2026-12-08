"use client";

import { useEffect, useMemo, useState } from "react";
import type { StatusPayload } from "@/hooks/use-deployment-status-controller";
import type { ProviderPreference, SubscriptionRuntime } from "@/lib/provider-config";
import { modelStatusReason, providerModelOptions } from "@/lib/model-status-presentation";
import { providerModelOverrideKey, resolveModelContext } from "@/lib/provider-model";

export function useProviderModelPresentation({
  providerPreference,
  subscriptionRuntime,
  statusPayload,
  onServerModelChange,
}: {
  readonly providerPreference: ProviderPreference;
  readonly subscriptionRuntime: SubscriptionRuntime | null | undefined;
  readonly statusPayload: StatusPayload | null;
  readonly onServerModelChange: (modelId: string) => void;
}) {
  const name = statusPayload?.model ?? (
    providerPreference.mode === "server"
      ? "deployment default"
      : subscriptionRuntime === "codex-subscription"
        ? providerPreference.modelId === "codex-auto" ? "ChatGPT / Automatic" : `ChatGPT / ${providerPreference.modelId}`
        : subscriptionRuntime === "claude-subscription"
          ? providerPreference.modelId === "claude-code-auto" ? "Claude / Automatic" : `Claude / ${providerPreference.modelId}`
          : `${providerPreference.providerId}/${providerPreference.modelId}`
  );
  const ready = Boolean(statusPayload?.online && statusPayload.modelAvailable);
  const selectedModelId = providerPreference.modelId || statusPayload?.deploymentModelId || "";
  const selectedModel = statusPayload?.catalog?.find((model) => model.id === selectedModelId);
  const override = providerPreference.contextWindowOverrides?.[providerModelOverrideKey(providerPreference, selectedModelId)];
  const modelContext = useMemo(() => resolveModelContext(selectedModel, override), [selectedModel, override]);
  const models = useMemo(() => providerModelOptions(statusPayload, providerPreference), [statusPayload, providerPreference]);
  const [showModelReasoning, setShowModelReasoning] = useState(true);
  const hasReasoningControl = selectedModel?.supportsReasoning === true;

  useEffect(() => {
    if (providerPreference.mode !== "server") return;
    const serverModelId = statusPayload?.deploymentModelId;
    if (!serverModelId || providerPreference.modelId) return;
    onServerModelChange(serverModelId);
  }, [onServerModelChange, providerPreference.mode, providerPreference.modelId, statusPayload?.deploymentModelId]);

  const modelUnavailableReason = ready ? undefined : modelStatusReason(statusPayload);
  return {
    modelName: name,
    modelReady: ready,
    modelContext,
    modelUnavailableReason,
    modelToolsUnavailable: selectedModel?.supportsFunctionCalling === false,
    picker: {
      selectedModelId,
      models,
      subscriptionRuntime,
      modelOnline: ready,
      providerOffline: statusPayload?.online === false && statusPayload.reason !== "model" && statusPayload.reason !== "busy",
      modelCatalogStaleSince: statusPayload?.stale ? statusPayload.lastUpdated : null,
      modelUnavailableReason,
      showModelReasoning: hasReasoningControl ? showModelReasoning : true,
      onShowModelReasoningChange: hasReasoningControl ? setShowModelReasoning : undefined,
    },
  };
}
