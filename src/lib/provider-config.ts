import { z } from "zod";

export const providerKindSchema = z.enum([
  "ollama",
  "llamacpp",
  "litellm",
  "openai",
  "openrouter",
  "custom",
]);

export const subscriptionRuntimeSchema = z.enum([
  "codex-subscription",
  "claude-subscription",
]);

export const subscriptionReasoningEffortSchema = z.enum([
  "low",
  "medium",
  "high",
  "xhigh",
]);

export const providerConfigSchema = z.object({
  kind: providerKindSchema,
  providerId: z.string().trim().min(1).max(80),
  modelId: z.string().trim().min(1).max(200),
  baseUrl: z
    .string()
    .trim()
    .url()
    .max(500)
    .refine((value) => value.startsWith("http://") || value.startsWith("https://"), {
      message: "Base URL must use http:// or https://",
    }),
  apiKey: z.string().max(1_000).optional(),
});

export const providerPreferenceSchema = z.object({
  mode: z.enum([
    "server",
    ...subscriptionRuntimeSchema.options,
    ...providerKindSchema.options,
  ]),
  providerId: z.string().trim().min(1).max(80),
  modelId: z.string().trim().max(200),
  reasoningEffort: subscriptionReasoningEffortSchema.default("medium"),
  baseUrl: z.string().trim().max(500),
  apiKey: z.string().max(1_000),
  contextWindowOverrides: z.record(z.string(), z.number().int()).optional(),
}).refine(({ mode, modelId }) => mode === "server" || modelId.length > 0, {
  message: "Choose a model.",
  path: ["modelId"],
});

export type ProviderKind = z.infer<typeof providerKindSchema>;
export type SubscriptionRuntime = z.infer<typeof subscriptionRuntimeSchema>;
export type SubscriptionReasoningEffort = z.infer<typeof subscriptionReasoningEffortSchema>;
export type ProviderConfig = z.infer<typeof providerConfigSchema>;
export type ProviderPreference = z.infer<typeof providerPreferenceSchema>;

export const DEFAULT_PROVIDER_PREFERENCE: ProviderPreference = {
  mode: "server",
  providerId: "ollama",
  modelId: "",
  reasoningEffort: "medium",
  baseUrl: "http://127.0.0.1:11434/v1",
  apiKey: "",
};

export const PROVIDER_PRESETS: Record<
  ProviderKind,
  Pick<ProviderPreference, "providerId" | "modelId" | "baseUrl">
> = {
  ollama: {
    providerId: "ollama",
    modelId: "qwen3:4b-instruct-2507-q4_K_M",
    baseUrl: "http://192.0.2.10:11434/v1",
  },
  llamacpp: {
    providerId: "llamacpp",
    modelId: "local-model",
    baseUrl: "http://192.0.2.10:8080/v1",
  },
  litellm: {
    providerId: "litellm",
    modelId: "SP-gemma4:26b",
    baseUrl: "http://192.0.2.146:31031/v1",
  },
  openai: {
    providerId: "openai",
    modelId: "gpt-4.1-mini",
    baseUrl: "https://api.openai.com/v1",
  },
  openrouter: {
    providerId: "openrouter",
    modelId: "openai/gpt-4.1-mini",
    baseUrl: "https://openrouter.ai/api/v1",
  },
  custom: {
    providerId: "custom",
    modelId: "model-name",
    baseUrl: "https://example.com/v1",
  },
};

export function normalizeCompatibleBaseUrl(baseUrl: string) {
  const normalized = baseUrl.trim().replace(/\/+$/, "");
  return normalized.endsWith("/v1") ? normalized : `${normalized}/v1`;
}

export function preferenceToProviderConfig(
  preference: ProviderPreference,
): ProviderConfig | undefined {
  if (
    preference.mode === "server" ||
    subscriptionRuntimeSchema.safeParse(preference.mode).success
  ) {
    return undefined;
  }

  return providerConfigSchema.parse({
    kind: preference.mode,
    providerId: preference.providerId,
    modelId: preference.modelId,
    baseUrl: normalizeCompatibleBaseUrl(preference.baseUrl),
    apiKey: preference.apiKey.trim() || undefined,
  });
}

export function preferenceToSubscriptionRuntime(
  preference: ProviderPreference,
): SubscriptionRuntime | undefined {
  const parsed = subscriptionRuntimeSchema.safeParse(preference.mode);
  return parsed.success ? parsed.data : undefined;
}

export function providerDisplayName(config: Pick<ProviderConfig, "providerId" | "modelId">) {
  return `${config.providerId}/${config.modelId}`;
}
