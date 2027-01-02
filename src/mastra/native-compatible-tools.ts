type ToolRejection = "parallel-option" | "tools-unsupported";

const unsupportedToolCodes = new Set(["tools_not_supported", "tool_calling_not_supported", "unsupported_tools"]);
const parameterErrorCodes = new Set<unknown>([null, undefined, 400, 422, "400", "422",
  "invalid_request_error", "unsupported_parameter", "unsupported_value", "invalid_parameter", "invalid_value"]);
const vllmAutoDisabled = '"auto" tool choice requires --enable-auto-tool-choice and --tool-call-parser to be set';

export class NativeToolsUnsupportedError extends Error {
  constructor() {
    super("The compatible endpoint declined tool calling.");
    this.name = "NativeToolsUnsupportedError";
  }
}

function record(value: unknown): Record<string, unknown> | undefined {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown> : undefined;
}

function classifyRejection(payload: unknown): ToolRejection | undefined {
  const envelope = record(payload);
  const error = record(envelope?.error) ?? envelope;
  const message = typeof error?.message === "string" ? error.message : "";
  if ((typeof error?.code === "string" && unsupportedToolCodes.has(error.code))
      || (error?.param === "tools" && error.code === "unsupported_parameter")
      || message === vllmAutoDisabled
      || (typeof envelope?.error === "string" && /^[A-Za-z0-9._:/-]{1,200} does not support tools[.]?$/.test(envelope.error))) {
    return "tools-unsupported";
  }
  if (!parameterErrorCodes.has(error?.code)) return undefined;
  if (error?.param === "parallel_tool_calls"
      || /^litellm\.UnsupportedParamsError: [\w.-]+ does not support parameters: (?:\['parallel_tool_calls'\]|\{'parallel_tool_calls': False\})(?:,|\.|$)/.test(message)
      || /^(?:litellm\.UnsupportedParamsError: )?parallel_tool_calls\s*=\s*false is not supported\b/i.test(message)) {
    return "parallel-option";
  }
  // FastAPI's strict request shape can reject the same optional top-level field.
  const detail = envelope?.detail;
  const validation = Array.isArray(detail) && detail.length === 1 ? record(detail[0]) : undefined;
  const location = validation?.loc;
  if (validation?.type === "extra_forbidden" && Array.isArray(location)
      && location.length === 2 && location[0] === "body" && location[1] === "parallel_tool_calls") {
    return "parallel-option";
  }
  return undefined;
}

/** Inspect a bounded copy of a structured validation error. The adapter still
 * owns ordinary failures. No provider wording leaves this check. */
export async function nativeCompatibleToolRejection(response: Response): Promise<ToolRejection | undefined> {
  const limit = 8192;
  if ((response.status !== 400 && response.status !== 422) || !response.body
      || !/^application\/(?:json|[^;]+\+json)(?:\s*;|$)/i.test(response.headers.get("content-type") ?? "")
      || Number(response.headers.get("content-length")) > limit) return undefined;
  const reader = response.clone().body!.getReader();
  const decoder = new TextDecoder();
  let bytes = 0;
  let text = "";
  try {
    for (;;) {
      const chunk = await reader.read();
      if (chunk.done) return classifyRejection(JSON.parse(text + decoder.decode()));
      bytes += chunk.value.byteLength;
      if (bytes > limit) return undefined;
      text += decoder.decode(chunk.value, { stream: true });
    }
  } catch {
    return undefined;
  } finally {
    // A tee can wait for its other branch to be consumed by the adapter.
    void reader.cancel().catch(() => {});
  }
}
