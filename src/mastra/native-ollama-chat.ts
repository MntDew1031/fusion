/**
 * Ollama's OpenAI-compatible /v1/chat/completions always loads a model with
 * Ollama's own 4,096-token context. Its native /api/chat accepts options.num_ctx.
 * Translate at the same fetch boundary as the Anthropic-compatible route, after
 * Fusion has prepared the prompt and applied its existing tool policy.
 */
import { NativeProviderStreamDisconnectedError } from "./native-reasoning-response";
type JsonObject = Record<string, unknown>;

export function nativeOllamaURL(baseURL: string, resource: "/api/chat" | "/api/ps"): string {
  return baseURL.replace(/\/+$/, "").replace(/\/v1$/, "") + resource;
}

export function suggestedSmallerOllamaLimit(requested: number): number {
  for (const step of [65_536, 32_768, 16_384, 8_192, 4_096]) {
    if (requested > step) return step;
  }
  return Math.max(1_024, Math.floor(requested / 2));
}

export class NativeOllamaMemoryError extends Error {
  readonly requestedNumCtx: number;
  readonly suggestedLimit: number;
  constructor(requestedNumCtx: number) {
    const suggested = suggestedSmallerOllamaLimit(requestedNumCtx);
    super(
      "Ollama could not load the model with a " +
      requestedNumCtx.toLocaleString("en-US") +
      "-token context window because there is not enough memory. Try a smaller limit such as " +
      suggested.toLocaleString("en-US") +
      " in Model limits.",
    );
    this.name = "NativeOllamaMemoryError";
    this.requestedNumCtx = requestedNumCtx;
    this.suggestedLimit = suggested;
  }
}

export function isOllamaMemoryErrorText(text: string): boolean {
  return /requires more system memory|out of memory|not enough memory|insufficient memory|failed to allocate/i.test(text);
}

function parseOllamaPsContext(data: unknown, modelId: string): number | undefined {
  const root = object(data);
  if (!root || !Array.isArray(root.models)) return undefined;
  for (const item of root.models) {
    const entry = object(item);
    if (!entry) continue;
    const name = typeof entry.name === "string" ? entry.name : undefined;
    const model = typeof entry.model === "string" ? entry.model : undefined;
    if (name !== modelId && model !== modelId) continue;
    const ctx = entry.context_length;
    if (typeof ctx === "number" && Number.isSafeInteger(ctx) && ctx >= 1_000 && ctx <= 2_000_000) return ctx;
  }
  return undefined;
}

export async function readOllamaResponseText(response: Response, maxBytes: number): Promise<string> {
  const reader = response.body?.getReader();
  if (!reader) return "";
  const decoder = new TextDecoder();
  let text = "";
  let size = 0;
  try {
    for (;;) {
      const part = await reader.read();
      if (part.done) return text + decoder.decode();
      size += part.value.byteLength;
      if (size > maxBytes) throw new Error("The model server returned too much data.");
      text += decoder.decode(part.value, { stream: true });
    }
  } finally {
    await reader.cancel().catch(() => undefined);
  }
}

export async function readOllamaContext(input: {
  baseURL: string;
  modelId: string;
  headers: Headers;
  signal: AbortSignal;
  transport: typeof fetch;
  loadIfNeeded: boolean;
}): Promise<number | undefined> {
  const read = async () => {
    const signal = AbortSignal.any([input.signal, AbortSignal.timeout(1_500)]);
    const response = await input.transport(nativeOllamaURL(input.baseURL, "/api/ps"),
      { method: "GET", headers: input.headers, signal, redirect: "error" });
    if (!response.ok) {
      await response.body?.cancel();
      return { available: false };
    }
    const data = JSON.parse(await readOllamaResponseText(response, 262_144));
    if (!Array.isArray(data?.models)) return { available: false };
    return { available: true, context: parseOllamaPsContext(data, input.modelId) };
  };
  try {
    const initial = await read();
    if (!initial.available || initial.context !== undefined || !input.loadIfNeeded) return initial.context;
    const headers = new Headers(input.headers);
    headers.set("content-type", "application/json");
    input.signal.throwIfAborted();
    // Model loading can take longer than a status read. It belongs to the
    // original cancellable request, including its deadline.
    const loaded = await input.transport(nativeOllamaURL(input.baseURL, "/api/chat"), {
      method: "POST", headers, signal: input.signal, redirect: "error",
      body: JSON.stringify({ model: input.modelId, messages: [], stream: false }),
    });
    if (!loaded.ok) {
      await loaded.body?.cancel();
      return undefined;
    }
    // Wait for the model to finish loading before checking the running list.
    await readOllamaResponseText(loaded, 16_384);
    return (await read()).context;
  } catch {
    input.signal.throwIfAborted();
    return undefined;
  }
}

function object(value: unknown): JsonObject | undefined {
  return value !== null && typeof value === "object" && !Array.isArray(value) ? value as JsonObject : undefined;
}

const compatibleDiagnosticCodes = new Set([
  "authentication_error", "invalid_request_error", "rate_limit_exceeded", "model_not_found",
  "internal_server_error", "server_error", "context_length_exceeded", "context_window_exceeded",
  "max_context_length_exceeded", "prompt_too_long", "input_too_long", "ContextWindowExceededError",
  "invalid_tool_schema", "tools_not_supported", "unsupported_tool_choice", "invalid_tool_choice",
  "invalid_prompt", "messages_rejected",
]);
const compatibleDiagnosticParameters = new Set(["tools", "tool_choice", "messages", "prompt"]);

/** Carry only the structured fields the compatible diagnostics use. Provider
 * messages can echo a private prompt or API key, even on a normal HTTP error. */
export function nativeOllamaFailureResponse(response: Response, raw: string | undefined): Response {
  const status = response.status >= 400 ? response.status : 502;
  const message = "The selected model server rejected the request.";
  const error: JsonObject = { message };
  if (raw) {
    try {
      const fields = object(object(JSON.parse(raw))?.error);
      for (const key of ["code", "type"]) {
        const value = fields?.[key];
        if (typeof value === "string" && (compatibleDiagnosticCodes.has(value) || value === String(status))) error[key] = value;
      }
      const parameter = fields?.param;
      if (typeof parameter === "string" && compatibleDiagnosticParameters.has(parameter)) error.param = parameter;
    } catch { /* A plain native error keeps the status and the fixed message. */ }
  }
  const headers = new Headers();
  const retryAfter = status === 429 ? response.headers.get("retry-after")?.trim() : undefined;
  if (retryAfter) {
    const timestamp = Date.parse(retryAfter);
    if (/^\d{1,5}$/.test(retryAfter) || (Number.isFinite(timestamp) && new Date(timestamp).toUTCString() === retryAfter)) {
      headers.set("retry-after", retryAfter);
    }
  }
  if (raw === "") return new Response(null, { status, headers });
  const prefix = raw?.slice(0, 256).trimStart();
  if (prefix !== undefined && !prefix.startsWith("{") && !prefix.startsWith("[")) {
    const isHTML = /^<(?:!doctype\s+html|html)(?:\s|>)/i.test(prefix);
    headers.set("content-type", isHTML ? "text/html" : "text/plain");
    return new Response(isHTML ? `<html>${message}</html>` : message, { status, headers });
  }
  return Response.json({ error }, { status, headers });
}

function textOf(content: unknown): { text: string; images: string[] } {
  if (typeof content === "string") return { text: content, images: [] };
  if (content === null || content === undefined) return { text: "", images: [] };
  if (!Array.isArray(content)) return { text: JSON.stringify(content), images: [] };
  const texts: string[] = [];
  const images: string[] = [];
  for (const part of content) {
    const item = object(part);
    if (!item) continue;
    if (typeof item.text === "string") texts.push(item.text);
    const image = object(item.image_url);
    const url = typeof item.image_url === "string" ? item.image_url : image && typeof image.url === "string" ? image.url : undefined;
    if (url) {
      const data = url.match(/^data:image\/(?:jpeg|png|webp|gif);base64,([A-Za-z0-9+/]+={0,2})$/);
      if (!data) throw new Error("Ollama image must be an inline supported image.");
      images.push(data[1]);
    }
  }
  return { text: texts.join(""), images };
}

function argumentsObject(value: unknown): unknown {
  if (typeof value !== "string") return value ?? {};
  try { return JSON.parse(value); } catch { return {}; }
}

/** OpenAI Chat Completions request -> Ollama /api/chat request with options.num_ctx. */
export function nativeOllamaChatRequest(serialized: string, numCtx: number): string {
  const input = JSON.parse(serialized) as JsonObject;
  const messages: JsonObject[] = [];
  const toolNames = new Map<string, string>();
  for (const value of Array.isArray(input.messages) ? input.messages : []) {
    const message = object(value);
    if (!message) continue;
    const { text, images } = textOf(message.content);
    const role = message.role === "developer" ? "system" : String(message.role);
    const out: JsonObject = { role, content: text };
    if (images.length) out.images = images;
    if (Array.isArray(message.tool_calls)) {
      out.tool_calls = message.tool_calls.map(call => {
        const original = object(call) ?? {};
        const fn = object(original.function) ?? {};
        if (typeof original.id === "string" && typeof fn.name === "string") toolNames.set(original.id, fn.name);
        return { function: { name: fn.name, arguments: argumentsObject(fn.arguments) } };
      });
    }
    if (role === "tool") {
      const name = toolNames.get(String(message.tool_call_id ?? ""));
      if (!name) throw new Error("Ollama tool result has no matching call.");
      out.tool_name = name;
    }
    if (role === "assistant" && typeof message.reasoning_content === "string") out.thinking = message.reasoning_content;
    messages.push(out);
  }
  const options: JsonObject = { num_ctx: numCtx };
  if (typeof input.max_tokens === "number") options.num_predict = input.max_tokens;
  if (typeof input.temperature === "number") options.temperature = input.temperature;
  if (typeof input.top_p === "number") options.top_p = input.top_p;
  if (input.stop !== undefined) options.stop = Array.isArray(input.stop) ? input.stop : [input.stop];
  const body: JsonObject = { model: input.model, messages, stream: input.stream === true, options };
  if (Array.isArray(input.tools) && input.tools.length && input.tool_choice !== "none") body.tools = input.tools;
  if (input.think !== undefined) body.think = input.think;
  if (body.think === undefined && typeof input.reasoning_effort === "string") body.think = input.reasoning_effort !== "none";
  if (input.reasoning_effort !== undefined) body.reasoning_effort = input.reasoning_effort;
  if (typeof input.max_tokens === "number") body.max_tokens = input.max_tokens;
  return JSON.stringify(body);
}

let toolCallCounter = 0;

function openAIMessage(message: JsonObject | undefined): JsonObject {
  const out: JsonObject = { role: "assistant", content: typeof message?.content === "string" ? message.content : "" };
  if (typeof message?.thinking === "string" && message.thinking) out.reasoning_content = message.thinking;
  if (Array.isArray(message?.tool_calls) && message.tool_calls.length) {
    out.tool_calls = message.tool_calls.map(call => {
      const fn = object(object(call)?.function) ?? {};
      toolCallCounter += 1;
      return { id: "call_ollama_" + toolCallCounter, type: "function",
        function: { name: String(fn.name ?? ""), arguments: typeof fn.arguments === "string" ? fn.arguments : JSON.stringify(fn.arguments ?? {}) } };
    });
  }
  return out;
}

function finishReason(chunk: JsonObject, message: JsonObject): string {
  if (Array.isArray(message.tool_calls) && message.tool_calls.length) return "tool_calls";
  return chunk.done_reason === "length" ? "length" : "stop";
}

function usage(chunk: JsonObject): JsonObject | undefined {
  const prompt = typeof chunk.prompt_eval_count === "number" ? chunk.prompt_eval_count : undefined;
  const completion = typeof chunk.eval_count === "number" ? chunk.eval_count : undefined;
  if (prompt === undefined && completion === undefined) return undefined;
  return { prompt_tokens: prompt ?? 0, completion_tokens: completion ?? 0, total_tokens: (prompt ?? 0) + (completion ?? 0) };
}

function base(chunk: JsonObject): JsonObject {
  return { id: "ollama", object: "chat.completion.chunk", created: 1, model: chunk.model ?? "" };
}

// One native frame can carry a whole tool call. The existing 256 KiB
// workspace text limit can expand sixfold when JSON escapes control scalars.
const MAX_OLLAMA_FRAME_CHARACTERS = 2_097_152;

/** Ollama NDJSON stream -> OpenAI SSE stream. */
function translateStream(body: ReadableStream<Uint8Array>, requestedNumCtx: number): ReadableStream<Uint8Array> {
  const decoder = new TextDecoder();
  const encoder = new TextEncoder();
  let pending = "";
  let complete = false;
  let sawToolCall = false;
  let nextToolIndex = 0;
  const emit = (controller: TransformStreamDefaultController<Uint8Array>, value: JsonObject | string) =>
    controller.enqueue(encoder.encode("data: " + (typeof value === "string" ? value : JSON.stringify(value)) + "\n\n"));
  const handle = (line: string, controller: TransformStreamDefaultController<Uint8Array>) => {
    if (!line.trim()) return;
    if (line.length > MAX_OLLAMA_FRAME_CHARACTERS) throw new Error("Native response line exceeds limit.");
    let parsed: unknown;
    try { parsed = JSON.parse(line); }
    catch { throw new Error("The model server returned an unreadable reply."); }
    const chunk = object(parsed);
    if (!chunk) throw new Error("The model server returned an unreadable reply.");
    if (complete) throw new Error("The model server sent data after its terminal reply.");
    if (typeof chunk.error === "string") {
      if (isOllamaMemoryErrorText(chunk.error)) throw new NativeOllamaMemoryError(requestedNumCtx);
      emit(controller, { error: { message: "The model server rejected the request." } });
      complete = true;
      return;
    }
    const message = object(chunk.message) ?? {};
    const delta: JsonObject = {};
    if (typeof message.content === "string" && message.content) delta.content = message.content;
    if (typeof message.thinking === "string" && message.thinking) delta.reasoning_content = message.thinking;
    if (Array.isArray(message.tool_calls) && message.tool_calls.length) {
      const calls = openAIMessage(message).tool_calls as JsonObject[];
      delta.tool_calls = calls.map(call => ({ index: nextToolIndex++, ...call }));
      sawToolCall = true;
    }
    if (Object.keys(delta).length) emit(controller, { ...base(chunk), choices: [{ index: 0, delta, finish_reason: null }] });
    if (chunk.done !== true) return;
    complete = true;
    const counts = usage(chunk);
    emit(controller, { ...base(chunk), choices: [{ index: 0, delta: {}, finish_reason: sawToolCall ? "tool_calls" : finishReason(chunk, message) }], ...(counts ? { usage: counts } : {}) });
    emit(controller, "[DONE]");
  };
  return body.pipeThrough(new TransformStream<Uint8Array, Uint8Array>({
    transform(bytes, controller) {
      pending += decoder.decode(bytes, { stream: true });
      let index: number;
      while ((index = pending.indexOf("\n")) >= 0) {
        handle(pending.slice(0, index), controller);
        pending = pending.slice(index + 1);
      }
      if (pending.length > MAX_OLLAMA_FRAME_CHARACTERS) throw new Error("Native response line exceeds limit.");
    },
    flush(controller) {
      pending += decoder.decode();
      if (pending.trim()) handle(pending, controller);
      if (!complete) throw new NativeProviderStreamDisconnectedError();
    },
  }));
}

/** Translate an Ollama /api/chat response into the OpenAI Chat Completions shape. */
export async function nativeOllamaChatResponse(response: Response, streaming: boolean, requestedNumCtx = 16_384): Promise<Response> {
  if (!response.ok || !response.body) return response;
  if (streaming) {
    return new Response(translateStream(response.body, requestedNumCtx), { status: 200, headers: { "content-type": "text/event-stream" } });
  }
  const text = await readOllamaResponseText(response, MAX_OLLAMA_FRAME_CHARACTERS);
  let parsed: unknown;
  try { parsed = JSON.parse(text); } catch { return Response.json({ error: { message: "The model server returned an unreadable reply." } }, { status: 502 }); }
  const chunk = object(parsed);
  if (!chunk) return Response.json({ error: { message: "The model server returned an unreadable reply." } }, { status: 502 });
  if (typeof chunk.error === "string" && isOllamaMemoryErrorText(chunk.error)) {
    throw new NativeOllamaMemoryError(requestedNumCtx);
  }
  if (typeof chunk.error === "string" || chunk.done !== true) {
    return Response.json({ error: { message: "The model server rejected the request." } }, { status: 502 });
  }
  const message = object(chunk.message) ?? {};
  const counts = usage(chunk);
  return Response.json({ id: "ollama", object: "chat.completion", created: 1, model: chunk.model ?? "",
    choices: [{ index: 0, message: openAIMessage(message), finish_reason: finishReason(chunk, message) }],
    ...(counts ? { usage: counts } : {}) });
}

/**
 * The size to ask Ollama for:
 * - chat or model limit (manual) wins first;
 * - otherwise, if Ollama's own value is known, max(ollamaOwn, 16,384) so a larger Ollama setting is never shrunk;
 * - otherwise, max(policy.capacityTokens, 16,384).
 */
export function nativeOllamaNumCtx(
  policy: { capacityTokens: number; capacityProvenance: string } | undefined,
  learnedOwnContext?: number,
): number {
  if (policy?.capacityProvenance === "manual") return policy.capacityTokens;
  const own = typeof learnedOwnContext === "number" && learnedOwnContext > 0 ? learnedOwnContext : 0;
  if (own > 0) {
    const advertised = policy?.capacityProvenance === "advertised" ? policy.capacityTokens : 0;
    return Math.max(own, advertised, 16_384);
  }
  if (!policy) return 16_384;
  return Math.max(policy.capacityTokens, 16_384);
}
