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

export const nativeProviderConfigSchema = providerConfigSchema.extend({
  kind: nativeProviderKindSchema,
  namedAdapter: nativeNamedModelAdapterSchema.optional(),
}).refine(nativeNamedModelIdentityMatches);

export type NativeProviderKind = z.infer<typeof nativeProviderKindSchema>;
export type NativeNamedModelAdapter = z.infer<typeof nativeNamedModelAdapterSchema>;
export type NativeProviderConfig = z.infer<typeof nativeProviderConfigSchema>;
