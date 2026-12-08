import { useState } from "react";
import { modelContextLabel, providerModelOptions } from "@/lib/model-status-presentation";
import type { ProviderPreference } from "@/lib/provider-config";
import type { StatusPayload } from "@/hooks/use-deployment-status-controller";
import { MAX_CONTEXT_OVERRIDE, MIN_CONTEXT_OVERRIDE, providerModelOverrideKey } from "@/lib/provider-model";

export function useProviderSettingsContext(draft: ProviderPreference, saved: ProviderPreference, status: Partial<StatusPayload> | null) {
  const [edit, setEdit] = useState<{ key: string; value: string } | null>(null);
  const modelId = draft.modelId || status?.deploymentModelId || "";
  const model = status?.catalog?.find((entry) => entry.id === modelId);
  const key = providerModelOverrideKey(draft, modelId);
  const previous = saved.contextWindowOverrides?.[key];
  const input = (edit?.key === key ? edit.value : previous?.toString()) ?? "";
  const tokens = input ? Number(input) : undefined;
  const canOverride = Boolean(modelId && model?.contextWindow == null);
  const invalid = canOverride && tokens !== undefined && (!Number.isInteger(tokens)
    || tokens < MIN_CONTEXT_OVERRIDE || tokens > MAX_CONTEXT_OVERRIDE);
  const modelOverrides = { ...saved.contextWindowOverrides };
  if (canOverride && edit?.key === key && !invalid) {
    if (tokens === undefined) delete modelOverrides[key];
    else modelOverrides[key] = tokens;
  }

  return {
    modelId,
    model,
    canOverride,
    input,
    setInput: (value: string) => setEdit({ key, value }),
    invalid,
    detail: modelId ? modelContextLabel(model, invalid ? previous : tokens) : undefined,
    options: providerModelOptions(status, { ...draft, contextWindowOverrides: modelOverrides }),
    change: canOverride && edit?.key === key && tokens !== previous ? { modelId, contextWindowTokens: tokens ?? null } : undefined,
  };
}
