import { z } from "zod";
import { providerConfigSchema, providerKindSchema } from "../lib/provider-config";

export const nativeProviderKindSchema = z.enum([...providerKindSchema.options, "anthropic"]);
export const nativeNamedModelAdapterSchema = z.enum(["openai-compatible", "anthropic-compatible", "ollama"]);

export function isNativeModelConnectionID(id: string): boolean {
  return /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/.test(id);
}

export function nativeNamedModelIdentityMatches(provider: {
  namedAdapter?: z.infer<typeof nativeNamedModelAdapterSchema>;
  kind: z.infer<typeof nativeProviderKindSchema>;
  providerId: string;
}): boolean {
  if (!provider.namedAdapter) return true;
  const kindForAdapter = {
    "openai-compatible": "custom",
    "anthropic-compatible": "anthropic",
    ollama: "ollama",
  } as const;
  return isNativeModelConnectionID(provider.providerId) && provider.kind === kindForAdapter[provider.namedAdapter];
}

export const nativeOllamaContextSchema = z.object({
  requestedTokens: z.number().int().min(1_000).max(2_000_000),
  activeTokens: z.number().int().min(1_000).max(2_000_000),
}).strict().refine(result => result.activeTokens < result.requestedTokens);

export const nativeProviderConfigSchema = providerConfigSchema.extend({
  kind: nativeProviderKindSchema,
  namedAdapter: nativeNamedModelAdapterSchema.optional(),
  ollamaGeneralDefaultTokens: z.number().int().min(1_000).max(2_000_000).optional(),
  ollamaPreviousContext: nativeOllamaContextSchema.optional(),
}).refine(nativeNamedModelIdentityMatches)
  .refine(provider => provider.kind === "ollama" || (provider.ollamaGeneralDefaultTokens === undefined && provider.ollamaPreviousContext === undefined));

export type NativeProviderKind = z.infer<typeof nativeProviderKindSchema>;
export type NativeNamedModelAdapter = z.infer<typeof nativeNamedModelAdapterSchema>;
export type NativeProviderConfig = z.infer<typeof nativeProviderConfigSchema>;
