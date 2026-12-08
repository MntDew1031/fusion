import { z } from "zod";
import { nativeTextFits } from "./text";
import { nativeScopeSchema, nativeScopesSchema } from "./scopes";
// Fixed redirect per native client. Never client-supplied; the stored transaction client selects one.
export const NATIVE_CALLBACKS = Object.freeze({ macos: "com.obsidian-raven.fusion.mac.dev:/auth/callback", ios: "com.obsidian-raven.fusion.ios:/auth/callback" } as const);
export const NATIVE_CALLBACK = NATIVE_CALLBACKS.macos;
export const nativeClientSchema = z.enum(["macos", "ios"]);
export type NativeClient = z.infer<typeof nativeClientSchema>;
export const NATIVE_CAPABILITIES = ["identity.read", "capabilities.read", "session.revoke"] as const;
export const opaqueSchema = z.string().regex(/^[A-Za-z0-9_-]{43}$/);
export const verifierSchema = z.string().min(43).max(128).regex(/^[A-Za-z0-9._~-]+$/);
export const startRequestSchema = z.object({ protocolVersion: z.literal(1), state: opaqueSchema, codeChallenge: opaqueSchema, codeChallengeMethod: z.literal("S256"), client: nativeClientSchema.optional(), scope: nativeScopeSchema.optional(), scopes: nativeScopesSchema.optional() }).strict().refine((value) => value.scope === undefined || value.scopes === undefined);
export const exchangeRequestSchema = z.object({ protocolVersion: z.literal(1), transactionId: z.string().uuid(), code: opaqueSchema, codeVerifier: verifierSchema }).strict();
export const refreshRequestSchema = z.object({ protocolVersion: z.literal(1), sessionId: z.string().uuid(), refreshToken: z.string().regex(/^fnr1_[A-Za-z0-9_-]{43}$/) }).strict();
export const cancelRequestSchema = exchangeRequestSchema.omit({ code: true });
export const consentRequestSchema = z.object({ transactionId: z.string().uuid(), nonce: opaqueSchema, decision: z.enum(["allow", "deny"]) }).strict();
export const nativeUserSchema = z.object({ id: z.string().min(1).max(200), email: z.string().email().max(320).refine((value) => nativeTextFits(value, 320)), emailVerified: z.boolean(), firstName: z.string().max(200).nullable(), lastName: z.string().max(200).nullable() }).strict();
export const nativeGrantSchema = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("membership"), membershipId: z.string().uuid(), userId: z.string().min(1).max(200) }).strict(),
  z.object({ kind: z.literal("allowlist-user"), userId: z.string().min(1).max(200) }).strict(),
  z.object({ kind: z.literal("allowlist-email"), userId: z.string().min(1).max(200), email: z.string().email().max(320) }).strict(),
]);
export const nativeIdentitySchema = z.object({ user: nativeUserSchema, workosSessionId: z.string().min(1).max(200), workosSessionExpiresAt: z.number().int().positive(), organizationId: z.string().min(1).max(200).refine((value) => nativeTextFits(value, 256)).nullable(), grant: nativeGrantSchema }).strict();
export type NativeUser = z.infer<typeof nativeUserSchema>;
export type NativeGrant = z.infer<typeof nativeGrantSchema>;
export type NativeIdentity = z.infer<typeof nativeIdentitySchema>;
export type NativeIdentityValidator = (identity: NativeIdentity) => Promise<NativeIdentity>;
export type NativeStartRequest = z.infer<typeof startRequestSchema>;
export type NativeExchangeRequest = z.infer<typeof exchangeRequestSchema>;
export type NativeCancelRequest = z.infer<typeof cancelRequestSchema>;
export function capabilityDescriptor(issuer: string, refreshSupported = false) {
  return { protocolVersion: 1 as const, issuer, supportedProtocolVersions: [1], authentication: { method: "browser-pkce-broker", refreshSupported }, capabilities: [...NATIVE_CAPABILITIES] };
}
