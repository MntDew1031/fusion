import { createHmac, hkdfSync, randomBytes, randomUUID, timingSafeEqual } from "node:crypto";
import { NativeDiagnosticError, nativeFailureDiagnostic, type NativeFailureCode, type NativeProviderFailureDetails, type NativeInvalidToolCallDiagnostic } from "./diagnostics";
import { nativeWorkspaceSchema, nativeWorkspaceIDSchema, parseNativeWorkspaceInput, nativeWorkspaceResultSchema, NATIVE_WORKSPACE_TOOL_NAMES, NATIVE_WORKSPACE_APPROVAL_TOOL_NAMES, NATIVE_WORKSPACE_MAX_CALLS, NATIVE_WORKSPACE_TEXT_BYTES, NATIVE_WORKSPACE_FRAGMENT_BYTES, NATIVE_WORKSPACE_RESULT_BYTES, NATIVE_WORKSPACE_READ_CONTEXT_BYTES, NATIVE_WORKSPACE_RESULTS_PER_TURN_BYTES, nativeWorkspaceReadContextBytes, validateNativeWorkspaceResult, type NativeWorkspaceExecute, type NativeWorkspaceCall, type NativeWorkspaceResult } from "../../../src/mastra/tools/native-workspace-tool-schema";
import { nativeMemorySchema, nativeMemoryResultSchema, validateNativeMemoryCall, NativeMemoryResultBudget, NATIVE_MEMORY_MAX_CALLS, NATIVE_MEMORY_TOOL_NAMES, type NativeMemory, type NativeMemoryExecute, type NativeMemoryCall, type NativeMemoryResult } from "../../../src/mastra/tools/native-memory-tool-schema";
import { nativeBrowserSchema, nativeBrowserIDSchema, nativeBrowserCallSchema, nativeBrowserResultSchema, BrowserResultBudget, NATIVE_BROWSER_TOOL_NAMES, NATIVE_BROWSER_MAX_CALLS, NATIVE_BROWSER_RESULT_BYTES, NATIVE_BROWSER_RESULTS_PER_TURN_BYTES, validateNativeBrowserCall, type NativeBrowser, type NativeBrowserCall, type NativeBrowserExecute, type NativeBrowserResult } from "../../../src/mastra/tools/native-browser-tool-schema";
import { validateNativeModelBaseUrl } from "../../../src/mastra/native-model-endpoint";
import { isNativeModelConnectionID, nativeNamedModelAdapterSchema, nativeOllamaContextSchema, nativeNamedModelIdentityMatches,
  nativeProviderKindSchema } from "../../../src/mastra/native-provider-config";
import type { NativeModelRouteDiagnostic } from "../../../src/mastra/native-away-transport";
export { validatePrivateModelBaseUrl } from "../../../src/mastra/native-model-endpoint";
import {
  EXPECTED_ACCOUNTING_POLICY,
  EXPECTED_POLICY_VERSION,
  MAX_LEGACY_OUTPUT_RESERVE_TOKENS,
  MAX_OUTPUT_RESERVE_TOKENS,
  snapshotAndValidatePolicy,
} from "../../../src/mastra/native-context-budget";
import { z } from "zod";
import { validateChatAttachments } from "../../../src/lib/chat-attachments";
import { NATIVE_TURN_OUTPUT_BUDGET } from "../../../src/mastra/native-turn-output-budget";
import { nativeFileAssistanceSchema, nativeFileProposalSchema, NATIVE_FILE_TEXT_BYTES, NATIVE_FILE_TOOL_NAME, type NativeFileProposal } from "../../../src/mastra/tools/native-file-proposal-schema";
import { MEMORY_GALAXY_LIMITS, parseMemoryGalaxyJSON } from "./memory-galaxy";
import { nativeExtensionsSchema, validateNativeExtensionCall, isNativeSkillCall, NATIVE_EXTENSION_MAX_CALLS, NATIVE_EXTENSION_RESULT_BYTES, NATIVE_SKILL_MAX_LOADS, NATIVE_SKILL_RESULT_BYTES, type NativeExtensions, type NativeExtensionCall, type NativeExtensionResult, type NativeExtensionExecute } from "./native-extensions";
export { nativeFileAssistanceSchema };

export const NATIVE_RUNTIME_PROTOCOL = "fusion.native-runtime" as const;
export const NATIVE_RUNTIME_VERSION = 3 as const;
export const NATIVE_RUNTIME_SECRET_ENV = "FUSION_NATIVE_RUNTIME_BOOTSTRAP_SECRET" as const;

const AUTH_ALGORITHM = "HMAC-SHA256" as const;
const AUTH_LABEL = `${NATIVE_RUNTIME_PROTOCOL}|${NATIVE_RUNTIME_VERSION}|client-auth`;
const SESSION_LABEL = `${NATIVE_RUNTIME_PROTOCOL}|${NATIVE_RUNTIME_VERSION}|session-key`;
const SESSION_ID_LABEL = `${NATIVE_RUNTIME_PROTOCOL}|${NATIVE_RUNTIME_VERSION}|session-id`;
const MAXIMUM_CRITICAL_STATE_RECEIPTS = 512;
const MAXIMUM_CRITICAL_STATE_INVOCATIONS = NATIVE_WORKSPACE_MAX_CALLS + NATIVE_BROWSER_MAX_CALLS + 1;

export const RUNTIME_LIMITS = Object.freeze({
  turnOutputBudget: NATIVE_TURN_OUTPUT_BUDGET,
  maxFrameBytes: 4_194_304,
  maxResponseFrameBytes: 4_194_304,
  maxGeneralRequestFrameBytes: 65_536,
  maxGeneralResponseFrameBytes: 262_144,
  maxPromptCharacters: 32_768,
  maxContextPromptCharacters: 524_288,
  // Match NativeRuntimeProtocolV3; byte/frame and provider token limits remain independent.
  maxHistoryMessages: 60,
  criticalStateWitness: Object.freeze({ version: 1 }),
  maxConversationCharacters: 65_536,
  maxContextConversationCharacters: 524_288,
  maxOutputCharacters: 65_536,
  defaultMaxOutputTokens: 2_048,
  maximumMaxOutputTokens: MAX_OUTPUT_RESERVE_TOKENS,
  defaultTimeoutMs: 60_000,
  maximumTimeoutMs: 120_000,
  maximumWorkspaceTimeoutMs: 600_000,
  maximumApprovalWaitMs: 600_000,
  // Must equal NativeRuntimeProtocolV3.maximumExecutionWaitMilliseconds.
  maximumExecutionWaitMs: 605_000,
  maximumTokenCount: 1_000_000_000,
  maximumFinishReasonBytes: 80,
  contextPolicy: Object.freeze({
    version: EXPECTED_POLICY_VERSION,
    accountingPolicy: EXPECTED_ACCOUNTING_POLICY,
  }),
});

const requestIdSchema = z.string().regex(/^[A-Za-z0-9_-]{1,64}$/);
const fixedSecretSchema = z.string().regex(/^[A-Za-z0-9_-]{43}$/);
const encodedRequestPayloadSchema = z.string().regex(/^[A-Za-z0-9_-]{2,4194304}$/);
const encodedResponsePayloadSchema = z.string().regex(/^[A-Za-z0-9_-]{2,4194304}$/);

const localProviderSchema = z.object({
  kind: nativeProviderKindSchema,
  providerId: z.string().trim().min(1).max(80).regex(/^[A-Za-z0-9._-]+$/),
  modelId: z.string().trim().min(1).max(200),
  baseUrl: z.string().trim().min(1).max(500),
  apiKey: z.string().max(1_000).optional(),
  namedAdapter: nativeNamedModelAdapterSchema.optional(),
  ollamaGeneralDefaultTokens: z.number().int().min(1_000).max(2_000_000).optional(),
  ollamaPreviousContext: nativeOllamaContextSchema.optional(),
  networkRoute: z.discriminatedUnion("path", [
    z.object({
      path: z.literal("home"),
      gatewayMAC: z.string().regex(/^(?:[0-9a-f]{2}:){5}[0-9a-f]{2}$/),
      fallbackBaseURL: z.string().min(1).max(500).optional(),
    }).strict(),
    z.object({ path: z.literal("tailscale") }).strict(),
  ]).optional(),
}).strict().refine(nativeNamedModelIdentityMatches)
  .refine(provider => provider.kind === "ollama" || (provider.ollamaGeneralDefaultTokens === undefined && provider.ollamaPreviousContext === undefined))
  .refine(provider => provider.kind !== "anthropic" || provider.namedAdapter === "anthropic-compatible" || Boolean(provider.apiKey?.trim()),
    { path: ["apiKey"], message: "Anthropic requires an API key." })
  .refine(provider => !isNativeModelConnectionID(provider.providerId) || provider.networkRoute?.path !== "home" ||
    provider.networkRoute.fallbackBaseURL === undefined,
    { path: ["networkRoute"], message: "A named connection must use one exact endpoint." });

const historyMessageSchema = z.object({
  role: z.enum(["user", "assistant"]),
  content: z.string().min(1).max(RUNTIME_LIMITS.maxContextPromptCharacters),
}).strict();

function usesGenerationIdleTimeout(request: { contextPolicy?: unknown; inferenceProfile?: unknown; fileAssistance?: unknown }) {
  return request.contextPolicy !== undefined && request.inferenceProfile === undefined && request.fileAssistance === undefined;
}
const criticalStateExpectationSchema = z.object({
  version: z.literal(1),
  historyIndex: z.number().int().min(0).max(RUNTIME_LIMITS.maxHistoryMessages - 1),
  receiptCount: z.number().int().min(1).max(MAXIMUM_CRITICAL_STATE_RECEIPTS),
}).strict();

// The policy validator is also used by provider-body accounting. Keep the wire
// parser on that single strict snapshot contract rather than duplicating it in Zod.
const contextPolicySchema = z.unknown().transform((value, context) => {
  try {
    return snapshotAndValidatePolicy(value);
  } catch {
    context.addIssue({ code: "custom", message: "Context policy is invalid." });
    return z.NEVER;
  }
});

// The Mac wire carries opaque bytes. Reuse the web's name, content and aggregate checks.
const composerAttachmentsSchema = z.array(z.object({
  name: z.string().min(1).max(320).refine(name => name === name.trim() && !name.startsWith("./") && !name.includes("\\")),
  mediaType: z.string().max(100).regex(/^[a-z0-9.+-]+\/[a-z0-9.+-]+$/),
  bytes: z.string().max(1_066_668),
}).strict()).min(1).max(12).transform((attachments, context) => {
  try {
    return validateChatAttachments([{ role: "user", parts: attachments.map(attachment => ({
      type: "file", filename: attachment.name, mediaType: attachment.mediaType,
      url: `data:${attachment.mediaType};base64,${attachment.bytes}`,
    })) }]).map(attachment => attachment.kind === "text"
      ? { ...attachment, text: new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(attachment.bytes) }
      : attachment);
  } catch {
    context.addIssue({ code: "custom", message: "Composer attachments are invalid." });
    return z.NEVER;
  }
});

const generateRequestSchema = z.object({
  type: z.literal("generate"),
  requestId: requestIdSchema,
  prompt: z.string().trim().min(1).max(RUNTIME_LIMITS.maxContextPromptCharacters),
  history: z.array(historyMessageSchema).max(RUNTIME_LIMITS.maxHistoryMessages).default([]),
  provider: localProviderSchema,
  timeoutMs: z.number().int().min(1_000).max(RUNTIME_LIMITS.maximumWorkspaceTimeoutMs)
    .default(RUNTIME_LIMITS.defaultTimeoutMs),
  maxOutputTokens: z.number().int().min(64).max(RUNTIME_LIMITS.maximumMaxOutputTokens)
    .default(RUNTIME_LIMITS.defaultMaxOutputTokens),
  inferenceProfile: z.enum(["context-summary", "local-worker"]).optional(),
  maxTurnOutputTokens: z.number().int().min(NATIVE_TURN_OUTPUT_BUDGET.minimumTokens)
    .max(NATIVE_TURN_OUTPUT_BUDGET.maximumTokens).optional(),
  contextPolicy: contextPolicySchema.optional(),
  criticalStateExpectation: criticalStateExpectationSchema.optional(),
  fileAssistance: nativeFileAssistanceSchema.optional(),
  workspace: nativeWorkspaceSchema.optional(),
  browser: nativeBrowserSchema.optional(),
  memory: nativeMemorySchema.optional(),
  extensions: nativeExtensionsSchema.optional(),
  memoryContext: z.string().max(40_000).optional(),
  attachments: composerAttachmentsSchema.optional(),
}).strict().superRefine((value, context) => {
  const promptCharacters = value.contextPolicy
    ? RUNTIME_LIMITS.maxContextPromptCharacters
    : RUNTIME_LIMITS.maxPromptCharacters;
  const conversationCharacterLimit = value.contextPolicy
    ? RUNTIME_LIMITS.maxContextConversationCharacters
    : RUNTIME_LIMITS.maxConversationCharacters;
  if (value.prompt.length > promptCharacters) {
    context.addIssue({
      code: "custom",
      path: ["prompt"],
      message: `Prompt exceeds ${promptCharacters} characters`,
    });
  }
  value.history.forEach((message, index) => {
    if (message.content.length > promptCharacters) {
      context.addIssue({
        code: "custom",
        path: ["history", index, "content"],
        message: `History message exceeds ${promptCharacters} characters`,
      });
    }
  });
  if (!value.workspace && !value.browser && !value.memory && !value.contextPolicy
    && value.timeoutMs > RUNTIME_LIMITS.maximumTimeoutMs) {
    context.addIssue({ code: "custom", path: ["timeoutMs"], message: "Text generation timeout exceeds its limit." });
  }
  if (value.attachments && (!value.contextPolicy || value.inferenceProfile || value.fileAssistance)) {
    context.addIssue({ code: "custom", path: ["attachments"], message: "Composer attachments need an ordinary conversation with a context budget." });
  }
  if (value.workspace && value.fileAssistance) context.addIssue({ code: "custom", message: "Workspace and file assistance are mutually exclusive." });
  if (value.browser && value.fileAssistance) context.addIssue({ code: "custom", message: "Browser and file assistance are mutually exclusive." });
  if (value.memory && (value.workspace || value.browser || value.fileAssistance || value.inferenceProfile)) context.addIssue({ code: "custom", message: "Memory requires a dedicated ordinary chat grant." });
  if (value.extensions && (value.fileAssistance || value.inferenceProfile)) context.addIssue({ code: "custom", message: "Extensions require an ordinary conversation." });
  if (value.memoryContext !== undefined && !value.memory) context.addIssue({ code: "custom", path: ["memoryContext"], message: "Memory context needs its bound vault grant." });
  if (value.contextPolicy && value.contextPolicy.outputReserveTokens !== value.maxOutputTokens) {
    context.addIssue({ code: "custom", path: ["contextPolicy", "outputReserveTokens"], message: "Context policy output reserve must match maxOutputTokens." });
  }
  if (!usesGenerationIdleTimeout(value) && value.maxOutputTokens > MAX_LEGACY_OUTPUT_RESERVE_TOKENS) {
    context.addIssue({ code: "custom", path: ["maxOutputTokens"], message: "Larger replies require an ordinary conversation with a context budget." });
  }
  if (value.inferenceProfile === "context-summary"
    && (value.contextPolicy || value.fileAssistance || value.workspace || value.browser
      || value.maxOutputTokens > RUNTIME_LIMITS.defaultMaxOutputTokens)) {
    context.addIssue({ code: "custom", path: ["inferenceProfile"], message: "Context summaries support bounded local text generation only." });
  }
  if (value.criticalStateExpectation && (value.inferenceProfile || !value.contextPolicy
    || value.history[value.criticalStateExpectation.historyIndex]?.role !== "assistant")) {
    context.addIssue({ code: "custom", path: ["criticalStateExpectation"], message: "Critical state expectation is invalid." });
  }
  if (value.inferenceProfile === "local-worker"
    && (!value.workspace || !value.contextPolicy || value.fileAssistance || value.browser || value.history.length > 0
      || (value.workspace.version === 1 && value.workspace.tools.includes("runCommand")))) {
    context.addIssue({ code: "custom", path: ["inferenceProfile"], message: "Local Worker supports a fresh local workspace task only." });
  }
  if (value.workspace?.version === 2 && value.inferenceProfile !== "local-worker") {
    context.addIssue({ code: "custom", path: ["inferenceProfile"], message: "Declared workspace commands require the Local Worker profile." });
  }
  const conversationCharacters = value.prompt.length
    + value.history.reduce((total, message) => total + message.content.length, 0);
  if (conversationCharacters > conversationCharacterLimit) {
    context.addIssue({
      code: "custom",
      path: ["history"],
      message: `Conversation exceeds ${conversationCharacterLimit} characters`,
    });
  }
});

const cancelRequestSchema = z.object({
  type: z.literal("cancel"),
  requestId: requestIdSchema,
  targetRequestId: requestIdSchema,
}).strict();

const toolResultRequestSchema = nativeWorkspaceResultSchema.safeExtend({
  type: z.literal("tool-result"), requestId: requestIdSchema,
  callId: nativeWorkspaceIDSchema, grantId: nativeWorkspaceIDSchema,
}).strict();

const browserToolResultRequestSchema = nativeBrowserResultSchema.extend({
  type: z.literal("browser-tool-result"), requestId: requestIdSchema,
  callId: nativeBrowserIDSchema, grantId: nativeBrowserIDSchema,
}).strict();

const memoryToolResultRequestSchema = nativeMemoryResultSchema.extend({
  type: z.literal("memory-tool-result"), requestId: requestIdSchema,
  callId: nativeWorkspaceIDSchema, grantId: nativeWorkspaceIDSchema,
}).strict();

const extensionToolResultRequestSchema = z.object({
  type: z.literal("extension-tool-result"), requestId: requestIdSchema,
  callId: nativeWorkspaceIDSchema, grantId: nativeWorkspaceIDSchema,
  success: z.boolean(), output: z.string().refine(value => Buffer.byteLength(value, "utf8") <= NATIVE_SKILL_RESULT_BYTES),
}).strict();

const toolApprovalRequestSchema = z.object({
  type: z.literal("tool-approval"), requestId: requestIdSchema,
  callId: nativeWorkspaceIDSchema, grantId: nativeWorkspaceIDSchema,
  state: z.enum(["waiting", "resumed"]),
}).strict();

const toolExecutionRequestSchema = z.object({
  type: z.literal("tool-execution"), requestId: requestIdSchema,
  callId: nativeWorkspaceIDSchema, grantId: nativeWorkspaceIDSchema,
  state: z.enum(["started", "finished"]),
}).strict();

const pingRequestSchema = z.object({
  type: z.literal("ping"),
  requestId: requestIdSchema,
}).strict();

const authenticateRequestSchema = z.object({
  protocol: z.literal(NATIVE_RUNTIME_PROTOCOL),
  version: z.literal(NATIVE_RUNTIME_VERSION),
  type: z.literal("authenticate"),
  requestId: requestIdSchema,
  clientNonce: fixedSecretSchema,
  proof: fixedSecretSchema,
}).strict();

const authenticatedRequestSchema = z.object({
  protocol: z.literal(NATIVE_RUNTIME_PROTOCOL),
  version: z.literal(NATIVE_RUNTIME_VERSION),
  type: z.literal("request"),
  sessionId: fixedSecretSchema,
  sequence: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER),
  payload: encodedRequestPayloadSchema,
  mac: fixedSecretSchema,
}).strict();

const authenticatedResponseSchema = z.object({
  protocol: z.literal(NATIVE_RUNTIME_PROTOCOL),
  version: z.literal(NATIVE_RUNTIME_VERSION),
  type: z.literal("response"),
  sessionId: fixedSecretSchema,
  sequence: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER),
  payload: encodedResponsePayloadSchema,
  mac: fixedSecretSchema,
}).strict();

export type GenerateRequest = z.infer<typeof generateRequestSchema>;
export type NativeChatMessage = z.infer<typeof historyMessageSchema>;

export type NativeTokenUsage = {
  inputTokens?: number;
  outputTokens?: number;
  totalTokens?: number;
  reportedCostMicros?: number;
};
export type NativeGenerateResult = {
  text: string;
  finishReason?: string;
  usage?: NativeTokenUsage;
  proposal?: NativeFileProposal;
  reportedModelID?: string;
  estimatedInputTokens?: number;
  ollamaContext?: { requestedTokens: number; activeTokens: number };
};
export type NativeTextDelta = (text: string, kind?: "reasoning") => Promise<void>;
export type NativeContextProgress = { phase: "summarizing" | "ready"; coveredCycles: number; summaryRequests: number };
export type NativeContextCharge = { readonly reservedInputTokens: number; readonly reservedOutputTokens: number;
  readonly reported?: NativeTokenUsage; readonly estimatedInputTokens?: number };
export type NativeRequestWitness = (invocation: number, receiptCount: number) => Promise<void>;
export type NativeGenerate = (
  request: GenerateRequest,
  signal: AbortSignal,
  onTextDelta: NativeTextDelta,
  executeWorkspace: NativeWorkspaceExecute,
  executeBrowser: NativeBrowserExecute,
  onContextProgress: (progress: NativeContextProgress) => Promise<void>,
  onContextSettled: (charges: readonly NativeContextCharge[], cleanupConfirmed?: boolean) => Promise<void>,
  onRequestWitness?: NativeRequestWitness,
  onRouteDecision?: (decision: NativeModelRouteDiagnostic) => Promise<void>,
  executeMemory?: NativeMemoryExecute,
  executeExtension?: NativeExtensionExecute,
  onModelProgress?: () => Promise<void>,
  onInvalidToolCall?: (diagnostic: NativeInvalidToolCallDiagnostic) => Promise<void>,
) => Promise<NativeGenerateResult>;

const nativeTokenCountSchema = z.number().int().min(0).max(RUNTIME_LIMITS.maximumTokenCount);
const nativeTokenUsageSchema = z.object({
  inputTokens: nativeTokenCountSchema.optional(),
  outputTokens: nativeTokenCountSchema.optional(),
  totalTokens: nativeTokenCountSchema.optional(),
  reportedCostMicros: z.number().int().min(0).max(1_000_000_000_000).optional(),
}).strict().refine(
  (usage) => Object.values(usage).some((value) => value !== undefined),
  { message: "Usage must contain a reported counter." },
);
const contextProgressSchema = z.object({
  phase: z.enum(["summarizing", "ready"]),
  coveredCycles: z.number().int().min(1).max(512),
  summaryRequests: z.number().int().min(1).max(32),
}).strict();
const contextChargesSchema = z.array(z.object({
  reservedInputTokens: z.number().int().min(1000).max(2_000_000),
  reservedOutputTokens: z.number().int().min(64).max(1024),
  estimatedInputTokens: nativeTokenCountSchema.optional(),
  reported: nativeTokenUsageSchema.optional(),
}).strict()).max(32);
const nativeGenerateResultSchema = z.object({
  text: z.string(),
  finishReason: z.unknown().optional(),
  usage: z.unknown().optional(),
  proposal: nativeFileProposalSchema.optional(),
  reportedModelID: z.string().regex(/^[A-Za-z0-9._:/-]{1,200}$/).optional(),
  estimatedInputTokens: nativeTokenCountSchema.optional(),
  ollamaContext: nativeOllamaContextSchema.optional(),
}).strict();
const unsafeFinishReasonScalar = /[\p{Cc}\p{Cf}]/u;

export function normalizeNativeTokenUsage(value: unknown): NativeTokenUsage | undefined {
  if (value === undefined) return undefined;
  return nativeTokenUsageSchema.parse(value);
}

export function normalizeNativeFinishReason(value: unknown): string | undefined {
  if (value === undefined) return undefined;
  if (typeof value !== "string") throw new Error("Finish reason must be a string.");
  const normalized = value.trim();
  if (!normalized) return undefined;
  if (Buffer.byteLength(normalized, "utf8") > RUNTIME_LIMITS.maximumFinishReasonBytes
      || unsafeFinishReasonScalar.test(normalized)) {
    throw new Error("Finish reason is invalid.");
  }
  return normalized;
}

function normalizeNativeGenerateResult(value: unknown): NativeGenerateResult {
  const result = nativeGenerateResultSchema.parse(value);
  const finishReason = normalizeNativeFinishReason(result.finishReason);
  const usage = normalizeNativeTokenUsage(result.usage);
  return {
    text: result.text,
    ...(finishReason === undefined ? {} : { finishReason }),
    ...(usage === undefined ? {} : { usage }),
    ...(result.proposal === undefined ? {} : { proposal: result.proposal }),
    ...(result.reportedModelID === undefined ? {} : { reportedModelID: result.reportedModelID }),
    ...(result.estimatedInputTokens === undefined ? {} : { estimatedInputTokens: result.estimatedInputTokens }),
    ...(result.ollamaContext === undefined ? {} : { ollamaContext: result.ollamaContext }),
  };
}

export type RuntimeFailureCode =
  | NativeFailureCode
  | "authentication-failed"
  | "authentication-required"
  | "busy"
  | "cancelled"
  | "context-settlement-missing"
  | "context-cleanup-incomplete"
  | "frame-too-large"
  | "invalid-endpoint"
  | "invalid-request"
  | "invalid-sequence"
  | "output-unavailable"
  | "output-too-large"
  | "provider-failure"
  | "replayed-request"
  | "timeout"
  | "unsupported-version";

export type RuntimeOutput = Record<string, unknown> & {
  protocol: typeof NATIVE_RUNTIME_PROTOCOL;
  version: typeof NATIVE_RUNTIME_VERSION;
  type: string;
};

export type MemoryGalaxyProtocolHandler = {
  receive: (payload: unknown, emit: (payload: Record<string, unknown>) => Promise<void> | false) => void;
  close: () => void;
};

export type FrameDecodeEvent =
  | { type: "line"; value: string }
  | { type: "frame-too-large" };

export class BoundedJsonLineDecoder {
  readonly #maximumBytes: number;
  #pending = Buffer.alloc(0);
  #discardingOversizedFrame = false;

  constructor(maximumBytes: number = RUNTIME_LIMITS.maxFrameBytes) {
    this.#maximumBytes = maximumBytes;
  }

  feed(chunk: Buffer | Uint8Array | string): FrameDecodeEvent[] {
    let remaining = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
    const events: FrameDecodeEvent[] = [];
    while (remaining.length > 0) {
      if (this.#discardingOversizedFrame) {
        const newline = remaining.indexOf(0x0a);
        if (newline < 0) return events;
        remaining = remaining.subarray(newline + 1);
        this.#discardingOversizedFrame = false;
        continue;
      }
      const newline = remaining.indexOf(0x0a);
      const segment = newline < 0 ? remaining : remaining.subarray(0, newline);
      if (this.#pending.length + segment.length > this.#maximumBytes) {
        this.#pending = Buffer.alloc(0);
        events.push({ type: "frame-too-large" });
        if (newline < 0) {
          this.#discardingOversizedFrame = true;
          return events;
        }
        remaining = remaining.subarray(newline + 1);
        continue;
      }
      this.#pending = Buffer.concat([this.#pending, segment]);
      if (newline < 0) return events;
      const line = this.#pending.at(-1) === 0x0d
        ? this.#pending.subarray(0, -1)
        : this.#pending;
      this.#pending = Buffer.alloc(0);
      if (line.length > 0) events.push({ type: "line", value: line.toString("utf8") });
      remaining = remaining.subarray(newline + 1);
    }
    return events;
  }

  end(): FrameDecodeEvent[] {
    if (this.#discardingOversizedFrame) {
      this.#discardingOversizedFrame = false;
      return [];
    }
    if (this.#pending.length === 0) return [];
    const line = this.#pending;
    this.#pending = Buffer.alloc(0);
    return [{ type: "line", value: line.toString("utf8") }];
  }
}

function decodeFixedSecret(value: string) {
  const parsed = fixedSecretSchema.safeParse(value);
  if (!parsed.success) throw new Error("Invalid authentication material.");
  const decoded = Buffer.from(parsed.data, "base64url");
  if (decoded.length !== 32 || decoded.toString("base64url") !== parsed.data) {
    throw new Error("Invalid authentication material.");
  }
  return decoded;
}

export function parseBootstrapSecret(value: string | undefined) {
  if (!value) throw new Error("Missing runtime bootstrap secret.");
  return decodeFixedSecret(value);
}

export function createAuthenticationProof(
  bootstrapSecret: Buffer,
  requestId: string,
  childNonce: string,
  clientNonce: string,
) {
  return createHmac("sha256", bootstrapSecret)
    .update(`${AUTH_LABEL}|${requestId}|${childNonce}|${clientNonce}`)
    .digest("base64url");
}

export function deriveSessionKey(
  bootstrapSecret: Buffer,
  childNonce: string,
  clientNonce: string,
) {
  return Buffer.from(hkdfSync(
    "sha256",
    bootstrapSecret,
    Buffer.from(`${childNonce}|${clientNonce}`),
    Buffer.from(SESSION_LABEL),
    32,
  ));
}

function sessionIdentifier(sessionKey: Buffer) {
  return createHmac("sha256", sessionKey).update(SESSION_ID_LABEL).digest("base64url");
}

function requestMac(sessionKey: Buffer, sessionId: string, sequence: number, payload: string) {
  return createHmac("sha256", sessionKey)
    .update(`${NATIVE_RUNTIME_PROTOCOL}|${NATIVE_RUNTIME_VERSION}|request|${sessionId}|${sequence}|${payload}`)
    .digest("base64url");
}

function responseMac(sessionKey: Buffer, sessionId: string, sequence: number, payload: string) {
  return createHmac("sha256", sessionKey)
    .update(`${NATIVE_RUNTIME_PROTOCOL}|${NATIVE_RUNTIME_VERSION}|response|${sessionId}|${sequence}|${payload}`)
    .digest("base64url");
}

export function createAuthenticatedRequestFrame(
  sessionKey: Buffer,
  sessionId: string,
  sequence: number,
  payload: Record<string, unknown>,
): RuntimeOutput {
  const encodedPayload = Buffer.from(JSON.stringify(payload)).toString("base64url");
  return {
    protocol: NATIVE_RUNTIME_PROTOCOL,
    version: NATIVE_RUNTIME_VERSION,
    type: "request",
    sessionId,
    sequence,
    payload: encodedPayload,
    mac: requestMac(sessionKey, sessionId, sequence, encodedPayload),
  };
}

export function decodeAuthenticatedResponseFrame(
  sessionKey: Buffer,
  expectedSessionId: string,
  candidate: unknown,
) {
  const parsed = authenticatedResponseSchema.parse(candidate);
  if (parsed.sessionId !== expectedSessionId) throw new Error("Unexpected runtime session.");
  const expectedMac = responseMac(
    sessionKey,
    parsed.sessionId,
    parsed.sequence,
    parsed.payload,
  );
  if (!fixedSecretEqual(expectedMac, parsed.mac)) throw new Error("Invalid runtime response MAC.");
  const bytes = Buffer.from(parsed.payload, "base64url");
  if (bytes.toString("base64url") !== parsed.payload) throw new Error("Invalid runtime response payload.");
  const payload = JSON.parse(bytes.toString("utf8")) as unknown;
  if (!payload || typeof payload !== "object") throw new Error("Invalid runtime response payload.");
  return { sequence: parsed.sequence, payload: payload as Record<string, unknown> };
}

function fixedSecretEqual(expected: string, candidate: string) {
  try {
    return timingSafeEqual(decodeFixedSecret(expected), decodeFixedSecret(candidate));
  } catch {
    return false;
  }
}


type ActiveRun = {
  requestId: string;
  controller: AbortController;
  stoppedBy: "cancelled" | "output-too-large" | "output-unavailable" | "timeout" | null;
  text: string;
  reasoningCharacters: number;
  providerOutputObserved: boolean;
  outputBytes: number;
  usesGenerationIdleTimeout: boolean;
  lastProgressAt: number;
  timeout?: ReturnType<typeof setTimeout>;
  remainingMs: number;
  generationStartedAt: number;
  toolCalls: number;
  invalidToolCallCount: number;
  witnessInvocation: number;
  workspaceEnabled: boolean;
  settling: boolean;
  contextProgress?: NativeContextProgress;
  contextSettled?: boolean;
  browser?: NativeBrowser;
  browserBudget: BrowserResultBudget;
  pendingBrowser?: { call: NativeBrowserCall; resolve: (value: NativeBrowserResult) => void; reject: (reason: Error) => void };
  pendingMemory?: { call: NativeMemoryCall; resolve: (value: NativeMemoryResult) => void; reject: (reason: Error) => void };
  memory?: NativeMemory;
  memoryBudget: NativeMemoryResultBudget;
  memoryCalls: number;
  extensions?: NativeExtensions;
  extensionCalls: number;
  skillLoads: number;
  pendingExtension?: { call: NativeExtensionCall; resolve: (value: NativeExtensionResult) => void; reject: (reason: Error) => void };
  readContextBytes: number;
  toolResultBytes: number;
  pendingTool?: { callId: string; grantId: string; toolName: NativeWorkspaceCall["toolName"]; arguments: NativeWorkspaceCall["arguments"]; approval: "unused" | "waiting" | "resumed"; approvalStartedAt?: number; execution: "unused" | "running" | "finished"; executionStartedAt?: number; resolve: (value: NativeWorkspaceResult) => void; reject: (reason: Error) => void };
};

function stoppedMessage(reason: NonNullable<ActiveRun["stoppedBy"]>) {
  if (reason === "timeout") return "Generation timed out.";
  if (reason === "cancelled") return "Generation was cancelled.";
  if (reason === "output-unavailable") return "Native runtime output is unavailable.";
  return "Model response exceeds the runtime limit.";
}

function baseOutput(type: string): RuntimeOutput {
  return { protocol: NATIVE_RUNTIME_PROTOCOL, version: NATIVE_RUNTIME_VERSION, type };
}

export class NativeRuntimeProtocol {
  readonly #generate: NativeGenerate;
  readonly #emit: (output: RuntimeOutput) => void | Promise<void>;
  readonly #memoryGalaxy?: MemoryGalaxyProtocolHandler;
  readonly #childNonce = randomBytes(32).toString("base64url");
  #bootstrapSecret: Buffer | null;
  #sessionKey: Buffer | null = null;
  #sessionId: string | null = null;
  #lastRequestSequence = 0;
  #lastResponseSequence = 0;
  // The native supervisor normally gives each turn its own child. Bound reuse
  // for protocol clients without ever evicting a replay stamp from a live session.
  readonly #seenGenerations = new Set<string>();
  readonly #seenFileContexts = new Set<string>();
  #active: ActiveRun | null = null;
  #rejected = false;

  constructor(
    bootstrapSecret: Buffer,
    generate: NativeGenerate,
    emit: (output: RuntimeOutput) => void | Promise<void>,
    memoryGalaxy?: MemoryGalaxyProtocolHandler,
  ) {
    if (bootstrapSecret.length !== 32) throw new Error("Runtime bootstrap secret must contain 32 bytes.");
    this.#bootstrapSecret = Buffer.from(bootstrapSecret);
    this.#generate = generate;
    this.#emit = emit;
    this.#memoryGalaxy = memoryGalaxy;
  }

  get isRejected() {
    return this.#rejected;
  }

  start() {
    this.#emit({
      ...baseOutput("challenge"),
      algorithm: AUTH_ALGORITHM,
      childNonce: this.#childNonce,
    });
  }

  receive(line: string | Uint8Array) {
    if (this.#rejected) return;
    const byteLength = typeof line === "string" ? Buffer.byteLength(line, "utf8") : line.byteLength;
    if (byteLength > (this.#memoryGalaxy ? MEMORY_GALAXY_LIMITS.requestFrameBytes : RUNTIME_LIMITS.maxFrameBytes)) { this.frameTooLarge(); return; }
    let candidate: unknown;
    try {
      candidate = this.#memoryGalaxy ? parseMemoryGalaxyJSON(typeof line === "string" ? Buffer.from(line) : line) : JSON.parse(line as string);
    } catch {
      if (this.#memoryGalaxy && this.#sessionKey) {
        this.#failure("unknown", "invalid-request", "Request is not valid JSON.");
        this.#rejectSession();
      } else this.#rejectHandshake("invalid-request", "Request is not valid JSON.");
      return;
    }
    if (!this.#sessionKey || !this.#sessionId) {
      this.#authenticate(candidate);
      return;
    }
    this.#receiveAuthenticated(candidate, byteLength);
  }

  frameTooLarge() {
    if (this.#sessionKey && this.#sessionId) {
      this.#failure("unknown", "frame-too-large", "Request frame exceeds the runtime limit.");
      this.#rejectSession();
    } else {
      this.#rejectHandshake("frame-too-large", "Authentication frame exceeds the runtime limit.");
    }
  }

  close() {
    this.#memoryGalaxy?.close();
    if (this.#active) {
      this.#active.stoppedBy = "cancelled";
      this.#active.controller.abort(new Error("runtime closed"));
    }
    this.#eraseSecrets();
    this.#rejected = true;
  }

  #authenticate(candidate: unknown) {
    const record = candidate && typeof candidate === "object"
      ? candidate as Record<string, unknown>
      : {};
    if (record.type !== "authenticate") {
      this.#rejectHandshake("authentication-required", "Runtime authentication is required.");
      return;
    }
    if (record.protocol !== NATIVE_RUNTIME_PROTOCOL || record.version !== NATIVE_RUNTIME_VERSION) {
      this.#rejectHandshake("unsupported-version", "Runtime protocol version is unsupported.", {
        supportedVersion: NATIVE_RUNTIME_VERSION,
      });
      return;
    }
    const parsed = authenticateRequestSchema.safeParse(candidate);
    if (!parsed.success || !this.#bootstrapSecret) {
      this.#rejectHandshake("authentication-failed", "Runtime authentication failed.");
      return;
    }
    const expectedProof = createAuthenticationProof(
      this.#bootstrapSecret,
      parsed.data.requestId,
      this.#childNonce,
      parsed.data.clientNonce,
    );
    if (!fixedSecretEqual(expectedProof, parsed.data.proof)) {
      this.#rejectHandshake("authentication-failed", "Runtime authentication failed.");
      return;
    }
    this.#sessionKey = deriveSessionKey(
      this.#bootstrapSecret,
      this.#childNonce,
      parsed.data.clientNonce,
    );
    this.#bootstrapSecret.fill(0);
    this.#bootstrapSecret = null;
    this.#sessionId = sessionIdentifier(this.#sessionKey);
    this.#emitAuthenticated({
      type: "ready",
      requestId: parsed.data.requestId,
      sessionId: this.#sessionId,
      capabilities: this.#memoryGalaxy ? { generate: false, cancel: true, tools: false, filesystem: false,
        memoryGalaxy: { version: 2 } } : { generate: true, cancel: true, tools: true, filesystem: false,
        workspaceTools: { version: 6, approvalToolNames: NATIVE_WORKSPACE_APPROVAL_TOOL_NAMES, toolNames: NATIVE_WORKSPACE_TOOL_NAMES,
          maximumFileUTF8Bytes: NATIVE_WORKSPACE_TEXT_BYTES, maximumFragmentUTF8Bytes: NATIVE_WORKSPACE_FRAGMENT_BYTES,
          maximumReadContextUTF8BytesPerTurn: NATIVE_WORKSPACE_READ_CONTEXT_BYTES,
          maximumResultUTF8BytesPerTurn: NATIVE_WORKSPACE_RESULTS_PER_TURN_BYTES,
          maximumFrameBytes: RUNTIME_LIMITS.maxFrameBytes,
          maximumResultUTF8Bytes: NATIVE_WORKSPACE_RESULT_BYTES, maximumCallsPerTurn: NATIVE_WORKSPACE_MAX_CALLS,
          maximumApprovalWaitMs: RUNTIME_LIMITS.maximumApprovalWaitMs, maximumExecutionWaitMs: RUNTIME_LIMITS.maximumExecutionWaitMs },
        browserTools: { version: 1, toolNames: NATIVE_BROWSER_TOOL_NAMES,
          maximumResultUTF8Bytes: NATIVE_BROWSER_RESULT_BYTES,
          maximumResultUTF8BytesPerTurn: NATIVE_BROWSER_RESULTS_PER_TURN_BYTES, maximumCallsPerTurn: NATIVE_BROWSER_MAX_CALLS },
        memoryTools: { version: 1, toolNames: NATIVE_MEMORY_TOOL_NAMES, maximumCallsPerTurn: NATIVE_MEMORY_MAX_CALLS },
        extensionTools: { version: 1, maximumCallsPerTurn: NATIVE_EXTENSION_MAX_CALLS,
          maximumResultUTF8Bytes: NATIVE_EXTENSION_RESULT_BYTES },
        toolNames: [NATIVE_FILE_TOOL_NAME], fileProposals: { version: 1, modes: ["create", "replace"],
          maximumTextUTF8Bytes: NATIVE_FILE_TEXT_BYTES, maximumProposalsPerTurn: 1 } },
      limits: this.#memoryGalaxy ? MEMORY_GALAXY_LIMITS : RUNTIME_LIMITS,
    });
  }

  #receiveAuthenticated(candidate: unknown, frameBytes: number) {
    const parsed = authenticatedRequestSchema.safeParse(candidate);
    if (!parsed.success || !this.#sessionKey || !this.#sessionId) {
      this.#failure("unknown", "authentication-failed", "Authenticated request is invalid.");
      this.#rejectSession();
      return;
    }
    if (parsed.data.sessionId !== this.#sessionId) {
      this.#failure("unknown", "authentication-failed", "Authenticated request is invalid.");
      this.#rejectSession();
      return;
    }
    if (parsed.data.sequence <= this.#lastRequestSequence) {
      this.#failure("unknown", "replayed-request", "Request sequence was already consumed.");
      this.#rejectSession();
      return;
    }
    if (parsed.data.sequence !== this.#lastRequestSequence + 1) {
      this.#failure("unknown", "invalid-sequence", "Request sequence is not contiguous.");
      this.#rejectSession();
      return;
    }
    const expectedMac = requestMac(
      this.#sessionKey,
      this.#sessionId,
      parsed.data.sequence,
      parsed.data.payload,
    );
    if (!fixedSecretEqual(expectedMac, parsed.data.mac)) {
      this.#failure("unknown", "authentication-failed", "Authenticated request is invalid.");
      this.#rejectSession();
      return;
    }
    this.#lastRequestSequence = parsed.data.sequence;
    let payload: unknown;
    try {
      const bytes = Buffer.from(parsed.data.payload, "base64url");
      if (bytes.toString("base64url") !== parsed.data.payload) throw new Error("non-canonical payload");
      const text = bytes.toString("utf8");
      if (!Buffer.from(text, "utf8").equals(bytes)) throw new Error("invalid UTF-8 payload");
      payload = this.#memoryGalaxy ? parseMemoryGalaxyJSON(bytes) : JSON.parse(text);
    } catch {
      this.#failure("unknown", "invalid-request", "Authenticated payload is invalid.");
      if (this.#memoryGalaxy) this.#rejectSession();
      return;
    }
    this.#routePayload(payload, frameBytes);
  }

  #routePayload(candidate: unknown, frameBytes: number) {
    if (this.#memoryGalaxy) {
      this.#memoryGalaxy.receive(candidate, payload => this.#emitAuthenticated(payload));
      return;
    }
    const record = candidate && typeof candidate === "object"
      ? candidate as Record<string, unknown>
      : {};
    const requestId = requestIdSchema.safeParse(record.requestId).success
      ? String(record.requestId)
      : "unknown";
    if (record.type === "tool-approval") {
      const parsed = toolApprovalRequestSchema.safeParse(candidate);
      const active = this.#active;
      const pending = active?.pendingTool;
      if (!parsed.success || !active || active.stoppedBy || active.settling || !pending
        || parsed.data.requestId !== active.requestId || parsed.data.callId !== pending.callId
        || parsed.data.grantId !== pending.grantId
        || !(NATIVE_WORKSPACE_APPROVAL_TOOL_NAMES as readonly string[]).includes(pending.toolName)
        || (parsed.data.state === "waiting" ? pending.approval !== "unused" : pending.approval !== "waiting")) {
        this.#failure(requestId, "invalid-request", "Approval phase does not match an outstanding mutation.");
        this.#rejectSession();
        return;
      }
      clearTimeout(active.timeout);
      if (parsed.data.state === "waiting") {
        if (!active.usesGenerationIdleTimeout) active.remainingMs -= performance.now() - active.generationStartedAt;
        pending.approval = "waiting";
        pending.approvalStartedAt = performance.now();
        if (active.remainingMs <= 0) {
          active.stoppedBy = "timeout";
          active.controller.abort(new Error("timeout"));
          return;
        }
        this.#armTimeout(active, RUNTIME_LIMITS.maximumApprovalWaitMs);
      } else {
        if (performance.now() - pending.approvalStartedAt! >= RUNTIME_LIMITS.maximumApprovalWaitMs) {
          active.stoppedBy = "timeout";
          active.controller.abort(new Error("timeout"));
          return;
        }
        pending.approval = "resumed";
        active.generationStartedAt = performance.now();
        this.#armTimeout(active, active.remainingMs);
      }
      return;
    }
    if (record.type === "tool-execution") {
      const parsed = toolExecutionRequestSchema.safeParse(candidate);
      const active = this.#active;
      const pending = active?.pendingTool;
      if (!parsed.success || !active || active.stoppedBy || active.settling || !pending
        || parsed.data.requestId !== active.requestId || parsed.data.callId !== pending.callId
        || parsed.data.grantId !== pending.grantId || pending.toolName !== "runCommand"
        || pending.approval !== "resumed"
        || (parsed.data.state === "started" ? pending.execution !== "unused" : pending.execution !== "running")) {
        this.#failure(requestId, "invalid-request", "Execution phase does not match an approved command.");
        this.#rejectSession();
        return;
      }
      clearTimeout(active.timeout);
      if (parsed.data.state === "started") {
        if (!active.usesGenerationIdleTimeout) active.remainingMs -= performance.now() - active.generationStartedAt;
        pending.execution = "running";
        pending.executionStartedAt = performance.now();
        if (active.remainingMs <= 0) {
          active.stoppedBy = "timeout";
          active.controller.abort(new Error("timeout"));
          return;
        }
        this.#armTimeout(active, RUNTIME_LIMITS.maximumExecutionWaitMs);
      } else {
        if (performance.now() - pending.executionStartedAt! >= RUNTIME_LIMITS.maximumExecutionWaitMs) {
          active.stoppedBy = "timeout";
          active.controller.abort(new Error("timeout"));
          return;
        }
        pending.execution = "finished";
        active.generationStartedAt = performance.now();
        this.#armTimeout(active, active.remainingMs);
      }
      return;
    }
    if (record.type === "tool-result") {
      const parsed = toolResultRequestSchema.safeParse(candidate);
      const active = this.#active;
      const pending = active?.pendingTool;
      if (!parsed.success || !active || active.stoppedBy || active.settling || !pending
        || parsed.data.requestId !== active.requestId || parsed.data.callId !== pending.callId
        || parsed.data.grantId !== pending.grantId || pending.approval === "waiting" || pending.execution === "running"
        || (pending.toolName === "runCommand" && parsed.data.success && pending.execution !== "finished")) {
        this.#failure(requestId, "invalid-request", "Tool result does not match an outstanding workspace call.");
        this.#rejectSession();
        return;
      }
      try {
        validateNativeWorkspaceResult({ callId: pending.callId, grantId: pending.grantId, toolName: pending.toolName, arguments: pending.arguments }, parsed.data, pending.execution === "finished");
        const bytes = Buffer.byteLength(parsed.data.output, "utf8");
        const readBytes = nativeWorkspaceReadContextBytes({ callId: pending.callId, grantId: pending.grantId, toolName: pending.toolName, arguments: pending.arguments }, parsed.data);
        if (active.toolResultBytes + bytes > NATIVE_WORKSPACE_RESULTS_PER_TURN_BYTES || active.readContextBytes + readBytes > NATIVE_WORKSPACE_READ_CONTEXT_BYTES) throw new Error("Tool context budget exceeded.");
        active.toolResultBytes += bytes; active.readContextBytes += readBytes;
      } catch {
        this.#failure(requestId, "invalid-request", "Workspace result is malformed or exceeds the turn context budget.");
        this.#rejectSession();
        return;
      }
      active.pendingTool = undefined;
      this.#renewGenerationIdle(active);
      pending.resolve({ success: parsed.data.success, output: parsed.data.output });
      return;
    }
    if (record.type === "browser-tool-result") {
      if (frameBytes > RUNTIME_LIMITS.maxGeneralResponseFrameBytes) {
        this.#failure(requestId, "frame-too-large", "Browser result frame exceeds its limit.");
        this.#rejectSession();
        return;
      }
      const parsed = browserToolResultRequestSchema.safeParse(candidate);
      const active = this.#active;
      const pending = active?.pendingBrowser;
      if (!parsed.success || !active || active.stoppedBy || active.settling || !active.browser || !pending
        || parsed.data.requestId !== active.requestId || parsed.data.callId !== pending.call.callId
        || parsed.data.grantId !== pending.call.grantId) {
        this.#failure(requestId, "invalid-request", "Browser result does not match an outstanding browser call.");
        this.#rejectSession();
        return;
      }
      let result: NativeBrowserResult;
      try {
        result = active.browserBudget.accept(active.browser, pending.call,
          { success: parsed.data.success, output: parsed.data.output });
      } catch {
        this.#failure(requestId, "invalid-request", "Browser result is malformed or exceeds the turn context budget.");
        this.#rejectSession();
        return;
      }
      active.pendingBrowser = undefined;
      this.#renewGenerationIdle(active);
      pending.resolve(result);
      return;
    }
    if (record.type === "memory-tool-result") {
      if (frameBytes > RUNTIME_LIMITS.maxGeneralResponseFrameBytes) return this.#invalid(requestId);
      const parsed = memoryToolResultRequestSchema.safeParse(candidate);
      const active = this.#active;
      const pending = active?.pendingMemory;
      if (!parsed.success || !active || active.stoppedBy || active.settling || !pending || !active.memory
        || parsed.data.requestId !== active.requestId || parsed.data.callId !== pending.call.callId
        || parsed.data.grantId !== pending.call.grantId) return this.#invalid(requestId);
      let result: NativeMemoryResult;
      try { result = active.memoryBudget.accept({ success: parsed.data.success, output: parsed.data.output }); }
      catch { return this.#invalid(requestId); }
      if (!result.success && result.output === "Memory vault changed. Retry this action.") {
        active.stoppedBy = "cancelled";
        active.controller.abort(new Error("selected memory vault changed"));
        return;
      }
      active.pendingMemory = undefined;
      this.#renewGenerationIdle(active);
      pending.resolve(result);
      return;
    }
    if (record.type === "extension-tool-result") {
      if (frameBytes > RUNTIME_LIMITS.maxGeneralResponseFrameBytes) return this.#invalid(requestId);
      const parsed = extensionToolResultRequestSchema.safeParse(candidate);
      const active = this.#active;
      const pending = active?.pendingExtension;
      if (!parsed.success || !active || active.stoppedBy || active.settling || !pending || !active.extensions
        || parsed.data.requestId !== active.requestId || parsed.data.callId !== pending.call.callId
        || parsed.data.grantId !== pending.call.grantId) return this.#invalid(requestId);
      const isSkill = isNativeSkillCall(active.extensions, pending.call);
      if (!isSkill && Buffer.byteLength(parsed.data.output, "utf8") > NATIVE_EXTENSION_RESULT_BYTES) return this.#invalid(requestId);
      active.pendingExtension = undefined;
      this.#renewGenerationIdle(active);
      pending.resolve({ success: parsed.data.success,
        // Fusion writes the reason why a skill was not loaded. An extension's own error text stays out.
        output: parsed.data.success || isSkill ? parsed.data.output : "Extension tool unavailable." });
      return;
    }
    if (record.type === "ping") {
      const parsed = pingRequestSchema.safeParse(candidate);
      if (!parsed.success) return this.#invalid(requestId);
      this.#emitAuthenticated({ type: "pong", requestId: parsed.data.requestId });
      return;
    }
    if (record.type === "cancel") {
      const parsed = cancelRequestSchema.safeParse(candidate);
      if (!parsed.success) return this.#invalid(requestId);
      const accepted = this.#active?.requestId === parsed.data.targetRequestId;
      if (accepted && this.#active) {
        this.#active.stoppedBy = "cancelled";
        this.#active.controller.abort(new Error("cancelled"));
      }
      this.#emitAuthenticated({
        type: "cancel-acknowledged",
        requestId: parsed.data.requestId,
        targetRequestId: parsed.data.targetRequestId,
        accepted,
      });
      return;
    }
    if (record.type !== "generate") return this.#invalid(requestId);
    const parsed = generateRequestSchema.safeParse(candidate);
    if (!parsed.success) return this.#invalid(requestId);
    if (!parsed.data.workspace && !parsed.data.memory && !parsed.data.contextPolicy
      && frameBytes > RUNTIME_LIMITS.maxGeneralRequestFrameBytes) {
      this.#failure(requestId, "frame-too-large", "General chat request exceeds its frame limit.");
      return;
    }
    if (this.#active) {
      this.#failure(parsed.data.requestId, "busy", "A generation is already running.");
      return;
    }
    if (this.#seenGenerations.has(parsed.data.requestId)
      || (parsed.data.fileAssistance && this.#seenFileContexts.has(parsed.data.fileAssistance.contextId))) {
      this.#failure(parsed.data.requestId, "replayed-request", "This request or file context was already used.");
      return;
    }
    if (this.#seenGenerations.size >= 128) {
      this.#failure(parsed.data.requestId, "invalid-request", "Start a new runtime session.");
      this.#rejectSession();
      return;
    }
    try {
      parsed.data.provider.baseUrl = validateNativeModelBaseUrl(parsed.data.provider.baseUrl,
        parsed.data.provider.kind, parsed.data.provider.networkRoute?.path, parsed.data.provider.namedAdapter);
    } catch {
      this.#failure(parsed.data.requestId, "invalid-endpoint", "Model endpoint is not approved for this provider.");
      return;
    }
    const controller = new AbortController();
    this.#seenGenerations.add(parsed.data.requestId);
    if (parsed.data.fileAssistance) this.#seenFileContexts.add(parsed.data.fileAssistance.contextId);
    const active: ActiveRun = {
      requestId: parsed.data.requestId,
      controller,
      stoppedBy: null,
      text: "",
      reasoningCharacters: 0,
      providerOutputObserved: false,
      outputBytes: 0,
      usesGenerationIdleTimeout: usesGenerationIdleTimeout(parsed.data),
      lastProgressAt: -Infinity,
      toolCalls: 0,
      invalidToolCallCount: 0,
      witnessInvocation: 0,
      workspaceEnabled: Boolean(parsed.data.workspace),
      settling: false,
      browser: parsed.data.browser,
      browserBudget: new BrowserResultBudget(),
      memory: parsed.data.memory,
      memoryBudget: new NativeMemoryResultBudget(),
      memoryCalls: 0,
      extensions: parsed.data.extensions,
      extensionCalls: 0,
      skillLoads: 0,
      readContextBytes: 0,
      toolResultBytes: 0,
      remainingMs: parsed.data.timeoutMs,
      generationStartedAt: performance.now(),
    };
    this.#armTimeout(active, active.remainingMs);
    this.#active = active;
    controller.signal.addEventListener("abort", () => {
      const pending = active.pendingTool;
      active.pendingTool = undefined;
      pending?.reject(new Error("Workspace call cancelled."));
      const browser = active.pendingBrowser;
      active.pendingBrowser = undefined;
      browser?.reject(new Error("Browser call cancelled."));
      const memory = active.pendingMemory;
      active.pendingMemory = undefined;
      memory?.reject(new Error("Memory call cancelled."));
      const extension = active.pendingExtension;
      active.pendingExtension = undefined;
      extension?.reject(new Error("Extension call cancelled."));
    }, { once: true });
    const acceptedEmission = this.#emitAuthenticated({
      type: "accepted",
      requestId: parsed.data.requestId,
    });
    if (!acceptedEmission) {
      active.stoppedBy = "output-too-large";
      controller.abort(new Error("response frame limit exceeded"));
      void this.#completeGenerate(parsed.data, active, Promise.resolve());
      return;
    }
    void this.#completeGenerate(parsed.data, active, acceptedEmission);
  }

  #armTimeout(active: ActiveRun, milliseconds: number) {
    clearTimeout(active.timeout);
    active.timeout = setTimeout(() => {
      active.stoppedBy = "timeout";
      active.controller.abort(new Error("timeout"));
    }, Math.max(0, milliseconds));
    active.timeout.unref?.();
  }

  #renewGenerationIdle(active: ActiveRun) {
    if (active.usesGenerationIdleTimeout && !active.stoppedBy && !active.settling &&
        active.pendingTool?.approval !== "waiting" && active.pendingTool?.execution !== "running") {
      this.#armTimeout(active, active.remainingMs);
    }
  }

  async #modelProgress(request: GenerateRequest, active: ActiveRun) {
    active.providerOutputObserved = true;
    if (!active.usesGenerationIdleTimeout || this.#active !== active || active.stoppedBy || active.settling ||
        active.contextSettled || active.pendingTool || active.pendingBrowser || active.pendingMemory ||
        active.pendingExtension || this.#rejected || performance.now() - active.lastProgressAt < 200) return;
    const emission = this.#emitAuthenticated({ type: "model-progress", requestId: request.requestId });
    if (!emission) throw new Error("Native runtime output is unavailable.");
    active.lastProgressAt = performance.now();
    this.#renewGenerationIdle(active);
    await this.#awaitEmission(emission, active);
  }

  async #completeGenerate(
    request: GenerateRequest,
    active: ActiveRun,
    acceptedEmission: Promise<void>,
  ) {
    try {
      await this.#awaitEmission(acceptedEmission, active);
      if (active.stoppedBy) {
        // No engine or summary was started, so an empty receipt is known true.
        if (request.contextPolicy) await this.#contextSettled(request, active, []);
        this.#failure(
          request.requestId,
          active.stoppedBy,
          stoppedMessage(active.stoppedBy),
        );
        return;
      }
      const result = normalizeNativeGenerateResult(await this.#generate(
        request,
        active.controller.signal,
        (text, kind) => this.#streamDelta(request, active, text, kind),
        (call) => this.#executeWorkspace(request, active, call),
        (call) => this.#executeBrowser(request, active, call),
        (progress) => this.#contextProgress(request, active, progress),
        (charges, cleanupConfirmed, estimatedInputTokens) => this.#contextSettled(request, active, charges, cleanupConfirmed, estimatedInputTokens),
        (invocation, receiptCount) => this.#requestWitness(request, active, invocation, receiptCount),
        (decision) => this.#routeDecision(request, active, decision),
        (call) => this.#executeMemory(request, active, call),
        (call) => this.#executeExtension(request, active, call),
        () => this.#modelProgress(request, active),
        (diagnostic) => this.#invalidToolCall(request, active, diagnostic),
      ));
      if (request.contextPolicy && !active.contextSettled) throw new Error("Context usage did not settle.");
      active.settling = true;
      if (!active.stoppedBy) {
        if (active.pendingTool || active.pendingBrowser || active.pendingMemory || active.pendingExtension) throw new Error("A native tool call is still outstanding.");
        if (request.fileAssistance) {
          if (!result.proposal || result.proposal.contextId !== request.fileAssistance.contextId
            || result.proposal.mode !== request.fileAssistance.mode
            || !["stop", "tool-calls"].includes(result.finishReason ?? "")
            || Buffer.byteLength(result.text, "utf8") > NATIVE_FILE_TEXT_BYTES) {
            throw new Error("Invalid file proposal result.");
          }
        } else if (result.proposal) throw new Error("Unrequested file proposal.");
      }
      if (active.stoppedBy) {
        this.#failure(
          request.requestId,
          active.stoppedBy,
          stoppedMessage(active.stoppedBy),
        );
      } else if (result.text !== active.text) {
        this.#failure(request.requestId, "provider-failure", "The local model provider returned an inconsistent stream.");
      } else {
        const terminal = {
          type: "result",
          requestId: request.requestId,
          text: active.usesGenerationIdleTimeout && Buffer.byteLength(active.text, "utf8") > 32_768 ? "" : active.text,
          finishReason: result.finishReason,
          usage: result.usage,
          ...(result.reportedModelID === undefined ? {} : { reportedModelID: result.reportedModelID }),
          ...(result.proposal === undefined ? {} : { proposal: result.proposal }),
          ...(result.ollamaContext === undefined ? {} : { ollamaContext: result.ollamaContext }),
          ...(result.estimatedInputTokens === undefined ? {} : { estimatedInputTokens: result.estimatedInputTokens }),
        };
        // The supervisor already holds the authenticated answer deltas.
        // Omit the duplicate terminal copy when escaping exceeds one frame.
        const emission = this.#emitAuthenticated(terminal) ||
          (active.usesGenerationIdleTimeout && this.#emitAuthenticated({ ...terminal, text: "" }));
        if (!emission) {
          this.#failure(request.requestId, "output-too-large", "Model response exceeds the runtime limit.");
        } else {
          await this.#awaitEmission(emission, active);
        }
      }
    } catch (error) {
      active.settling = true;
      if (this.#rejected) return;
      const stoppedBy = active.stoppedBy;
      const diagnostic = nativeFailureDiagnostic(error);
      const provider = diagnostic.provider;
      const safeProvider = provider?.providerCode && request.provider.apiKey
        && provider.providerCode.includes(request.provider.apiKey)
        ? ("httpStatus" in provider ? { ...provider, providerCode: undefined } : undefined)
        : provider;
      const missingContextSettlement = request.contextPolicy && !active.contextSettled;
      if (missingContextSettlement) {
        const emission = this.#emitAuthenticated({ type: "failure", requestId: request.requestId,
          code: "context-settlement-missing", message: "Context usage could not be reconciled. Its consumption is unknown." });
        this.#rejectSession();
        if (emission) { try { await emission; } catch { /* Session already quarantined. */ } }
        return;
      }
      this.#failure(
        request.requestId,
        stoppedBy ?? diagnostic.code,
        stoppedBy
          ? stoppedMessage(stoppedBy)
          : diagnostic.message,
        stoppedBy ? undefined : safeProvider,
      );
    } finally {
      const pending = active.pendingTool;
      active.pendingTool = undefined;
      pending?.reject(new Error("Generation ended."));
      const browser = active.pendingBrowser;
      active.pendingBrowser = undefined;
      browser?.reject(new Error("Generation ended."));
      const memory = active.pendingMemory;
      active.pendingMemory = undefined;
      memory?.reject(new Error("Generation ended."));
      const extension = active.pendingExtension;
      active.pendingExtension = undefined;
      extension?.reject(new Error("Generation ended."));
      clearTimeout(active.timeout);
      if (this.#active === active) this.#active = null;
    }
  }

  async #contextProgress(request: GenerateRequest, active: ActiveRun, candidate: NativeContextProgress) {
    if (!request.contextPolicy || this.#active !== active || active.stoppedBy || active.settling
      || active.contextSettled || this.#rejected || active.pendingTool || active.pendingBrowser || active.pendingMemory || active.pendingExtension) {
      throw new Error("Context progress is not authorized.");
    }
    const progress = contextProgressSchema.parse(candidate);
    const previous = active.contextProgress;
    if (progress.coveredCycles < (previous?.coveredCycles ?? 0)
      || (progress.phase === "summarizing" && progress.summaryRequests !== (previous?.summaryRequests ?? 0) + 1)
      || (progress.phase === "ready" && (previous?.phase !== "summarizing"
        || progress.summaryRequests !== previous.summaryRequests || progress.coveredCycles !== previous.coveredCycles))) {
      throw new Error("Context progress is inconsistent.");
    }
    active.contextProgress = progress;
    const emission = this.#emitAuthenticated({ type: "context-progress", requestId: request.requestId, ...progress });
    if (!emission) throw new Error("Context progress output is unavailable.");
    await this.#awaitEmission(emission, active);
  }

  async #contextSettled(request: GenerateRequest, active: ActiveRun, candidate: readonly NativeContextCharge[], cleanupConfirmed = true, estimatedInputTokens?: number) {
    if (!request.contextPolicy || this.#active !== active || active.settling || active.contextSettled || this.#rejected) {
      throw new Error("Context settlement is not authorized.");
    }
    const charges = contextChargesSchema.parse(candidate);
    if (typeof cleanupConfirmed !== "boolean") throw new Error("Context cleanup status is invalid.");
    const policy = request.contextPolicy;
    const reserve = Math.min(policy.outputReserveTokens, 1024, Math.max(64, Math.floor(policy.capacityTokens / 8)));
    if (charges.length < (active.contextProgress?.summaryRequests ?? 0)
      || charges.length > 16 || charges.some(charge => charge.reservedInputTokens !== policy.capacityTokens
        || charge.reservedOutputTokens !== reserve)) throw new Error("Context settlement is inconsistent.");
    active.contextSettled = true;
    const emission = this.#emitAuthenticated({ type: "context-settled", requestId: request.requestId, charges, cleanupConfirmed,
      ...(typeof estimatedInputTokens === "number" && Number.isInteger(estimatedInputTokens) && estimatedInputTokens >= 0
        ? { estimatedInputTokens } : {}) });
    if (!emission) throw new Error("Context settlement output is unavailable.");
    // Cancellation revokes continuation, not the final owned usage receipt.
    await this.#awaitEmission(emission, active);
    if (!cleanupConfirmed) {
      const failure = this.#emitAuthenticated({ type: "failure", requestId: request.requestId,
        code: "context-cleanup-incomplete", message: "The previous context operation could not confirm cleanup. Start a new runtime session." });
      this.#rejectSession();
      if (failure) { try { await failure; } catch { /* Session already quarantined. */ } }
      throw new Error("Context cleanup is incomplete.");
    }
  }

  async #executeWorkspace(request: GenerateRequest, active: ActiveRun, call: NativeWorkspaceCall): Promise<NativeWorkspaceResult> {
    active.providerOutputObserved = true;
    if (this.#active !== active || active.stoppedBy || active.settling || active.contextSettled || this.#rejected || !request.workspace
      || call.grantId !== request.workspace.grantId || !request.workspace.tools.includes(call.toolName)
      || active.pendingTool || active.pendingBrowser || active.pendingMemory || active.pendingExtension) throw new Error("Workspace call is not authorized.");
    // The collector normally rejects the 25th Local Worker action before this
    // host bridge. Keep the same fixed Local Worker diagnostic at the native authority
    // boundary so an ordering difference can never dispatch a 25th call.
    if (active.toolCalls >= NATIVE_WORKSPACE_MAX_CALLS) {
      if (request.inferenceProfile === "local-worker" || request.workspace.version === 2) {
        throw new NativeDiagnosticError("workspace-call-budget-exhausted");
      }
      throw new Error("Workspace call is not authorized.");
    }
    const arguments_ = parseNativeWorkspaceInput(request.workspace, call.toolName, call.arguments);
    const callId = randomUUID(); // Never trust a provider-supplied call identity.
    active.toolCalls += 1;
    let resolve!: (value: NativeWorkspaceResult) => void;
    let reject!: (reason: Error) => void;
    const result = new Promise<NativeWorkspaceResult>((yes, no) => { resolve = yes; reject = no; });
    // Attach rejection handling before an emission can fail or cancellation can arrive.
    void result.catch(() => {});
    active.pendingTool = { callId, grantId: request.workspace.grantId, toolName: call.toolName, arguments: arguments_, approval: "unused", execution: "unused", resolve, reject };
    this.#renewGenerationIdle(active);
    const emission = this.#emitAuthenticated({ type: "tool-call", requestId: request.requestId,
      callId, grantId: request.workspace.grantId, toolName: call.toolName, arguments: arguments_ });
    if (!emission) {
      active.pendingTool = undefined;
      reject(new Error("Workspace request cannot be delivered."));
    } else await this.#awaitEmission(emission, active);
    return result;
  }

  async #executeBrowser(request: GenerateRequest, active: ActiveRun, call: NativeBrowserCall): Promise<NativeBrowserResult> {
    active.providerOutputObserved = true;
    if (this.#active !== active || active.stoppedBy || active.settling || active.contextSettled || this.#rejected || !request.browser
      || call.grantId !== request.browser.grantId || !request.browser.tools.includes(call.toolName)
      || active.pendingTool || active.pendingBrowser || active.pendingMemory || active.pendingExtension) throw new Error("Browser call is not authorized.");
    // Reserve before validation/dispatch so malformed arguments and failures cannot reset the budget.
    active.browserBudget.reserveCall();
    const wireCall = validateNativeBrowserCall(request.browser,
      nativeBrowserCallSchema.parse({ ...call, callId: randomUUID() }));
    let resolve!: (value: NativeBrowserResult) => void;
    let reject!: (reason: Error) => void;
    const result = new Promise<NativeBrowserResult>((yes, no) => { resolve = yes; reject = no; });
    void result.catch(() => {});
    active.pendingBrowser = { call: wireCall, resolve, reject };
    const emission = this.#emitAuthenticated({ type: "browser-tool-call", requestId: request.requestId, ...wireCall });
    if (!emission) {
      active.pendingBrowser = undefined;
      reject(new Error("Browser request cannot be delivered."));
    } else await this.#awaitEmission(emission, active);
    return result;
  }

  async #executeMemory(request: GenerateRequest, active: ActiveRun, call: NativeMemoryCall): Promise<NativeMemoryResult> {
    active.providerOutputObserved = true;
    if (this.#active !== active || active.stoppedBy || active.settling || active.contextSettled || this.#rejected || !request.memory
      || active.pendingTool || active.pendingBrowser || active.pendingMemory || active.pendingExtension || active.memoryCalls >= NATIVE_MEMORY_MAX_CALLS) throw new Error("Memory call is not authorized.");
    validateNativeMemoryCall(request.memory, call);
    active.memoryCalls += 1;
    const wireCall = { ...call, callId: randomUUID() };
    let resolve!: (value: NativeMemoryResult) => void;
    let reject!: (reason: Error) => void;
    const result = new Promise<NativeMemoryResult>((yes, no) => { resolve = yes; reject = no; });
    void result.catch(() => {});
    active.pendingMemory = { call: wireCall, resolve, reject };
    const emission = this.#emitAuthenticated({ type: "memory-tool-call", requestId: request.requestId, ...wireCall });
    if (!emission) { active.pendingMemory = undefined; reject(new Error("Memory request cannot be delivered.")); }
    else await this.#awaitEmission(emission, active);
    return result;
  }

  async #executeExtension(request: GenerateRequest, active: ActiveRun, call: NativeExtensionCall): Promise<NativeExtensionResult> {
    active.providerOutputObserved = true;
    const isSkill = request.extensions !== undefined && isNativeSkillCall(request.extensions, call);
    const isOverLimit = () => isSkill ? active.skillLoads >= NATIVE_SKILL_MAX_LOADS : active.extensionCalls >= NATIVE_EXTENSION_MAX_CALLS;
    if (this.#active !== active || active.stoppedBy || active.settling || active.contextSettled || this.#rejected || !request.extensions
      || active.pendingTool || active.pendingBrowser || active.pendingMemory || active.pendingExtension
      || isOverLimit()) throw new Error("Extension call is not authorized.");
    await validateNativeExtensionCall(request.extensions, call);
    if (this.#active !== active || active.stoppedBy || active.settling || active.contextSettled || this.#rejected
      || active.pendingTool || active.pendingBrowser || active.pendingMemory || active.pendingExtension
      || isOverLimit()) throw new Error("Extension call is not authorized.");
    const wireCall = { ...call, callId: randomUUID() };
    if (isSkill) active.skillLoads += 1; else active.extensionCalls += 1;
    let resolve!: (value: NativeExtensionResult) => void;
    let reject!: (reason: Error) => void;
    const result = new Promise<NativeExtensionResult>((yes, no) => { resolve = yes; reject = no; });
    void result.catch(() => {});
    active.pendingExtension = { call: wireCall, resolve, reject };
    const emission = this.#emitAuthenticated({ type: "extension-tool-call", requestId: request.requestId, ...wireCall });
    if (!emission) { active.pendingExtension = undefined; reject(new Error("Extension request cannot be delivered.")); }
    else await this.#awaitEmission(emission, active);
    return result;
  }

  async #streamDelta(request: GenerateRequest, active: ActiveRun, text: string, kind?: "reasoning") {
    if (text) active.providerOutputObserved = true;
    if (!text || this.#active !== active || active.stoppedBy || active.settling || active.contextSettled || this.#rejected) return;
    const bytes = Buffer.byteLength(text, "utf8");
    if (request.fileAssistance && active.outputBytes + bytes > NATIVE_FILE_TEXT_BYTES
      || (!active.usesGenerationIdleTimeout && active.text.length + active.reasoningCharacters + text.length > RUNTIME_LIMITS.maxOutputCharacters)) {
      active.stoppedBy = "output-too-large";
      active.controller.abort(new Error("output limit exceeded"));
      throw new Error("output limit exceeded");
    }
    // A provider delta can itself exceed a wire frame. Split at UTF-16 scalar
    // boundaries; 16K code units fit even worst-case JSON escaping plus HMAC
    // envelope overhead. Await each emission so stdout retains backpressure.
    for (let offset = 0; offset < text.length;) {
      let end = Math.min(offset + (active.usesGenerationIdleTimeout ? 16_384 : text.length), text.length);
      if (end < text.length && /[\uD800-\uDBFF]/.test(text[end - 1]!)
        && /[\uDC00-\uDFFF]/.test(text[end]!)) end--;
      const emission = this.#emitAuthenticated({ type: kind === "reasoning" ? "reasoning-delta" : "delta",
        requestId: request.requestId, text: text.slice(offset, end) });
      if (!emission) {
        active.stoppedBy = "output-too-large";
        active.controller.abort(new Error("response frame limit exceeded"));
        throw new Error("response frame limit exceeded");
      }
      this.#renewGenerationIdle(active);
      await this.#awaitEmission(emission, active);
      offset = end;
    }
    active.outputBytes += bytes;
    if (kind === "reasoning") active.reasoningCharacters += text.length;
    else active.text += text;
  }

  async #requestWitness(request: GenerateRequest, active: ActiveRun, invocation: number, receiptCount: number) {
    if (!request.criticalStateExpectation || this.#active !== active || active.stoppedBy || active.settling
      || active.contextSettled || this.#rejected || !Number.isSafeInteger(invocation)
      || invocation !== active.witnessInvocation + 1 || invocation > MAXIMUM_CRITICAL_STATE_INVOCATIONS
      || receiptCount !== request.criticalStateExpectation.receiptCount) {
      throw new NativeDiagnosticError("provider-critical-state-unverified");
    }
    active.witnessInvocation = invocation;
    const emission = this.#emitAuthenticated({ type: "request-witness", requestId: request.requestId,
      version: 1, stage: "transport-responded", invocation, receiptCount, copies: 1 });
    if (!emission) throw new NativeDiagnosticError("provider-critical-state-unverified");
    await this.#awaitEmission(emission, active);
  }

  async #routeDecision(request: GenerateRequest, active: ActiveRun, decision: NativeModelRouteDiagnostic) {
    if (this.#active !== active || active.settling || this.#rejected) return;
    const emission = this.#emitAuthenticated({ type: "model-route", requestId: request.requestId,
      path: decision.path, trigger: decision.trigger });
    if (emission) await this.#awaitEmission(emission, active);
  }

  async #invalidToolCall(request: GenerateRequest, active: ActiveRun, diagnostic: NativeInvalidToolCallDiagnostic) {
    if (this.#active !== active || active.stoppedBy || active.settling || this.#rejected ||
        active.invalidToolCallCount >= 3 ||
        !["invalid-json", "unknown-tool", "invalid-arguments"].includes(diagnostic.reason) ||
        typeof diagnostic.preview !== "string" ||
        !/^[\[\]{}:,"x .]{1,512}$/.test(diagnostic.preview)) return;
    active.invalidToolCallCount += 1;
    const emission = this.#emitAuthenticated({ type: "invalid-tool-call", requestId: request.requestId,
      reason: diagnostic.reason, preview: diagnostic.preview });
    if (emission) await this.#awaitEmission(emission, active);
  }

  async #awaitEmission(emission: Promise<void>, active: ActiveRun) {
    try {
      await emission;
    } catch {
      active.stoppedBy = "output-unavailable";
      active.controller.abort(new Error("runtime output unavailable"));
      this.#rejectSession();
      throw new Error("runtime output unavailable");
    }
  }

  #invalid(requestId: string) {
    this.#failure(requestId, "invalid-request", "Request does not match the runtime protocol.");
  }

  #failure(requestId: string, code: RuntimeFailureCode, message: string, provider?: NativeProviderFailureDetails) {
    const active = this.#active;
    // An invalid stream may contain a tool frame rejected before SDK delivery.
    // Never certify zero output when parsing or stream completeness is uncertain.
    const uncertainStream = ["provider-response-invalid", "provider-stream-disconnected", "provider-output-incomplete"].includes(code)
      || code.startsWith("tool-call-");
    const observed = active?.providerOutputObserved || (provider !== undefined && "reasoningTokens" in provider);
    const activity = active?.requestId === requestId && active.settling && (observed || !uncertainStream)
      ? { providerOutputObserved: observed } : {};
    const details = provider?.localNetworkEndpoint && activity.providerOutputObserved !== false
      ? { ...provider, localNetworkEndpoint: undefined } : provider;
    this.#emitAuthenticated({ type: "failure", requestId, code, message, ...details, ...activity });
  }

  #emitAuthenticated(payload: Record<string, unknown>) {
    if (!this.#sessionKey || !this.#sessionId || this.#rejected) return false;
    const encodedPayload = Buffer.from(JSON.stringify(payload)).toString("base64url");
    const sequence = this.#lastResponseSequence + 1;
    const output: RuntimeOutput = {
      ...baseOutput("response"),
      sessionId: this.#sessionId,
      sequence,
      payload: encodedPayload,
      mac: responseMac(this.#sessionKey, this.#sessionId, sequence, encodedPayload),
    };
    if (Buffer.byteLength(JSON.stringify(output), "utf8") > (this.#memoryGalaxy ? MEMORY_GALAXY_LIMITS.responseFrameBytes : this.#active?.workspaceEnabled || this.#active?.usesGenerationIdleTimeout ? RUNTIME_LIMITS.maxResponseFrameBytes : RUNTIME_LIMITS.maxGeneralResponseFrameBytes)) {
      return false;
    }
    this.#lastResponseSequence = sequence;
    return Promise.resolve(this.#emit(output));
  }

  #rejectHandshake(
    code: RuntimeFailureCode,
    message: string,
    extra: Record<string, unknown> = {},
  ) {
    this.#emit({ ...baseOutput("handshake-failure"), code, message, ...extra });
    this.#rejected = true;
    this.#eraseSecrets();
  }

  #rejectSession() {
    this.#memoryGalaxy?.close();
    this.#rejected = true;
    this.#eraseSecrets();
    if (this.#active) {
      this.#active.stoppedBy ??= "cancelled";
      this.#active.controller.abort(new Error("authenticated channel rejected"));
    }
  }

  #eraseSecrets() {
    this.#bootstrapSecret?.fill(0);
    this.#sessionKey?.fill(0);
    this.#bootstrapSecret = null;
    this.#sessionKey = null;
    this.#sessionId = null;
  }
}
