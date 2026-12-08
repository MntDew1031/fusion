import { recordProductionTelemetry } from "./production-telemetry-client";
import { uiMessageEventIsDisplayable } from "./chat-stream-revision";

export type ChatRenderMetricOutcome = "active" | "painted" | "failed" | "cancelled";

export interface ChatRenderMetric {
  readonly id: string;
  readonly threadId: string;
  readonly submittedAt: number;
  readonly acknowledgedAt: number | null;
  readonly responseHeadersAt: number | null;
  readonly firstByteAt: number | null;
  readonly displayableCommitAt: number | null;
  readonly nextPaintAt: number | null;
  readonly outcome: ChatRenderMetricOutcome;
}

export interface ChatStreamPaintMetric {
  readonly id: number;
  readonly threadId: string;
  readonly eventAt: number;
  readonly displayableCommitAt: number;
  readonly nextPaintAt: number;
  readonly valueMs: number;
}

type MutableChatRenderMetric = {
  -readonly [Key in keyof ChatRenderMetric]: ChatRenderMetric[Key];
};

const activeMetrics = new Map<string, MutableChatRenderMetric>();
const completedMetrics: ChatRenderMetric[] = [];
type MutableChatStreamPaintMetric = Omit<ChatStreamPaintMetric, "displayableCommitAt" | "nextPaintAt" | "valueMs"> & {
  displayableCommitAt: number | null;
};
const pendingStreamPaintMetrics = new Map<string, MutableChatStreamPaintMetric[]>();
const completedStreamPaintMetrics: ChatStreamPaintMetric[] = [];
let streamEventId = 0;

function now() {
  return typeof performance === "undefined" ? Date.now() : performance.now();
}

function mark(name: string, id: string) {
  if (typeof performance === "undefined" || typeof performance.mark !== "function") return;
  try {
    performance.mark(`fusion:chat:${name}`, { detail: { id } });
  } catch {
    // Safari versions without User Timing detail support should still get the
    // milestone without ever interrupting a chat request.
    performance.mark(`fusion:chat:${name}`);
  }
}

function publish(metric: ChatRenderMetric) {
  completedMetrics.push({ ...metric });
  if (completedMetrics.length > 40) completedMetrics.splice(0, completedMetrics.length - 40);
  if (typeof window !== "undefined") {
    window.dispatchEvent(new CustomEvent<ChatRenderMetric>("fusion:chat-render-metric", { detail: { ...metric } }));
    const outcome = metric.outcome === "painted"
      ? "success" as const
      : metric.outcome === "failed"
        ? "failure" as const
        : "cancelled" as const;
    const milestones = [
      ["chat-input-ack", metric.acknowledgedAt],
      ["chat-first-byte", metric.firstByteAt],
      ["chat-input-to-paint", metric.nextPaintAt],
    ] as const;
    for (const [name, timestamp] of milestones) {
      if (timestamp === null) continue;
      recordProductionTelemetry({
        metric: name,
        surface: "chat",
        valueMs: Math.max(0, timestamp - metric.submittedAt),
        outcome,
      });
    }
  }
}

function publishStreamPaint(metric: ChatStreamPaintMetric) {
  completedStreamPaintMetrics.push({ ...metric });
  if (completedStreamPaintMetrics.length > 200) {
    completedStreamPaintMetrics.splice(0, completedStreamPaintMetrics.length - 200);
  }
  if (typeof window !== "undefined") {
    window.dispatchEvent(new CustomEvent<ChatStreamPaintMetric>("fusion:chat-stream-paint", { detail: { ...metric } }));
  }
}

export function markChatStreamEvent(threadId: string) {
  const pending = pendingStreamPaintMetrics.get(threadId) ?? [];
  pending.push({
    id: streamEventId += 1,
    threadId,
    eventAt: now(),
    displayableCommitAt: null,
  });
  if (pending.length > 80) pending.splice(0, pending.length - 80);
  pendingStreamPaintMetrics.set(threadId, pending);
}

export function markChatStreamDisplayableCommit(threadId: string) {
  const pending = pendingStreamPaintMetrics.get(threadId);
  if (!pending?.some((metric) => metric.displayableCommitAt === null)) return false;
  const committedAt = now();
  for (const metric of pending) {
    if (metric.displayableCommitAt === null) metric.displayableCommitAt = committedAt;
  }
  return true;
}

export function markChatStreamNextPaint(threadId: string) {
  const pending = pendingStreamPaintMetrics.get(threadId);
  if (!pending) return;
  const paintedAt = now();
  const awaitingNextCommit: MutableChatStreamPaintMetric[] = [];
  for (const metric of pending) {
    if (metric.displayableCommitAt === null) {
      awaitingNextCommit.push(metric);
      continue;
    }
    publishStreamPaint({
      id: metric.id,
      threadId: metric.threadId,
      eventAt: metric.eventAt,
      displayableCommitAt: metric.displayableCommitAt,
      nextPaintAt: paintedAt,
      valueMs: Math.max(0, paintedAt - metric.eventAt),
    });
  }
  if (awaitingNextCommit.length > 0) pendingStreamPaintMetrics.set(threadId, awaitingNextCommit);
  else pendingStreamPaintMetrics.delete(threadId);
}

export function beginChatRenderMetric(threadId: string) {
  const previous = activeMetrics.get(threadId);
  if (previous) {
    previous.outcome = "cancelled";
    publish(previous);
  }
  pendingStreamPaintMetrics.delete(threadId);
  const metric: MutableChatRenderMetric = {
    id: typeof crypto !== "undefined" && typeof crypto.randomUUID === "function"
      ? crypto.randomUUID()
      : `chat-${Date.now()}-${Math.random().toString(16).slice(2)}`,
    threadId,
    submittedAt: now(),
    acknowledgedAt: null,
    responseHeadersAt: null,
    firstByteAt: null,
    displayableCommitAt: null,
    nextPaintAt: null,
    outcome: "active",
  };
  activeMetrics.set(threadId, metric);
  mark("submit", metric.id);
  return metric.id;
}

export function markChatInputAcknowledged(threadId: string) {
  const metric = activeMetrics.get(threadId);
  if (!metric || metric.acknowledgedAt !== null) return;
  metric.acknowledgedAt = now();
  mark("acknowledged", metric.id);
}

export function markChatResponseHeaders(threadId: string) {
  const metric = activeMetrics.get(threadId);
  if (!metric || metric.responseHeadersAt !== null) return;
  metric.responseHeadersAt = now();
  mark("response-headers", metric.id);
}

export function markChatFirstByte(threadId: string) {
  const metric = activeMetrics.get(threadId);
  if (!metric || metric.firstByteAt !== null) return;
  metric.firstByteAt = now();
  mark("first-byte", metric.id);
}

export function instrumentChatResponse(response: Response, threadId: string) {
  markChatResponseHeaders(threadId);
  if (!response.body || typeof TransformStream === "undefined") return response;
  let firstChunk = true;
  const decoder = new TextDecoder();
  let eventBuffer = "";
  const recordDisplayableEvents = (text: string) => {
    eventBuffer += text;
    let boundary = eventBuffer.indexOf("\n\n");
    while (boundary >= 0) {
      const block = eventBuffer.slice(0, boundary);
      eventBuffer = eventBuffer.slice(boundary + 2);
      const payload = block
        .split("\n")
        .filter((line) => line.startsWith("data:"))
        .map((line) => line.slice(5).trimStart())
        .join("\n");
      if (payload && payload !== "[DONE]") {
        try {
          if (uiMessageEventIsDisplayable(JSON.parse(payload))) markChatStreamEvent(threadId);
        } catch {
          // Metrics never interrupt or alter a provider stream.
        }
      }
      boundary = eventBuffer.indexOf("\n\n");
    }
    if (eventBuffer.length > 65_536) eventBuffer = "";
  };
  const body = response.body.pipeThrough(new TransformStream<Uint8Array, Uint8Array>({
    transform(chunk, controller) {
      if (firstChunk && chunk.byteLength > 0) {
        firstChunk = false;
        markChatFirstByte(threadId);
      }
      if (chunk.byteLength > 0) recordDisplayableEvents(decoder.decode(chunk, { stream: true }));
      controller.enqueue(chunk);
    },
    flush() {
      recordDisplayableEvents(decoder.decode());
    },
  }));
  return new Response(body, {
    headers: response.headers,
    status: response.status,
    statusText: response.statusText,
  });
}

export function markChatDisplayableCommit(threadId: string) {
  const metric = activeMetrics.get(threadId);
  if (!metric || metric.displayableCommitAt !== null) return false;
  metric.displayableCommitAt = now();
  mark("displayable-commit", metric.id);
  return true;
}

export function markChatNextPaint(threadId: string) {
  const metric = activeMetrics.get(threadId);
  if (!metric || metric.nextPaintAt !== null) return;
  metric.nextPaintAt = now();
  metric.outcome = "painted";
  activeMetrics.delete(threadId);
  mark("next-paint", metric.id);
  publish(metric);
}

export function failChatRenderMetric(threadId: string) {
  const metric = activeMetrics.get(threadId);
  if (!metric) return;
  metric.outcome = "failed";
  activeMetrics.delete(threadId);
  pendingStreamPaintMetrics.delete(threadId);
  mark("failed", metric.id);
  publish(metric);
}

export function activeChatRenderMetric(threadId: string): ChatRenderMetric | null {
  const metric = activeMetrics.get(threadId);
  return metric ? { ...metric } : null;
}

export function recentChatRenderMetrics(): readonly ChatRenderMetric[] {
  return completedMetrics.map((metric) => ({ ...metric }));
}

export function recentChatStreamPaintMetrics(): readonly ChatStreamPaintMetric[] {
  return completedStreamPaintMetrics.map((metric) => ({ ...metric }));
}

export function resetChatRenderMetricsForTest() {
  activeMetrics.clear();
  completedMetrics.splice(0, completedMetrics.length);
  pendingStreamPaintMetrics.clear();
  completedStreamPaintMetrics.splice(0, completedStreamPaintMetrics.length);
  streamEventId = 0;
}
