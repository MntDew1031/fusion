import { z } from "zod";
import { SHARE_CAPABILITY, shareEnabled } from "../share-feature";
import { VAULT_SYNC_CAPABILITY, vaultSyncEnabled } from "../vault-sync-feature";
import { CHAT_SYNC_CAPABILITY, chatSyncEnabled } from "../chat-sync-feature";

export const nativeScopeSchema = z.enum([VAULT_SYNC_CAPABILITY, SHARE_CAPABILITY, CHAT_SYNC_CAPABILITY]);
export type NativeScope = z.infer<typeof nativeScopeSchema>;
export const nativeScopesSchema = z.array(nativeScopeSchema).min(1).max(2)
  .refine((scopes) => new Set(scopes).size === scopes.length)
  .refine((scopes) => scopes.length === 1 || !scopes.includes(SHARE_CAPABILITY));

export function storedNativeScopes(value: string | null): NativeScope[] {
  if (value === null) return [];
  const single = nativeScopeSchema.safeParse(value);
  return single.success ? [single.data] : nativeScopesSchema.parse(JSON.parse(value));
}

export const storedNativeScopeSchema = z.string().nullable().refine((value) => {
  try { storedNativeScopes(value); return true; } catch { return false; }
});

export function serializeNativeScopes(scopes: NativeScope[]) {
  if (scopes.length === 0) return null;
  // Keep scalar grants readable by existing deployments; combined grants fail closed there.
  return scopes.length === 1 ? scopes[0] : JSON.stringify([...scopes].sort());
}

export function nativeScopeEnabled(scope: NativeScope) {
  if (scope === CHAT_SYNC_CAPABILITY) return chatSyncEnabled();
  return scope === SHARE_CAPABILITY ? shareEnabled() : vaultSyncEnabled();
}
