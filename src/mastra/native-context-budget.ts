/**
 * Pure accounting for the complete serialized local provider request.
 * Byte-ratio estimates are not tokenizer bounds. Local callers opt in only when
 * the authenticated bundled runtime advertises this exact accounting contract.
 */
import { types } from "node:util";
import { nativeLiteLLMQwenFamily } from "./native-qwen-model-family";
import { CHAT_ATTACHMENT_LIMITS } from "../lib/chat-attachment-types";

export const MAX_BODY_BYTES = 8 * 1024 * 1024; // 8 MiB = 8,388,608 UTF-8 bytes
export const MIN_CAPACITY_TOKENS = 1_000;
export const MAX_CAPACITY_TOKENS = 2_000_000;
export const MIN_OUTPUT_RESERVE_TOKENS = 64;
export const MAX_LEGACY_OUTPUT_RESERVE_TOKENS = 8_192;
export const MAX_OUTPUT_RESERVE_TOKENS = 32_768;
export const MIN_SAFETY_MARGIN_TOKENS = 128;
export const SAFETY_MARGIN_RATIO = 0.05;
export const WORKING_TARGET_RATIO = 0.8;
export const BYTES_PER_TOKEN_ESTIMATE = 4;
export type NativeWireEstimateRatio = 3 | 4;
export function nativeWireEstimateRatio(provider: { kind: string; modelId: string }): NativeWireEstimateRatio {
  return nativeLiteLLMQwenFamily(provider) !== undefined ? 3 : 4;
}
export const EXPECTED_POLICY_VERSION = 1;
export const EXPECTED_ACCOUNTING_POLICY = "estimated-openai-compatible-body-v1" as const;

const IMAGE_VISION_TOKEN_ESTIMATE = 4_096;
const MAX_IMAGE_BASE64_BYTES = Math.ceil(CHAT_ATTACHMENT_LIMITS.maxImageBytes / 3) * 4;
const IMAGE_DATA_URL = /^data:image\/(?:png|jpeg|gif|webp);base64,([A-Za-z0-9+/]+={0,2})$/;
const ESTIMATE_SCOPE = "Covers messages, system instructions, tools, schemas, and framing. Each bounded inline image is estimated at 4,096 vision tokens in place of its base64 payload. This is an estimate, not a tokenizer bound.";
export const ESTIMATE_EXPLANATION = `ESTIMATE: ceil(UTF-8 text and metadata byte length / 4). ${ESTIMATE_SCOPE}`;
const QWEN_ESTIMATE_EXPLANATION = `ESTIMATE: ceil(UTF-8 text and metadata byte length / 3) for the configured LiteLLM Qwen routes. ${ESTIMATE_SCOPE}`;

export type CapacityProvenance = "manual" | "advertised" | "fallback";
export type AccountingPolicy = "estimated-openai-compatible-body-v1";

export interface ContextBudgetPolicy {
  readonly version: 1;
  readonly capacityTokens: number;
  readonly capacityProvenance: CapacityProvenance;
  readonly outputReserveTokens: number;
  readonly accountingPolicy: AccountingPolicy;
}

export type BodyAccountingErrorCode =
  | "BODY_TOO_LARGE"
  | "INVALID_BODY_TYPE"
  | "INVALID_JSON"
  | "INVALID_BODY_OBJECT"
  | "INVALID_MESSAGES"
  | "OUTPUT_RESERVE_MISSING"
  | "OUTPUT_RESERVE_INCONSISTENT"
  | "INVALID_POLICY";

export class BodyAccountingError extends Error {
  readonly code: BodyAccountingErrorCode;

  constructor(message: string, code: BodyAccountingErrorCode) {
    super(message);
    this.name = "BodyAccountingError";
    this.code = code;
    Object.setPrototypeOf(this, new.target.prototype);
  }
}

export interface BodyAccountingResult {
  /** True iff totalCommittedTokens <= capacityTokens */
  readonly isAdmitted: boolean;
  /** Pinned total context window capacity in tokens (1,000..2,000,000) */
  readonly capacityTokens: number;
  /** Pinned output token reservation (64..32,768) strictly matching body output limits */
  readonly outputReserveTokens: number;
  /** Residual safety margin: max(128, ceil(capacityTokens * 0.05)) */
  readonly safetyMarginTokens: number;
  /** Heuristic estimate of full serialized provider body input at the selected internal ratio. */
  readonly estimatedInputTokens: number;
  /** Sum of estimatedInputTokens + outputReserveTokens + safetyMarginTokens */
  readonly totalCommittedTokens: number;
  /** capacityTokens - totalCommittedTokens (strictly negative if admission fails) */
  readonly remainingAllowanceTokens: number;
  /** Working target for input headroom: max(0, floor((capacity - outputReserve - safetyMargin) * 0.8)) */
  readonly workingTargetTokens: number;
  /** Exact byte length of the serialized body in UTF-8 */
  readonly inputByteLength: number;
  /** The validated frozen snapshot of the policy */
  readonly policy: Readonly<ContextBudgetPolicy>;
  /** Explicit estimate label: this is a heuristic estimate, NEVER a tokenizer bound */
  readonly isEstimate: true;
  /** Explicitly false: this heuristic is NOT an authoritative tokenizer upper/lower bound */
  readonly isTokenizerBound: false;
  /** The accounting policy identifier */
  readonly accountingPolicy: "estimated-openai-compatible-body-v1";
  /** Human-readable explanation of estimate semantics and inclusion */
  readonly estimateExplanation: string;
}

const EXPECTED_POLICY_KEYS = new Set([
  "version",
  "capacityTokens",
  "capacityProvenance",
  "outputReserveTokens",
  "accountingPolicy",
]);

/**
 * Validates that an unknown input strictly adheres to ContextBudgetPolicy,
 * defensing against Proxy traps, accessors, prototype pollution, symbols, and extra keys.
 * Snapshots the 5 validated values once into an immutable frozen object.
 */
export function snapshotAndValidatePolicy(policy: unknown): ContextBudgetPolicy {
  // 1. Proxy check without invoking traps
  if (types.isProxy(policy)) {
    throw new BodyAccountingError("Context budget policy is invalid.", "INVALID_POLICY");
  }

  // 2. Object and prototype check
  if (policy === null || typeof policy !== "object" || Array.isArray(policy)) {
    throw new BodyAccountingError("Context budget policy must be a non-null object.", "INVALID_POLICY");
  }

  const proto = Object.getPrototypeOf(policy);
  if (proto !== Object.prototype && proto !== null) {
    throw new BodyAccountingError("Context budget policy must have a plain object prototype.", "INVALID_POLICY");
  }

  // 3. Reject Symbol properties
  if (Object.getOwnPropertySymbols(policy).length > 0) {
    throw new BodyAccountingError("Context budget policy must not contain symbol properties.", "INVALID_POLICY");
  }

  // 4. Inspect descriptors without invoking accessors
  const descriptors = Object.getOwnPropertyDescriptors(policy);
  const ownKeys = Object.keys(descriptors);

  if (ownKeys.length !== EXPECTED_POLICY_KEYS.size) {
    throw new BodyAccountingError("Context budget policy contains an invalid number of properties.", "INVALID_POLICY");
  }

  for (const key of ownKeys) {
    if (!EXPECTED_POLICY_KEYS.has(key)) {
      throw new BodyAccountingError("Context budget policy contains unknown properties.", "INVALID_POLICY");
    }

    const descriptor = descriptors[key];
    // Must be a plain data property, not an accessor (no get/set)
    if (!Object.hasOwn(descriptor, "value")) {
      throw new BodyAccountingError("Context budget policy must not contain accessor properties.", "INVALID_POLICY");
    }

    // Must be enumerable
    if (!descriptor.enumerable) {
      throw new BodyAccountingError("Context budget policy properties must be enumerable.", "INVALID_POLICY");
    }
  }

  // 5. Read safe data values once
  const version = descriptors.version.value;
  const capacityTokens = descriptors.capacityTokens.value;
  const capacityProvenance = descriptors.capacityProvenance.value;
  const outputReserveTokens = descriptors.outputReserveTokens.value;
  const accountingPolicy = descriptors.accountingPolicy.value;

  // 6. Validate extracted values with fixed error messages (never echo untrusted values)
  if (version !== EXPECTED_POLICY_VERSION) {
    throw new BodyAccountingError("Context budget policy version is invalid.", "INVALID_POLICY");
  }

  if (accountingPolicy !== EXPECTED_ACCOUNTING_POLICY) {
    throw new BodyAccountingError("Context budget policy accountingPolicy is invalid.", "INVALID_POLICY");
  }

  if (
    capacityProvenance !== "manual" &&
    capacityProvenance !== "advertised" &&
    capacityProvenance !== "fallback"
  ) {
    throw new BodyAccountingError("Context budget policy capacityProvenance is invalid.", "INVALID_POLICY");
  }

  if (
    typeof capacityTokens !== "number" ||
    !Number.isSafeInteger(capacityTokens) ||
    capacityTokens < MIN_CAPACITY_TOKENS ||
    capacityTokens > MAX_CAPACITY_TOKENS
  ) {
    throw new BodyAccountingError("Context budget policy capacityTokens is out of range or not an integer.", "INVALID_POLICY");
  }

  if (
    typeof outputReserveTokens !== "number" ||
    !Number.isSafeInteger(outputReserveTokens) ||
    outputReserveTokens < MIN_OUTPUT_RESERVE_TOKENS ||
    outputReserveTokens > MAX_OUTPUT_RESERVE_TOKENS
  ) {
    throw new BodyAccountingError("Context budget policy outputReserveTokens is out of range or not an integer.", "INVALID_POLICY");
  }

  if (outputReserveTokens >= capacityTokens) {
    throw new BodyAccountingError("Context budget policy outputReserveTokens must be strictly less than capacityTokens.", "INVALID_POLICY");
  }
  const framingReserve = Math.min(2_048, Math.max(128, Math.floor(capacityTokens / 8)));
  const safetyMargin = Math.max(MIN_SAFETY_MARGIN_TOKENS, Math.ceil(capacityTokens / 20));
  if (outputReserveTokens > MAX_LEGACY_OUTPUT_RESERVE_TOKENS &&
      (capacityProvenance === "fallback" || outputReserveTokens + framingReserve + safetyMargin + 256 > capacityTokens)) {
    throw new BodyAccountingError("The context must leave room for input after the larger reply reserve.", "INVALID_POLICY");
  }

  // 7. Return frozen snapshot
  return Object.freeze({
    version,
    capacityTokens,
    capacityProvenance,
    outputReserveTokens,
    accountingPolicy,
  });
}

/**
 * Validates that an unknown object adheres to the strict ContextBudgetPolicy contract.
 * Throws BodyAccountingError with code INVALID_POLICY if any constraint is violated.
 */
export function validateContextBudgetPolicy(policy: unknown): asserts policy is ContextBudgetPolicy {
  snapshotAndValidatePolicy(policy);
}

function estimatedProviderInputTokens(messages: readonly unknown[], byteLength: number, ratio: NativeWireEstimateRatio): number {
  let textBytes = byteLength;
  let visionTokens = 0;
  for (const item of messages) {
    const message = item as { role?: unknown; content?: unknown } | null;
    if (message?.role !== "user" || !Array.isArray(message.content)) continue;
    for (const item of message.content as unknown[]) {
      const part = item as { type?: unknown; image_url?: { url?: unknown } } | null;
      if (part?.type !== "image_url") continue;
      const url = part.image_url?.url;
      if (typeof url !== "string" || url.length > MAX_IMAGE_BASE64_BYTES + 24) continue;
      const payload = IMAGE_DATA_URL.exec(url)?.[1];
      if (!payload || payload.length > MAX_IMAGE_BASE64_BYTES || payload.length % 4 !== 0) continue;
      textBytes -= payload.length;
      visionTokens += IMAGE_VISION_TOKEN_ESTIMATE;
    }
  }
  return Math.ceil(textBytes / ratio) + visionTokens;
}

/** Diagnose only the newest user payload. System instructions, tools, history,
 * receipts and envelope framing cannot cause this narrower failure. The same
 * escaped-text and vision estimate is used by final whole-body admission. */
export function newestUserContentExceedsBudget(message: Readonly<Record<string, unknown>>,
  policy: ContextBudgetPolicy, ratio: NativeWireEstimateRatio): boolean {
  const usableInput = policy.capacityTokens - policy.outputReserveTokens
    - Math.max(MIN_SAFETY_MARGIN_TOKENS, Math.ceil(policy.capacityTokens * SAFETY_MARGIN_RATIO));
  return message.role === "user" && estimatedProviderInputTokens([message],
    Buffer.byteLength(JSON.stringify(message.content), "utf8"), ratio) > usableInput;
}

/**
 * Pure function accounting for serialized OpenAI-compatible provider body against a pinned policy.
 *
 * Validates request body invariants (JSON structure, own non-empty messages array, <= 8 MiB, own max_tokens),
 * estimates text and metadata from UTF-8 byte length at the selected ratio,
 * charges bounded image parts separately for vision input,
 * and calculates residual safety margin, total committed tokens, admission decision, and working target.
 *
 * Never modifies input body or policy. Performs zero I/O. Never truncates content or reduces output reservation.
 * Diagnostics never leak JSON.parse error details, raw body, policy values, or untrusted strings.
 */
export function accountSerializedProviderBody(
  body: string,
  policy: ContextBudgetPolicy,
  ratio: NativeWireEstimateRatio = BYTES_PER_TOKEN_ESTIMATE,
): BodyAccountingResult {
  if (ratio !== 3 && ratio !== 4) throw new BodyAccountingError("Provider byte estimate ratio is invalid.", "INVALID_POLICY");
  // 1. Validate and snapshot policy (immune to proxy traps, mutable getters, prototype pollution)
  const policySnapshot = snapshotAndValidatePolicy(policy);

  // 2. Validate body type and UTF-8 size bound (<= 8 MiB)
  if (typeof body !== "string") {
    throw new BodyAccountingError("Serialized provider body must be a string.", "INVALID_BODY_TYPE");
  }

  const inputByteLength = Buffer.byteLength(body, "utf8");
  if (inputByteLength > MAX_BODY_BYTES) {
    throw new BodyAccountingError(
      `Serialized provider body exceeds maximum allowed size of ${MAX_BODY_BYTES} bytes (actual: ${inputByteLength} bytes).`,
      "BODY_TOO_LARGE",
    );
  }

  // 3. Parse JSON - NEVER include error.message as modern Node embeds string snippets
  let parsed: unknown;
  try {
    parsed = JSON.parse(body);
  } catch {
    throw new BodyAccountingError(
      "Failed to parse serialized provider body as JSON.",
      "INVALID_JSON",
    );
  }

  // 4. Validate parsed JSON object shape
  if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw new BodyAccountingError(
      "Parsed provider body must be a plain JSON object.",
      "INVALID_BODY_OBJECT",
    );
  }

  const proto = Object.getPrototypeOf(parsed);
  if (proto !== Object.prototype && proto !== null) {
    throw new BodyAccountingError(
      "Parsed provider body must have a plain object prototype.",
      "INVALID_BODY_OBJECT",
    );
  }

  const parsedObj = parsed as Record<string, unknown>;

  // 5. Require OWN messages array: never use `in`, inherited properties cannot provide accounting authority
  const messagesDesc = Object.getOwnPropertyDescriptor(parsedObj, "messages");
  if (
    !messagesDesc ||
    !Object.hasOwn(messagesDesc, "value") ||
    !Array.isArray(messagesDesc.value) ||
    messagesDesc.value.length === 0
  ) {
    throw new BodyAccountingError(
      "Parsed provider body must have a non-empty messages array.",
      "INVALID_MESSAGES",
    );
  }

  // 6. Inspect installed adapter output shape for @ai-sdk/openai-compatible 2.0.62:
  // (a) Reject any max_completion_tokens field (do not invent parity with an unused adapter).
  if (Object.hasOwn(parsedObj, "max_completion_tokens")) {
    throw new BodyAccountingError(
      "Provider body contains invalid max_completion_tokens field for this adapter policy.",
      "OUTPUT_RESERVE_INCONSISTENT",
    );
  }

  // (b) Require OWN max_tokens data property strictly equal to policySnapshot.outputReserveTokens.
  // (c) Never use `in` or coercion: hostile parsed outputs like { toString: null, valueOf: null }
  //     must cleanly throw typed OUTPUT_RESERVE_INCONSISTENT without TypeError or coercion.
  const maxTokensDesc = Object.getOwnPropertyDescriptor(parsedObj, "max_tokens");
  if (
    !maxTokensDesc ||
    !Object.hasOwn(maxTokensDesc, "value")
  ) {
    throw new BodyAccountingError(
      "Provider body does not specify output token limit.",
      "OUTPUT_RESERVE_MISSING",
    );
  }

  const mt = maxTokensDesc.value;
  if (typeof mt !== "number" || !Number.isSafeInteger(mt) || mt !== policySnapshot.outputReserveTokens) {
    throw new BodyAccountingError(
      "Provider body output limit is inconsistent with policy output reserve.",
      "OUTPUT_RESERVE_INCONSISTENT",
    );
  }

  // 7. Context Accounting Calculations (settled pure formulas)
  const estimatedInputTokens = estimatedProviderInputTokens(messagesDesc.value, inputByteLength, ratio);

  const safetyMarginTokens = Math.max(
    MIN_SAFETY_MARGIN_TOKENS,
    Math.ceil(policySnapshot.capacityTokens * SAFETY_MARGIN_RATIO),
  );

  const totalCommittedTokens = estimatedInputTokens + policySnapshot.outputReserveTokens + safetyMarginTokens;

  const isAdmitted = totalCommittedTokens <= policySnapshot.capacityTokens;

  const remainingAllowanceTokens = policySnapshot.capacityTokens - totalCommittedTokens;

  const headroomBeforeInput = policySnapshot.capacityTokens - policySnapshot.outputReserveTokens - safetyMarginTokens;
  const workingTargetTokens = Math.max(0, Math.floor(headroomBeforeInput * WORKING_TARGET_RATIO));

  return Object.freeze({
    isAdmitted,
    capacityTokens: policySnapshot.capacityTokens,
    outputReserveTokens: policySnapshot.outputReserveTokens,
    safetyMarginTokens,
    estimatedInputTokens,
    totalCommittedTokens,
    remainingAllowanceTokens,
    workingTargetTokens,
    inputByteLength,
    policy: policySnapshot,
    isEstimate: true as const,
    isTokenizerBound: false as const,
    accountingPolicy: EXPECTED_ACCOUNTING_POLICY,
    estimateExplanation: ratio === 3 ? QWEN_ESTIMATE_EXPLANATION : ESTIMATE_EXPLANATION,
  });
}
