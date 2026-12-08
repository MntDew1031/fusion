import { DEFAULT_CONTEXT_WINDOW_TOKENS } from "@/lib/context-contributions";
import { normalizeCompatibleBaseUrl, type ProviderPreference } from "@/lib/provider-config";

export interface ProviderModel {
  readonly id: string;
  readonly name: string;
  readonly contextWindow: number | null;
  readonly maxOutputTokens: number | null;
  readonly supportsReasoning: boolean | null;
  readonly supportsFunctionCalling: boolean | null;
  readonly supportsVision: boolean | null;
}

export const MIN_CONTEXT_OVERRIDE = 1_024;
export const MAX_CONTEXT_OVERRIDE = 10_000_000;

export type ProviderContextOverrideChange = {
  readonly modelId: string;
  readonly contextWindowTokens: number | null;
};

export function providerModelOverrideKey(
  preference: Pick<ProviderPreference, "mode" | "baseUrl" | "modelId">,
  modelId = preference.modelId,
) {
  if (preference.mode === "server") return JSON.stringify(["server", modelId]);
  try {
    const url = new URL(normalizeCompatibleBaseUrl(preference.baseUrl));
    return JSON.stringify([preference.mode, url.origin + url.pathname, modelId]);
  } catch {
    return JSON.stringify([preference.mode, "", modelId]);
  }
}

export function resolveModelContext(model: ProviderModel | undefined, override: number | undefined) {
  const contextWindowTokens = model?.contextWindow ?? override ?? DEFAULT_CONTEXT_WINDOW_TOKENS;
  const maximumOutput = model?.maxOutputTokens;
  // Independent input/output limits can overlap, so use the fallback when output would consume the whole window.
  const replyReserveTokens = maximumOutput && maximumOutput < contextWindowTokens
    ? maximumOutput
    : Math.max(1, Math.floor(contextWindowTokens / 4));
  return {
    contextWindowTokens,
    inputBudgetTokens: Math.max(1, contextWindowTokens - replyReserveTokens),
    replyReserveTokens,
    source: model?.contextWindow != null ? "provider" as const : override != null ? "override" as const : "unknown" as const,
  };
}

export function formatContextSize(tokens: number) {
  return new Intl.NumberFormat("en", { notation: "compact", maximumFractionDigits: 0 }).format(tokens);
}
