import { createHash } from "node:crypto";
import type { z } from "zod";
import { readBoundedBody } from "@/lib/http-safety";
import { NativeAuthError } from "./errors";
const API_PATHS = new Set([
  "/api/native/v1/auth/start", "/api/native/v1/auth/exchange", "/api/native/v1/auth/refresh", "/api/native/v1/auth/cancel",
  "/api/native/v1/session", "/api/native/v1/capabilities", "/api/native/v1/handshake", "/api/native/v1/events",
  "/api/native/v1/vault-sync",
  "/api/native/v1/chat-sync",
  "/api/native/v1/shares", "/api/native/v1/citations/storage",
]);
export function classifyNativeApiPath(pathname: string) { return API_PATHS.has(pathname); }
export function classifyNativeBrowserPath(pathname: string) { return pathname === "/native/auth/authorize"; }
export function canonicalIssuer(value: string | undefined): string {
  try { const url = new URL(value ?? ""); if (url.protocol !== "https:" || url.username || url.password || url.origin !== value) throw new Error(); return url.origin; } catch { throw new NativeAuthError("backend_unavailable"); }
}
export function assertNativeOrigin(request: Request, issuer: string) {
  const origin = request.headers.get("origin");
  if (origin !== null && origin !== issuer) throw new NativeAuthError("access_denied");
  const protocol = request.headers.get("x-fusion-native-protocol");
  if (protocol !== null && protocol !== "1") throw new NativeAuthError("unsupported_protocol");
}
export function assertBrowserOrigin(request: Request, issuer: string) {
  assertNativeOrigin(request, issuer);
  if (request.headers.get("origin") !== issuer) throw new NativeAuthError("access_denied");
}
async function boundedText(request: Request, maxBytes = 8192, observeBytes?: (bytes: Uint8Array) => void) {
  try {
    const bytes = await readBoundedBody(request, maxBytes);
    observeBytes?.(bytes);
    return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
  } catch { throw new NativeAuthError("invalid_request"); }
}
export async function readNativeJson(request: Request, issuer: string, maxBytes?: number, observeBytes?: (bytes: Uint8Array) => void): Promise<unknown> {
  assertNativeOrigin(request, issuer);
  if (!/^application\/json(?:\s*;|$)/i.test(request.headers.get("content-type") ?? "")) throw new NativeAuthError("invalid_request");
  const text = await boundedText(request, maxBytes, observeBytes);
  try { return JSON.parse(text); } catch { throw new NativeAuthError("invalid_request"); }
}
export async function readNativeJsonWithHash(request: Request, issuer: string, maxBytes: number) {
  const digest = createHash("sha256");
  const body = await readNativeJson(request, issuer, maxBytes, (bytes) => { digest.update(bytes); });
  return { body, requestHash: digest.digest("hex") };
}
export function parseNative<T>(schema: z.ZodType<T>, value: unknown): T {
  if (value && typeof value === "object" && "protocolVersion" in value && value.protocolVersion !== 1) throw new NativeAuthError("unsupported_protocol");
  const parsed = schema.safeParse(value); if (!parsed.success) throw new NativeAuthError("invalid_request"); return parsed.data;
}
export async function readConsentForm(request: Request, issuer: string) {
  assertBrowserOrigin(request, issuer);
  if (!/^application\/x-www-form-urlencoded(?:\s*;|$)/i.test(request.headers.get("content-type") ?? "")) throw new NativeAuthError("invalid_request");
  const form = new URLSearchParams(await boundedText(request));
  const values: Record<string, string> = {};
  for (const [name, value] of form) { if (Object.hasOwn(values, name)) throw new NativeAuthError("invalid_request"); values[name] = value; }
  return values;
}
export function bearerToken(request: Request) {
  const auth = request.headers.get("authorization") ?? "";
  if (!/^Bearer fna1_[A-Za-z0-9_-]{43}$/.test(auth)) throw new NativeAuthError("session_revoked");
  return auth.slice(7);
}
export function noStoreJson(value: unknown, status = 200) { return Response.json(value, { status, headers: { "Cache-Control": "no-store", Pragma: "no-cache" } }); }
export function emptyResponse() { return new Response(null, { status: 204, headers: { "Cache-Control": "no-store", Pragma: "no-cache" } }); }
export function escapeHtml(value: string) { return value.replace(/[&<>"']/g, (character) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[character]!); }
