// Classify recognizable LiteLLM aliases for local policy. The configured ID
// remains opaque to persistence, proof binding and provider dispatch.
const qwenFamilySuffix = /(?:^|[./:_-])qwen(3\.8|4)(?:[-:][0-9]+(?:\.[0-9]+)?b)?$/i;

export function nativeLiteLLMQwenFamily(provider?: { kind: string; modelId: string }): "qwen3.8" | "qwen4" | undefined {
  if (provider?.kind !== "litellm") return undefined;
  const id = provider.modelId;
  if (Buffer.byteLength(id) > 200 || id !== id.trim() || /[\p{Cc}\p{Cf}]/u.test(id)) return undefined;
  const version = qwenFamilySuffix.exec(id)?.[1];
  if (version === "3.8") return "qwen3.8";
  if (version === "4") return "qwen4";
  return undefined;
}
