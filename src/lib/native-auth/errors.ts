import { NATIVE_BROWSER_APPEARANCE_HEAD, NATIVE_BROWSER_ERROR_CSP } from "./consent";

export const NATIVE_ERRORS = {
  invalid_request: [400, "The native authentication request is invalid.", false],
  invalid_grant: [400, "This sign-in attempt is invalid or expired. Start again.", false],
  consent_used: [400, "This sign-in already finished or was cancelled. Return to Fusion and start again.", false],
  access_denied: [403, "This identity is not authorized for native Fusion access.", false],
  session_expired: [401, "The native session expired. Sign in again.", false],
  session_revoked: [401, "The native session is unavailable. Sign in again.", false],
  unsupported_protocol: [426, "This native protocol version is not supported.", false],
  rate_limited: [429, "Native sign-in is temporarily at capacity. Try again later.", true],
  backend_unavailable: [503, "Native authentication is temporarily unavailable.", true],
} as const;
export type NativeErrorCode = keyof typeof NATIVE_ERRORS;
export class NativeAuthError extends Error {
  readonly code: NativeErrorCode;
  constructor(code: NativeErrorCode) { super(NATIVE_ERRORS[code][1]); this.code = code; }
}
export function nativeErrorResponse(error: unknown) {
  const code = error instanceof NativeAuthError ? error.code : "backend_unavailable";
  const [status, message, retryable] = NATIVE_ERRORS[code];
  return Response.json({ protocolVersion: 1, error: { code, message, retryable } }, {
    status, headers: { "Cache-Control": "no-store", "Pragma": "no-cache", ...(status === 429 ? { "Retry-After": "60" } : {}) },
  });
}

export function nativeBrowserErrorResponse(error: unknown, email: string | null, originDenied = false) {
  const code = error instanceof NativeAuthError ? error.code : "backend_unavailable";
  const status = NATIVE_ERRORS[code][0];
  const reason = originDenied ? "the request didn't come from this site" : code === "access_denied" ? "not on this server's access list" : ["session_expired", "session_revoked"].includes(code) ? "session expired" : NATIVE_ERRORS[code][1];
  const escapedEmail = email?.replace(/[&<>"']/g, (character) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[character]!);
  const html = `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Fusion Mac sign-in</title>${NATIVE_BROWSER_APPEARANCE_HEAD}</head><body><main><h1>Fusion Mac sign-in could not continue</h1>${escapedEmail ? `<p>Signed in as <strong>${escapedEmail}</strong>.</p>` : ""}<p role="alert">${reason}</p><p>Return to Fusion Mac and start sign-in again.</p></main></body></html>`;
  return new Response(html, { status, headers: { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store", "Referrer-Policy": "no-referrer", "Content-Security-Policy": NATIVE_BROWSER_ERROR_CSP, "X-Frame-Options": "DENY" } });
}
