import type { UIMessage } from "ai";
import type { ReviewDiff } from "@/lib/review-patch";

export type ChatMessageStatus = "streaming" | "complete" | "cancelled" | "error";

export interface ChatTokenMetrics {
  readonly inputTokens?: number;
  readonly outputTokens?: number;
  readonly totalTokens?: number;
}

/** Safe, bounded presentation metadata persisted with an AI SDK message. */
export interface ChatMessageMetadata {
  readonly createdAt?: string;
  readonly startedAt?: string;
  readonly completedAt?: string;
  readonly modelId?: string;
  readonly providerKind?: string;
  readonly status?: ChatMessageStatus;
  readonly finishReason?: string;
  readonly executionId?: string;
  readonly recoveredApprovalCount?: number;
  readonly tokenMetrics?: ChatTokenMetrics;
}

export type ChatMessage = UIMessage<ChatMessageMetadata>;
export type FileDiff = ReviewDiff;

interface ChatUsageLike {
  readonly inputTokens?: unknown;
  readonly outputTokens?: unknown;
  readonly totalTokens?: unknown;
}

export interface ChatStreamMetadataPart {
  readonly type: string;
  readonly finishReason?: unknown;
}

export interface ChatStreamMetadataContext {
  readonly startedAt: string;
  readonly modelId?: string;
  readonly providerKind?: string;
  readonly executionId?: string;
  readonly tokenMetrics?: ChatTokenMetrics;
  readonly now?: () => Date;
}

export interface PersistedChatMessageRecord {
  readonly id: string;
  readonly createdAt?: Date | string | number;
  readonly content?: { readonly metadata?: unknown };
}

const MESSAGE_STATUSES = new Set<ChatMessageStatus>(["streaming", "complete", "cancelled", "error"]);

function boundedString(value: unknown, maxLength: number) {
  if (typeof value !== "string") return undefined;
  const normalized = value.trim();
  return normalized && normalized.length <= maxLength ? normalized : undefined;
}

function isoTimestamp(value: unknown) {
  if (value instanceof Date && Number.isFinite(value.getTime())) return value.toISOString();
  if (typeof value === "number" && Number.isFinite(value)) {
    const date = new Date(value);
    return Number.isFinite(date.getTime()) ? date.toISOString() : undefined;
  }
  const normalized = boundedString(value, 64);
  if (!normalized) return undefined;
  const date = new Date(normalized);
  return Number.isFinite(date.getTime()) ? date.toISOString() : undefined;
}

export function persistedChatTimestamp(value: unknown) {
  // Older LibSQL envelope updates JSON-encoded a Date into a quoted ISO string.
  const quotedIso = typeof value === "string"
    ? /^"(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z)"$/.exec(value)?.[1]
    : undefined;
  return isoTimestamp(quotedIso ?? value);
}

function tokenCount(value: unknown) {
  if (typeof value !== "number" || !Number.isFinite(value) || value < 0) return undefined;
  return Math.min(1_000_000_000, Math.floor(value));
}

function normalizedTokenMetrics(value: unknown): ChatTokenMetrics | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const candidate = value as ChatUsageLike;
  const metrics: ChatTokenMetrics = {
    inputTokens: tokenCount(candidate.inputTokens),
    outputTokens: tokenCount(candidate.outputTokens),
    totalTokens: tokenCount(candidate.totalTokens),
  };
  return Object.values(metrics).some((entry) => entry !== undefined) ? metrics : undefined;
}

/** Prevents arbitrary provider data from entering React or the next model request. */
export function normalizeChatMessageMetadata(value: unknown): ChatMessageMetadata | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const candidate = value as Record<string, unknown>;
  const rawStatus = boundedString(candidate.status, 24);
  const startedAt = isoTimestamp(candidate.startedAt);
  const metadata: ChatMessageMetadata = {
    createdAt: isoTimestamp(candidate.createdAt),
    ...(startedAt ? { startedAt } : {}),
    completedAt: isoTimestamp(candidate.completedAt),
    modelId: boundedString(candidate.modelId, 200),
    providerKind: boundedString(candidate.providerKind, 80),
    status: rawStatus && MESSAGE_STATUSES.has(rawStatus as ChatMessageStatus)
      ? rawStatus as ChatMessageStatus
      : undefined,
    finishReason: boundedString(candidate.finishReason, 80),
    executionId: boundedString(candidate.executionId, 160),
    recoveredApprovalCount: tokenCount(candidate.recoveredApprovalCount),
    tokenMetrics: normalizedTokenMetrics(candidate.tokenMetrics),
  };
  return Object.values(metadata).some((entry) => entry !== undefined) ? metadata : undefined;
}

export function chatMessageMetadataForStreamPart(
  part: ChatStreamMetadataPart,
  context: ChatStreamMetadataContext,
): ChatMessageMetadata | undefined {
  const common = {
    createdAt: context.startedAt,
    modelId: context.modelId,
    providerKind: context.providerKind,
    executionId: context.executionId,
  } satisfies ChatMessageMetadata;

  if (part.type === "start") return normalizeChatMessageMetadata({ ...common, status: "streaming" });
  if (part.type === "finish") {
    return normalizeChatMessageMetadata({
      ...common,
      completedAt: (context.now ?? (() => new Date()))().toISOString(),
      status: "complete",
      finishReason: part.finishReason,
      tokenMetrics: context.tokenMetrics,
    });
  }
  if (part.type === "abort" || part.type === "error") {
    return normalizeChatMessageMetadata({
      ...common,
      completedAt: (context.now ?? (() => new Date()))().toISOString(),
      status: part.type === "abort" ? "cancelled" : "error",
    });
  }
  return undefined;
}

/** Reattaches safe UI metadata to recalled Mastra messages and legacy records. */
export function hydratePersistedChatMessages(
  messages: readonly UIMessage[],
  records: readonly PersistedChatMessageRecord[],
): ChatMessage[] {
  const recordById = new Map(records.map((record) => [record.id, record]));
  return messages.map((message) => {
    const record = recordById.get(message.id);
    const recordMetadata = normalizeChatMessageMetadata(record?.content?.metadata);
    const messageMetadata = normalizeChatMessageMetadata(message.metadata);
    const priorCreatedAt = recordMetadata?.createdAt ?? messageMetadata?.createdAt;
    const createdAt = persistedChatTimestamp(record?.createdAt) ?? priorCreatedAt;
    const startedAt = messageMetadata?.startedAt ?? recordMetadata?.startedAt
      ?? (message.role === "assistant" && priorCreatedAt !== createdAt ? priorCreatedAt : undefined);
    const metadata = normalizeChatMessageMetadata({
      ...recordMetadata,
      ...messageMetadata,
      createdAt,
      startedAt,
      status: messageMetadata?.status ?? recordMetadata?.status ?? (record ? "complete" : undefined),
    });
    return metadata ? { ...message, metadata } : { ...message, metadata: undefined };
  });
}

export interface ChatMessageMetadataLabels {
  readonly timestamp?: string;
  readonly model?: string;
  readonly tokens?: string;
  readonly status?: string;
}

export function chatMessageMetadataLabels(metadata: ChatMessageMetadata | undefined): ChatMessageMetadataLabels {
  const timestamp = metadata?.createdAt ? `${metadata.createdAt.slice(11, 16)} UTC` : undefined;
  const totalTokens = metadata?.tokenMetrics?.totalTokens;
  return {
    timestamp,
    model: metadata?.modelId,
    tokens: totalTokens === undefined ? undefined : `${totalTokens.toLocaleString("en-US")} tokens`,
    status: metadata?.status === "cancelled"
      ? "Cancelled"
      : metadata?.status === "error"
        ? "Failed"
        : undefined,
  };
}

export type ToolExecutionPhase =
  | "queued"
  | "running"
  | "reconnecting"
  | "approval"
  | "complete"
  | "stopped"
  | "timeout"
  | "failed"
  | "denied";

export interface ToolExecutionState {
  readonly phase: ToolExecutionPhase;
  readonly label: string;
  readonly active: boolean;
  readonly tone: "neutral" | "accent" | "success" | "warning" | "danger";
}

export function toolExecutionState(state: string): ToolExecutionState {
  if (state === "input-streaming") return { phase: "running", label: "Receiving input", active: true, tone: "accent" };
  if (state === "input-available") return { phase: "running", label: "Running", active: true, tone: "accent" };
  if (state === "approval-requested") return { phase: "approval", label: "Approval needed", active: false, tone: "warning" };
  if (state === "approval-responded") return { phase: "running", label: "Resuming", active: true, tone: "accent" };
  if (state === "output-available") return { phase: "complete", label: "Completed", active: false, tone: "success" };
  if (state === "output-error") return { phase: "failed", label: "Failed", active: false, tone: "danger" };
  if (state === "output-denied") return { phase: "denied", label: "Rejected", active: false, tone: "neutral" };
  return { phase: "queued", label: state.replaceAll("-", " ") || "Queued", active: false, tone: "neutral" };
}

function primitivePreview(value: unknown) {
  if (typeof value === "string") return value;
  if (typeof value === "number" || typeof value === "boolean") return String(value);
  if (value === null) return "null";
  return null;
}

export function toolArgumentPreview(input: unknown, maxLength = 116) {
  const direct = primitivePreview(input);
  let preview = direct ?? "";
  if (!direct && input && typeof input === "object") {
    preview = Object.entries(input as Record<string, unknown>)
      .slice(0, 3)
      .map(([key, value]) => {
        const primitive = primitivePreview(value);
        return `${key}: ${primitive ?? (Array.isArray(value) ? `${value.length} items` : "…")}`;
      })
      .join(" · ");
  }
  const compact = preview.replace(/\s+/g, " ").trim();
  return compact.length > maxLength ? `${compact.slice(0, Math.max(1, maxLength - 1))}…` : compact;
}
