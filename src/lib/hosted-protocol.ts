import { createUIMessageStreamResponse, JsonToSseTransformStream, type UIMessageChunk } from "ai";
import { NativeAuthError, nativeErrorResponse } from "./native-auth/errors";
import { webCodeWorkspaceEnabled } from "./web-code-workspace";
import { VAULT_SYNC_CAPABILITY, vaultSyncEnabled } from "./vault-sync-feature";
import { SHARE_CAPABILITY, shareEnabled } from "./share-feature";
import { CHAT_SYNC_CAPABILITY, chatSyncEnabled } from "./chat-sync-feature";

const protocol = 1;
const protocolHeader = "X-Fusion-Hosted-Protocol";
const versionPattern = /^(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$/;

export function hostedHandshake() {
  const version = process.env.FUSION_RELEASE_VERSION ?? "";
  return {
    serverVersion: version.length <= 80 && versionPattern.test(version) ? version : "development",
    protocolVersion: protocol,
    minClientProtocol: protocol,
    maxClientProtocol: protocol,
    capabilities: [
      "hosted-events",
      "typed-chat-events",
      ...(webCodeWorkspaceEnabled() ? ["hosted-checkpoints", "hosted-workspace-enabled"] : []),
      ...(vaultSyncEnabled() ? [VAULT_SYNC_CAPABILITY] : []),
      ...(shareEnabled() ? [SHARE_CAPABILITY] : []),
      ...(chatSyncEnabled() ? [CHAT_SYNC_CAPABILITY] : []),
    ],
  };
}

export function hostedProtocolRefusal(request: Request) {
  const requested = request.headers.get(protocolHeader);
  if (requested !== null && requested !== String(protocol)) {
    return nativeErrorResponse(new NativeAuthError("unsupported_protocol"));
  }
}

const fields = {
  ready: [],
  start: ["messageId", "messageMetadata"],
  finish: ["finishReason", "messageMetadata"],
  abort: ["reason"],
  "start-step": [],
  "finish-step": [],
  "message-metadata": ["messageMetadata"],
  error: ["errorText"],
  "text-start": ["id"],
  "text-delta": ["id", "delta"],
  "text-end": ["id"],
  "reasoning-start": ["id"],
  "reasoning-delta": ["id", "delta"],
  "reasoning-end": ["id"],
  "tool-input-start": ["toolCallId", "toolName", "providerExecuted", "dynamic", "title"],
  "tool-input-delta": ["toolCallId", "inputTextDelta"],
  "tool-input-available": ["toolCallId", "toolName", "input", "providerExecuted", "dynamic", "title"],
  "tool-input-error": ["toolCallId", "toolName", "input", "errorText", "providerExecuted", "dynamic", "title"],
  "tool-approval-request": ["toolCallId", "approvalId", "signature"],
  "tool-output-available": ["toolCallId", "output", "providerExecuted", "dynamic", "preliminary"],
  "tool-output-error": ["toolCallId", "errorText", "providerExecuted", "dynamic"],
  "tool-output-denied": ["toolCallId"],
  "source-url": ["sourceId", "url", "title"],
  "source-document": ["sourceId", "mediaType", "title", "filename"],
  file: ["url", "mediaType"],
} satisfies Record<"ready" | Exclude<UIMessageChunk["type"], `data-${string}`>, readonly string[]>;

function pick(source: object, keys: readonly string[]) {
  const properties = source as Record<string, unknown>;
  return Object.fromEntries(keys.filter((key) => Object.hasOwn(source, key)).map((key) => [key, properties[key]]));
}

function hostedEvent(event: { type: string }) {
  const { type } = event;
  if (Object.hasOwn(fields, type)) {
    const payload = pick(event, fields[type as keyof typeof fields]);
    if (type === "message-metadata") payload.messageMetadata ??= null;
    if (type === "tool-input-available" || type === "tool-input-error") payload.input ??= null;
    if (type === "tool-output-available") payload.output ??= null;
    return { type, payload };
  }
  if (/^data-[A-Za-z0-9._-]{1,115}$/.test(type)) {
    const payload = pick(event, ["id", "data", "transient"]);
    payload.data ??= null;
    return { type: "data", payload: { partType: type, ...payload } };
  }
  return { type: "unsupported", payload: { originalType: /^[A-Za-z0-9._-]{1,120}$/.test(type) ? type : "unknown" } };
}

export function hostedEventResponse(stream: ReadableStream<{ type: string }>) {
  const streamId = crypto.randomUUID();
  const reader = stream.getReader();
  const encoder = new TextEncoder();
  let seq = 0;
  let cancelled = false;
  let terminal = false;
  function frame(event: { type: string }) {
    const next = seq + 1;
    const value = encoder.encode(`data: ${JSON.stringify({ protocol, ...hostedEvent(event), id: `${streamId}:${next}`, seq: next })}\n\n`);
    seq = next;
    return value;
  }

  return new Response(new ReadableStream({
    async pull(controller) {
      try {
        const { value, done } = await reader.read();
        if (cancelled) return;
        if (done) {
          if (!terminal) controller.enqueue(frame({ type: "finish" }));
          controller.close();
        } else {
          terminal ||= value.type === "finish" || value.type === "abort" || value.type === "error";
          controller.enqueue(frame(value));
        }
      } catch {
        if (cancelled) return;
        const failure = { type: "error", errorText: "The hosted event stream stopped unexpectedly." };
        controller.enqueue(frame(failure));
        controller.close();
        await reader.cancel().catch(() => undefined);
      }
    },
    cancel(reason) {
      cancelled = true;
      return reader.cancel(reason);
    },
  }), { headers: {
    "Content-Type": "text/event-stream",
    "Cache-Control": "no-store",
    "X-Accel-Buffering": "no",
    [protocolHeader]: String(protocol),
    Vary: protocolHeader,
  } });
}

export function hostedChatResponse(request: Request, options: Parameters<typeof createUIMessageStreamResponse>[0]) {
  if (request.headers.get(protocolHeader) !== String(protocol)) return createUIMessageStreamResponse(options);
  if (!options.consumeSseStream) return hostedEventResponse(options.stream);

  const [client, detached] = options.stream.tee();
  // Keep the existing history consumer on the same UI SDK frames in both modes.
  void options.consumeSseStream({ stream: detached.pipeThrough(new JsonToSseTransformStream()) });
  return hostedEventResponse(client);
}
