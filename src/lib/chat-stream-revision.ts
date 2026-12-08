function boundedStringRevision(value: unknown): string {
  if (typeof value !== "string") return "0:0";
  let hash = 2166136261;
  const sample = value.length <= 256
    ? value
    : `${value.slice(0, 128)}${value.slice(-128)}`;
  for (let index = 0; index < sample.length; index += 1) {
    hash ^= sample.charCodeAt(index);
    hash = Math.imul(hash, 16777619);
  }
  return `${value.length}:${hash >>> 0}`;
}

function boundedUnknownRevision(value: unknown): string {
  if (value === undefined) return "undefined";
  try {
    return boundedStringRevision(JSON.stringify(value));
  } catch {
    return "unserializable";
  }
}

/**
 * Produces a content-free revision for fields that can change visible chat
 * geometry. The returned value contains only lengths and bounded hashes; it is
 * never persisted or emitted as telemetry.
 */
export function chatDisplayRevision(parts: readonly unknown[]): string {
  return parts.map((part) => {
    if (!part || typeof part !== "object") return "unknown";
    const value = part as Record<string, unknown>;
    const type = typeof value.type === "string" ? value.type : "unknown";
    const state = typeof value.state === "string" ? value.state : "";
    if (type === "text" || type === "reasoning") {
      return `${type}:${state}:${boundedStringRevision(value.text)}`;
    }
    if (type === "file") {
      return `${type}:${boundedStringRevision(value.filename)}:${boundedStringRevision(value.mediaType)}:${boundedStringRevision(value.url)}`;
    }
    if (type.startsWith("tool-") || type === "dynamic-tool") {
      return [
        type,
        state,
        boundedStringRevision(value.toolCallId),
        boundedUnknownRevision(value.input),
        boundedUnknownRevision(value.output),
        boundedStringRevision(value.errorText),
        boundedUnknownRevision(value.approval),
      ].join(":");
    }
    if (type.startsWith("data-")) {
      return `${type}:${boundedUnknownRevision(value.data)}`;
    }
    return type;
  }).join("|");
}

const nonDisplayableUIMessageEvents = new Set([
  "start",
  "finish",
  "message-metadata",
]);

/** Raw transport metadata must not enter the visible event-to-paint ledger. */
export function uiMessageEventIsDisplayable(value: unknown): boolean {
  if (!value || typeof value !== "object") return false;
  const type = (value as { type?: unknown }).type;
  return typeof type === "string" && !nonDisplayableUIMessageEvents.has(type);
}
