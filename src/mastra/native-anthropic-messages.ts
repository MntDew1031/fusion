/**
 * The bundled SDK speaks OpenAI Chat Completions. Translate a named
 * Anthropic-compatible route at the exact-endpoint fetch boundary, after
 * Fusion has prepared the prompt and applied its existing tool policy.
 */
type JsonObject = Record<string, unknown>;
type Message = { role: "user" | "assistant"; content: JsonObject[] };

const maximumEnvelope = 1_048_576;
const version = "2023-06-01";

function invalid(): never {
  throw new Error("The Anthropic-compatible endpoint returned or required an unsupported message.");
}

function object(value: unknown): JsonObject {
  if (value === null || typeof value !== "object" || Array.isArray(value)) invalid();
  return value as JsonObject;
}

function string(value: unknown): string {
  if (typeof value !== "string") invalid();
  return value;
}

function number(value: unknown): value is number {
  return Number.isSafeInteger(value) && (value as number) >= 0;
}

function parse(value: string): JsonObject {
  try { return object(JSON.parse(value)); } catch { invalid(); }
}

function blocks(value: unknown): JsonObject[] {
  if (value == null || value === "") return [];
  if (typeof value === "string") return [{ type: "text", text: value }];
  if (!Array.isArray(value)) invalid();
  return value.map(part => {
    const { type, text, image_url } = object(part);
    if (type === "text") return { type, text: string(text) };
    if (type !== "image_url") return invalid();
    // Permit the bounded, inline images from the native composer only.
    // A gateway must never be asked to retrieve a remote image by URL.
    const data = string(object(image_url).url).match(/^data:(image\/(?:jpeg|png|webp|gif));base64,([A-Za-z0-9+/]+={0,2})$/);
    if (!data || data[2].length % 4 !== 0) invalid();
    return { type: "image", source: { type: "base64", media_type: data[1], data: data[2] } };
  });
}

function toolInput(call: unknown): JsonObject {
  const { id, type, function: fn } = object(call);
  if (type !== "function") invalid();
  const declaration = object(fn);
  return { type: "tool_use", id: string(id), name: string(declaration.name), input: parse(string(declaration.arguments)) };
}

function toolPolicy(tools: unknown, choice: unknown): JsonObject {
  if (choice === "none" || tools == null) return {};
  if (!Array.isArray(tools)) invalid();
  if (!tools.length) return {};
  const declared = tools.map(value => {
    const { type, function: fn } = object(value);
    if (type !== "function") invalid();
    const { name, description, parameters } = object(fn);
    return { name: string(name), ...(description === undefined ? {} : { description: string(description) }),
      input_schema: object(parameters ?? { type: "object" }) };
  });
  const type = choice === "required" ? "any" : choice === "auto" || choice === undefined ? "auto" : "tool";
  const named = type === "tool" ? { name: string(object(object(choice).function).name) } : {};
  return { tools: declared, tool_choice: { type, ...named, disable_parallel_tool_use: true } };
}

export function nativeAnthropicMessagesRequest(serialized: string, limit?: number): string {
  const input = parse(serialized);
  if (!Array.isArray(input.messages)) invalid();
  const system: JsonObject[] = [];
  const messages: Message[] = [];
  function append(role: Message["role"], content: JsonObject[]) {
    if (!content.length) return;
    const previous = messages.at(-1);
    if (previous?.role === role) previous.content.push(...content);
    else messages.push({ role, content });
  }
  for (const value of input.messages) {
    const message = object(value);
    const content = blocks(message.content);
    switch (message.role) {
      case "system":
      case "developer":
        if (content.some(part => part.type !== "text")) invalid();
        system.push(...content);
        break;
      case "user":
        append("user", content);
        break;
      case "assistant":
        if (message.tool_calls !== undefined) {
          if (!Array.isArray(message.tool_calls)) invalid();
          content.push(...message.tool_calls.map(toolInput));
        }
        append("assistant", content);
        break;
      case "tool":
        append("user", [{ type: "tool_result", tool_use_id: string(message.tool_call_id), content }]);
        break;
      default: invalid();
    }
  }
  if (!messages.length) invalid();
  const maxTokens = input.max_tokens ?? limit;
  if (!number(maxTokens) || maxTokens < 1 || maxTokens > 65_536) invalid();
  const stops = typeof input.stop === "string" ? [input.stop] : input.stop;
  if (stops !== undefined && (!Array.isArray(stops) || stops.some(stop => typeof stop !== "string"))) invalid();
  return JSON.stringify({ model: string(input.model), messages,
    max_tokens: maxTokens,
    ...(system.length ? { system } : {}),
    ...(input.stream === true ? { stream: true } : {}),
    ...(typeof input.temperature === "number" ? { temperature: input.temperature } : {}),
    ...(typeof input.top_p === "number" ? { top_p: input.top_p } : {}),
    ...(stops === undefined ? {} : { stop_sequences: stops }),
    ...toolPolicy(input.tools, input.tool_choice),
  });
}

export function nativeAnthropicMessagesHeaders(source: HeadersInit | undefined, key: string | undefined): Headers {
  const headers = new Headers({
    "content-type": "application/json",
    accept: new Headers(source).get("accept") ?? "application/json",
    "anthropic-version": version,
  });
  if (key) headers.set("x-api-key", key);
  return headers;
}

function finish(value: unknown): string {
  switch (value) {
    case "end_turn":
    case "stop_sequence": return "stop";
    case "max_tokens": return "length";
    case "tool_use": return "tool_calls";
    case "refusal": return "content_filter";
    default: return invalid();
  }
}

function usage(value: JsonObject): JsonObject {
  const input = value.input_tokens;
  const output = value.output_tokens;
  const cached = value.cache_read_input_tokens;
  const cacheWritten = value.cache_creation_input_tokens;
  const prompt = number(input) ? input + (number(cached) ? cached : 0) + (number(cacheWritten) ? cacheWritten : 0) : undefined;
  if (prompt !== undefined && !number(prompt)) invalid();
  const total = prompt === undefined || !number(output) ? undefined : prompt + output;
  if (total !== undefined && !number(total)) invalid();
  return {
    ...(prompt === undefined ? {} : { prompt_tokens: prompt }),
    ...(number(output) ? { completion_tokens: output } : {}),
    ...(total === undefined ? {} : { total_tokens: total }),
    ...(number(cached) ? { prompt_tokens_details: { cached_tokens: cached } } : {}),
  };
}

function toolCall(value: JsonObject, args: string) {
  return { id: string(value.id), type: "function", function: { name: string(value.name), arguments: args } };
}

function messageResult(value: JsonObject) {
  if (value.type !== "message" || !Array.isArray(value.content)) invalid();
  const content: string[] = [];
  const reasoning: string[] = [];
  const tools: JsonObject[] = [];
  for (const raw of value.content) {
    const block = object(raw);
    switch (block.type) {
      case "text": content.push(string(block.text)); break;
      case "thinking": reasoning.push(string(block.thinking)); break;
      case "redacted_thinking": break;
      case "tool_use": tools.push(toolCall(block, JSON.stringify(object(block.input)))); break;
      default: invalid();
    }
  }
  return { id: "anthropic-message", object: "chat.completion",
    choices: [{ index: 0, finish_reason: finish(value.stop_reason),
      message: { role: "assistant", content: content.join(""),
        ...(reasoning.length ? { reasoning_content: reasoning.join("") } : {}),
        ...(tools.length ? { tool_calls: tools } : {}) } }],
    ...(value.usage === undefined ? {} : { usage: usage(object(value.usage)) }),
  };
}

function translateStream(body: NonNullable<Response["body"]>) {
  let pending = "";
  let started = false;
  let complete = false;
  let stopped: string | undefined;
  let counts: JsonObject = {};
  const indexes = new Map<number, number>();
  const frame = (delta: JsonObject, terminal: string | null = null) => "data: " + JSON.stringify({
    id: "anthropic-message", object: "chat.completion.chunk",
    choices: [{ index: 0, delta, finish_reason: terminal }],
    ...(terminal === null ? {} : { usage: usage(counts) }),
  }) + "\n\n";
  function event(value: JsonObject): string {
    if (value.type === "ping") return "";
    if (complete) invalid();
    if (value.type === "message_start") {
      if (started) invalid();
      const message = object(value.message);
      if (message.usage !== undefined) counts = object(message.usage);
      started = true;
      return frame({ role: "assistant" });
    }
    if (!started) invalid();
    switch (value.type) {
      case "content_block_start": {
        const block = object(value.content_block);
        switch (block.type) {
          case "text": return frame({ content: string(block.text) });
          case "thinking": return frame({ reasoning_content: string(block.thinking) });
          case "redacted_thinking": return "";
          case "tool_use": {
            if (!number(value.index) || indexes.has(value.index) || indexes.size >= 256) invalid();
            const slot = indexes.size;
            indexes.set(value.index, slot);
            const input = object(block.input);
            return frame({ tool_calls: [{ index: slot, ...toolCall(block, Object.keys(input).length ? JSON.stringify(input) : "") }] });
          }
          default: return invalid();
        }
      }
      case "content_block_delta": {
        const delta = object(value.delta);
        switch (delta.type) {
          case "text_delta": return frame({ content: string(delta.text) });
          case "thinking_delta": return frame({ reasoning_content: string(delta.thinking) });
          case "signature_delta": return "";
          case "input_json_delta": {
            if (!number(value.index)) invalid();
            const slot = indexes.get(value.index);
            if (slot === undefined) invalid();
            return frame({ tool_calls: [{ index: slot, function: { arguments: string(delta.partial_json) } }] });
          }
          default: return invalid();
        }
      }
      case "content_block_stop": return "";
      case "message_delta": {
        const delta = object(value.delta);
        if (delta.stop_reason != null) stopped = finish(delta.stop_reason);
        if (value.usage !== undefined) counts = { ...counts, ...object(value.usage) };
        return "";
      }
      case "message_stop":
        if (!stopped) invalid();
        complete = true;
        return frame({}, stopped) + "data: [DONE]\n\n";
      default: return invalid();
    }
  }
  return body.pipeThrough(new TextDecoderStream("utf-8", { fatal: true }))
    .pipeThrough(new TransformStream<string, string>({
      transform(chunk, controller) {
        pending += chunk;
        let separator: RegExpExecArray | null;
        while ((separator = /\r?\n\r?\n/.exec(pending))) {
          if (separator.index > maximumEnvelope) invalid();
          const lines = pending.slice(0, separator.index).split(/\r?\n/);
          pending = pending.slice(separator.index + separator[0].length);
          const payload = lines.filter(line => line.startsWith("data:")).map(line => line.slice(5)).join("\n");
          if (payload) {
            const output = event(parse(payload));
            if (output) controller.enqueue(output);
          }
        }
        if (pending.length > maximumEnvelope) invalid();
      },
      flush() {
        if (!complete || pending.trim()) invalid();
      },
    })).pipeThrough(new TextEncoderStream());
}

async function jsonEnvelope(body: ReadableStream<Uint8Array>) {
  const reader = body.getReader();
  const chunks: Uint8Array[] = [];
  let length = 0;
  try {
    for (;;) {
      const chunk = await reader.read();
      if (chunk.done) break;
      length += chunk.value.byteLength;
      if (length > maximumEnvelope) invalid();
      chunks.push(chunk.value);
    }
    return parse(new TextDecoder("utf-8", { fatal: true }).decode(Buffer.concat(chunks)));
  } finally {
    await reader.cancel().catch(() => undefined);
  }
}

export async function nativeAnthropicMessagesResponse(response: Response, streaming: boolean): Promise<Response> {
  if (!response.ok) {
    await response.body?.cancel().catch(() => undefined);
    // Upstream error text can contain an echoed key or prompt.
    return Response.json({ error: { message: "The Anthropic-compatible endpoint rejected the request." } },
      { status: response.status });
  }
  if (!response.body) invalid();
  const contentType = response.headers.get("content-type")?.split(";")[0].trim().toLowerCase();
  if (streaming && contentType === "text/event-stream") {
    return new Response(translateStream(response.body), { headers: { "content-type": "text/event-stream" } });
  }
  if (!streaming && contentType === "application/json") return Response.json(messageResult(await jsonEnvelope(response.body)));
  await response.body.cancel().catch(() => undefined);
  return invalid();
}
