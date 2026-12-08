/**
 * Turns a transport-level chat failure into something a person can act on.
 *
 * A failed request surfaces the raw response body as the error message, and
 * Fusion's own API routes answer with a JSON envelope. Rendering that verbatim
 * showed users text like `{"error":"..."}`, so the envelope is unwrapped before
 * anything else. Where a bare message does not say what to do next, this adds
 * the next step rather than restating the failure.
 */

/** Extracts `{ "error": "..." }` from an API response body used as an error message. */
function unwrapErrorEnvelope(message: string) {
  const trimmed = message.trim();
  if (!trimmed.startsWith("{") && !trimmed.startsWith("[")) return message;
  try {
    const parsed = JSON.parse(trimmed) as { error?: unknown; message?: unknown; issues?: unknown };
    const detail =
      typeof parsed.error === "string" ? parsed.error : typeof parsed.message === "string" ? parsed.message : null;
    if (!detail) return message;
    // Validation failures carry field issues that are noise for a reader.
    return Array.isArray(parsed.issues) && parsed.issues.length > 0 ? `${detail}.` : detail;
  } catch {
    return message;
  }
}

export function friendlyChatError(message: string) {
  const unwrapped = unwrapErrorEnvelope(message);

  // Some interrupted AI SDK requests surface an Error with an empty message.
  // Never render an alert that has neither a visible explanation nor an
  // accessible name: the user cannot distinguish that state from a visual
  // glitch and has no recovery path.
  if (!unwrapped.trim()) {
    return "Fusion could not start that model response. Retry once; if it happens again, choose another available model in Models.";
  }

  if (/network error|failed to fetch|transfer closed/i.test(unwrapped)) {
    return "The model stream closed before it finished. Retry once; if this follows a tool call, choose a stronger tool-capable model in Models.";
  }
  if (/cross-origin state changes/i.test(unwrapped)) {
    return "Fusion refused this request because the page origin did not match the server. Reload the page, and if you reached Fusion by IP or a LAN name, ask your operator to set FUSION_PUBLIC_URL to that exact address.";
  }
  if (/monthly model request limit|estimated input-token limit/i.test(unwrapped)) {
    return `${unwrapped} Usage resets at the start of the next UTC month; an administrator can raise the ceiling.`;
  }
  if (/administrator suspended this capability/i.test(unwrapped)) {
    // Already carries the operator's own reason; padding it would only bury that.
    return unwrapped;
  }
  if (/model .*not found|no such model|does not exist/i.test(unwrapped)) {
    return `${unwrapped} Choose an available model in Models — the deployment's provider does not offer the selected one.`;
  }
  return unwrapped;
}
