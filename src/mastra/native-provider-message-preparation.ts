import { types } from "node:util";

/** Request-owned context preparation. The callback sees the exact serialized
 * provider body, never authorization headers. It may replace messages only.
 * This seam does not itself enable compaction, tools, retries or another model.
 */
export type NativeProviderMessagePreparation = (
  originalBody: string,
  signal: AbortSignal | undefined,
) => Promise<readonly unknown[]>;

export const NATIVE_PROVIDER_PREPARED_BODY_BYTES = 8 * 1_024 * 1_024;

function invalid(): never {
  // Do not include request data or callback output in diagnostic text.
  throw new Error("Native provider message preparation is invalid.");
}

function boundedJSON(value: unknown, ancestors = new Set<object>(), depth = 0,
  count = { value: 0 }): void {
  if (depth > 64 || ++count.value > 200_000) invalid();
  if (value === null || typeof value === "string" || typeof value === "boolean") return;
  if (typeof value === "number") { if (!Number.isFinite(value)) invalid(); return; }
  if (typeof value !== "object" || types.isProxy(value) || ancestors.has(value)) invalid();
  const array = Array.isArray(value);
  if (array && Object.getPrototypeOf(value) !== Array.prototype) invalid();
  if (!array && Object.getPrototypeOf(value) !== Object.prototype
    && Object.getPrototypeOf(value) !== null) invalid();
  if (Object.getOwnPropertySymbols(value).length) invalid();
  ancestors.add(value);
  const properties = Object.getOwnPropertyDescriptors(value);
  for (const [key, descriptor] of Object.entries(properties)) {
    if (array && key === "length") continue;
    if (array && (!/^(0|[1-9][0-9]*)$/.test(key)
      || !Number.isSafeInteger(Number(key)) || Number(key) >= value.length)) invalid();
    if (!descriptor.enumerable || !("value" in descriptor)) invalid();
    boundedJSON(descriptor.value, ancestors, depth + 1, count);
  }
  // Sparse arrays would serialize missing values as null instead of rejecting.
  if (array && Object.keys(properties).length !== value.length + 1) invalid();
  ancestors.delete(value);
}

/** Preserve every original non-message field, including actual active tool
 * schemas, output reservation and streaming configuration. Original body bytes
 * are immutable, and validation finishes before the transport may dispatch.
 */
export async function prepareNativeProviderMessages(
  body: string,
  signal: AbortSignal | undefined,
  prepare: NativeProviderMessagePreparation,
): Promise<string> {
  signal?.throwIfAborted();
  if (Buffer.byteLength(body, "utf8") > NATIVE_PROVIDER_PREPARED_BODY_BYTES) invalid();
  let original: unknown;
  try { original = JSON.parse(body); } catch { invalid(); }
  if (!original || typeof original !== "object" || Array.isArray(original)
    || !Array.isArray((original as Record<string, unknown>).messages)) invalid();
  const messages = await prepare(body, signal);
  signal?.throwIfAborted();
  if (!Array.isArray(messages) || messages.length === 0) invalid();
  boundedJSON(messages);
  for (const message of messages) {
    if (!message || typeof message !== "object" || Array.isArray(message)
      || !["system", "user", "assistant", "tool"].includes(message.role)) invalid();
    const hasContent = typeof message.content === "string" || Array.isArray(message.content);
    const hasCalls = message.role === "assistant" && Array.isArray(message.tool_calls)
      && message.tool_calls.length > 0;
    if (!hasContent && !(hasCalls && (message.content === null || message.content === undefined))) invalid();
    if (message.role === "tool" && (typeof message.tool_call_id !== "string" || !message.tool_call_id)) invalid();
  }
  const rebuilt = JSON.stringify({ ...original, messages });
  if (Buffer.byteLength(rebuilt, "utf8") > NATIVE_PROVIDER_PREPARED_BODY_BYTES) invalid();
  signal?.throwIfAborted();
  return rebuilt;
}
