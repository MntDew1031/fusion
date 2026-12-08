/**
 * Managed previews contain workspace-controlled HTML and JavaScript. The
 * response-level sandbox keeps that content on an opaque origin even when a
 * user opens the proxy URL directly instead of through Fusion's iframe.
 */
export const PREVIEW_CONTENT_SECURITY_POLICY = [
  "sandbox allow-scripts allow-forms allow-modals allow-popups",
  "default-src 'self' 'unsafe-inline' 'unsafe-eval' data: blob:",
  "connect-src 'self'",
  "frame-ancestors 'self'",
].join("; ");

export const MANAGED_PREVIEW_UNAVAILABLE = "Managed previews require per-session isolation.";

const forwardedResponseHeaders = new Set(["content-type", "etag", "last-modified"]);

export function previewProxyResponseHeaders(upstream: Headers) {
  const headers = new Headers({
    "cache-control": "private, no-store",
    "content-security-policy": PREVIEW_CONTENT_SECURITY_POLICY,
    "x-content-type-options": "nosniff",
  });
  upstream.forEach((value, key) => {
    if (forwardedResponseHeaders.has(key)) headers.set(key, value);
  });
  const mimeType = headers.get("content-type")?.split(";", 1)[0].trim().toLowerCase();
  return { headers, isHtml: mimeType === "text/html" };
}
