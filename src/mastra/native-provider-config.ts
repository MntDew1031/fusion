import { z } from "zod";
import { providerConfigSchema, providerKindSchema } from "../lib/provider-config";

export const nativeProviderKindSchema = z.enum([...providerKindSchema.options, "anthropic"]);
export const nativeProviderConfigSchema = providerConfigSchema.extend({ kind: nativeProviderKindSchema });

export type NativeProviderKind = z.infer<typeof nativeProviderKindSchema>;
export type NativeProviderConfig = z.infer<typeof nativeProviderConfigSchema>;
