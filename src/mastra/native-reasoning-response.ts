/** Preserve the installed compatible SDK's reasoning parser; normalize Ollama's
 * additional `thinking` spelling without changing requests or provider history. */
export class NativeProviderStreamDisconnectedError extends Error {
  constructor() { super("Model response stream closed before its terminal event."); }
}

export function nativeReasoningResponse(response: Response, checkCompletion = false, redactErrors = false): Response {
  if (!response.ok || !response.body || !response.headers.get("content-type")?.includes("text/event-stream")) return response;
  let pending = "";
  let sawOutput = false;
  let sawTerminal = false;
  const normalize = (line: string): string => {
    if (!line.startsWith("data:")) return line;
    let value;
    try { value = JSON.parse(line.slice(5)); } catch { return line; }
    if (value?.error && typeof value.error === "object") {
      if (checkCompletion) sawTerminal = true;
      if (redactErrors) return 'data: {"error":{"message":"The selected model server interrupted its response."}}';
    }
    if (!Array.isArray(value?.choices)) return line;
    let changed = false;
    for (const choice of value.choices) {
      const delta = choice?.delta;
      if (checkCompletion) {
        if (typeof choice?.finish_reason === "string" && choice.finish_reason) sawTerminal = true;
        if (delta && (delta.content || delta.reasoning_content || delta.reasoning || delta.thinking || delta.tool_calls?.length)) sawOutput = true;
      }
      if (delta && typeof delta.thinking === "string" && delta.reasoning_content == null && delta.reasoning == null) {
        delta.reasoning_content = delta.thinking;
        changed = true;
      }
    }
    return changed ? `data: ${JSON.stringify(value)}` : line;
  };
  const body = response.body.pipeThrough(new TextDecoderStream()).pipeThrough(new TransformStream<string, string>({
    transform(chunk, controller) {
      pending += chunk;
      let index;
      while ((index = pending.indexOf("\n")) >= 0) {
        const line = pending.slice(0, index);
        if (line.length > 1_048_576) throw new Error("Native response line exceeds limit.");
        controller.enqueue(normalize(line) + "\n");
        pending = pending.slice(index + 1);
      }
      if (pending.length > 1_048_576) throw new Error("Native response line exceeds limit.");
    },
    flush(controller) {
      if (pending) controller.enqueue(normalize(pending));
      if (checkCompletion && sawOutput && !sawTerminal) throw new NativeProviderStreamDisconnectedError();
    },
  })).pipeThrough(new TextEncoderStream());
  return new Response(body, { status: response.status, statusText: response.statusText, headers: response.headers });
}
