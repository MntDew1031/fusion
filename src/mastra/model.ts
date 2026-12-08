import { createOpenAICompatible } from "@ai-sdk/openai-compatible";
import type { MastraModelConfig } from "@mastra/core/llm";
import type { RequestContext } from "@mastra/core/request-context";
import { combineReportedTokenUsage, reportedNativeTokenUsage } from "./native-token-usage";
import {
  normalizeCompatibleBaseUrl,
  providerConfigSchema,
  providerDisplayName,
  type ProviderConfig,
} from "@/lib/provider-config";

export const environmentProviderConfig = providerConfigSchema.parse({
  kind: process.env.AI_PROVIDER_KIND ?? "ollama",
  providerId: process.env.AI_PROVIDER_ID ?? "ollama",
  modelId:
    process.env.AI_MODEL ??
    process.env.OLLAMA_MODEL ??
    "qwen3:4b-instruct-2507-q4_K_M",
  baseUrl: normalizeCompatibleBaseUrl(
    process.env.AI_BASE_URL ??
      process.env.OLLAMA_BASE_URL ??
      "http://127.0.0.1:11434",
  ),
  apiKey:
    process.env.AI_API_KEY ?? process.env.OLLAMA_API_KEY ?? "ollama-local",
});

export function providerConfigToModel(config: ProviderConfig): MastraModelConfig {
  const baseURL = normalizeCompatibleBaseUrl(config.baseUrl);
  const apiKey = config.apiKey || "not-required";
  if (config.kind === "litellm") {
    return createOpenAICompatible({
      name: config.providerId,
      baseURL,
      apiKey,
      supportsStructuredOutputs: true,
      includeUsage: true,
    }).chatModel(config.modelId);
  }
  return {
    providerId: config.providerId,
    modelId: config.modelId,
    url: baseURL,
    apiKey,
  };
}

export function reportedProviderTokenUsage(steps: readonly { usage: { raw?: unknown } }[]) {
  return combineReportedTokenUsage(steps.map(({ usage }) => {
    const reported = reportedNativeTokenUsage(usage.raw);
    if (reported.totalTokens === undefined && reported.inputTokens !== undefined && reported.outputTokens !== undefined) {
      reported.totalTokens = reported.inputTokens + reported.outputTokens;
    }
    return reported;
  }));
}

export function resolveProviderConfig<TContext>(
  requestContext?: RequestContext<TContext>,
) {
  const configured = requestContext?.get(
    "provider-config" as never,
  ) as ProviderConfig | undefined;
  return configured ?? environmentProviderConfig;
}

export function dynamicProviderModel<TContext>({
  requestContext,
}: {
  requestContext: RequestContext<TContext>;
}) {
  return providerConfigToModel(resolveProviderConfig(requestContext));
}

export const environmentModel = providerConfigToModel(environmentProviderConfig);
export const environmentDisplayName = providerDisplayName(
  environmentProviderConfig,
);
