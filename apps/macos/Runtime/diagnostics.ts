import { NativeTurnOutputBudgetError } from "../../../src/mastra/native-turn-output-budget";
import { NativeCriticalStateWitnessError } from "../../../src/mastra/native-critical-state-witness";
import { NativeContextError } from "../../../src/mastra/native-context-cycles";
import { NativeProviderStreamDisconnectedError } from "../../../src/mastra/native-reasoning-response";
import { isNativeModelCertificateCode, NativePreRequestConnectionError } from "../../../src/mastra/native-away-transport";
import { NativeToolsUnsupportedError } from "../../../src/mastra/native-compatible-tools";
import { NativeOllamaMemoryError } from "../../../src/mastra/native-ollama-chat";
/** Fixed diagnostics only. Provider messages, bodies, URLs, headers and request
 * objects never enter IPC or the native UI through this boundary. */
export const NATIVE_FAILURE_MESSAGES = Object.freeze({
  "provider-tool-invalid-streak": "Fusion stopped this turn after the model sent 3 invalid tool calls.",
  "provider-output-budget-exhausted": "This generation’s output allowance is exhausted. Further model calls stopped; review any recorded actions before continuing.",
  "provider-output-budget-overrun": "The model server reported output beyond its reserved allowance. Further model calls stopped; review any recorded actions before continuing.",
  "provider-authentication": "The model server refused authentication. Check the API key and model access in Models settings.",
  "provider-request-rejected": "The model server rejected the request. Check the selected model and its support for the requested tools or images.",
  "provider-context-exceeded": "The request exceeded this model's context window. Reduce the prompt or attached context, or increase the model's configured context limit.",
  "provider-model-memory-exceeded": "Ollama could not load the model at this context size because there is not enough memory. Try a smaller limit in Model limits.",
  "provider-newest-input-too-large": "Your newest message and attachments are too large for this model’s input budget. Shorten them and try again. Your chat history is kept.",
  "provider-model-unavailable": "The model or chat endpoint was not found. Check the model ID and server address in Models settings.",
  "provider-rate-limited": "The model server is busy or rate limited. Wait briefly and try again.",
  "provider-unavailable": "The model server returned a server error. Check the server and try again.",
  "provider-unreachable": "Fusion could not connect to the model server. Check the server address and network connection.",
  "provider-connection-failed-before-request": "Fusion could not connect to the model server. Your message was not sent. Try again when the server is ready.",
  "provider-tailscale-disconnected": "Tailscale isn't connected. Turn on Tailscale on this Mac, then try again. Nothing was sent.",
  "provider-secure-connection": "The secure connection to the model server failed. Check its certificate and HTTPS configuration.",
  "provider-response-invalid": "The model server returned an unsupported or invalid response. Check OpenAI-compatible streaming and tool calling on the server.",
  "provider-error-envelope": "The model server returned an error instead of a response stream. Check the model server and try again.",
  "browser-open-not-called": "The model did not open the requested page. Try again or open it yourself in the browser.",
  "provider-repeating-response": "The model repeated its reply. Fusion stopped the turn and kept the response so far.",
  "provider-empty-reply": "The model stopped without an answer or tool call. Retry or check that the server returns OpenAI-compatible chat content.",
  "provider-reasoning-only": "The model sent reasoning but no answer. Retry with a larger output limit or adjust the model's thinking settings.",
  "provider-output-incomplete": "The reply hit the length limit. Any answer received so far is kept.",
  "provider-stream-disconnected": "The connection to the model server dropped before the reply finished. Any answer received so far is kept.",
  "tool-call-invalid": "The model returned an invalid or incomplete tool request. Check tool-calling support for the selected model and try again.",
  "workspace-call-budget-exhausted": "The model used every permitted workspace action for this run. Review recorded activity, then resume the Local Worker task.",
  "tool-call-identity-invalid": "The model returned a workspace tool call without a valid granted tool identity.",
  "tool-call-arguments-invalid": "The model returned invalid arguments for a granted workspace tool.",
  "provider-tool-schema-rejected": "The model server rejected the workspace tool schemas. Check model support for function declarations.",
  "provider-tool-choice-rejected": "The model server rejected tool choice or parallel tool call settings. Check OpenAI-compatible tool calling support.",
  "provider-tools-unsupported": "This server doesn't support tools. Turn on tool calling or use chat only.",
  "provider-prompt-rejected": "The model server rejected the prompt or instructions. Check message formatting for this model.",
  "provider-critical-state-unverified": "The critical tool history could not be verified in the outgoing model request. Generation stopped before a result was accepted.",
  "provider-tool-use-unavailable": "The model completed this Local Worker task without using a granted workspace tool.",
  "provider-failure": "The local model provider could not complete this request.",
});

export type NativeFailureCode = keyof typeof NATIVE_FAILURE_MESSAGES;

export type NativeInvalidToolCallDiagnostic = {
  readonly reason: "invalid-json" | "unknown-tool" | "invalid-arguments";
  readonly preview: string;
};

/** Retain the shape of even truncated JSON without retaining any names or values. */
export function invalidToolArgumentPreview(input: string): string {
  let preview = "";
  let quoted = false;
  let bare = false;
  for (let index = 0; index < input.length && preview.length < 512; index++) {
    const character = input[index];
    if (quoted) {
      if (character === "\\") index++;
      else if (character === '"') { preview += '"'; quoted = false; }
    } else if (character === '"') {
      preview += '"x';
      quoted = true;
      bare = false;
    } else if ("[]{}:,".includes(character)) {
      preview += character;
      bare = false;
    } else if (/\s/.test(character)) {
      if (preview && !preview.endsWith(" ")) preview += " ";
      bare = false;
    } else if (!bare) {
      preview += "x";
      bare = true;
    }
  }
  return preview.trim().slice(0, 512) || "x";
}

type ReasoningStop = { tokens: number; estimated: boolean };

export class NativeDiagnosticError extends Error {
  readonly code: NativeFailureCode;
  readonly reasoningStop?: ReasoningStop;
  constructor(code: NativeFailureCode, reasoningStop?: ReasoningStop) {
    super(NATIVE_FAILURE_MESSAGES[code]);
    this.code = code;
    this.name = "NativeDiagnosticError";
    this.reasoningStop = reasoningStop;
  }
}

const connectionCodes = new Set(["ECONNREFUSED", "ECONNRESET", "ENETUNREACH", "ENETDOWN", "EHOSTUNREACH", "EHOSTDOWN", "EADDRNOTAVAIL", "ENOTFOUND", "EAI_AGAIN", "ETIMEDOUT", "EACCES", "EPERM", "UND_ERR_CONNECT_TIMEOUT", "UND_ERR_SOCKET"]);
const contextOverflowCodes = new Set([
  "context_length_exceeded",
  "context_window_exceeded",
  "max_context_length_exceeded",
  "prompt_too_long",
  "input_too_long",
  "ContextWindowExceededError",
]);
const gatewayContextGuard = "Context length exceeded: the context guard cannot safely fit ";
const gatewayContextPrefixes = ["", "litellm.BadRequestError: ", "litellm.ContextWindowExceededError: ",
  "litellm.ContextWindowExceededError: litellm.BadRequestError: "];
const streamedProviderCodes = new Map<string, NativeFailureCode>([
  ...[...contextOverflowCodes].map((value) => [value, "provider-context-exceeded"] as const),
  ["authentication_error", "provider-authentication"],
  ["invalid_request_error", "provider-request-rejected"],
  ["rate_limit_exceeded", "provider-rate-limited"],
  ["model_not_found", "provider-model-unavailable"],
  ["internal_server_error", "provider-unavailable"],
  // LiteLLM and other OpenAI-compatible streams also use this OpenAI error code.
  ["server_error", "provider-unavailable"],
]);

function field(value: object, key: string): unknown {
  try { return Object.getOwnPropertyDescriptor(value, key)?.value; }
  catch { return undefined; }
}

function isContextOverflowCode(value: unknown): boolean {
  return typeof value === "string" && value.length <= 64 && contextOverflowCodes.has(value);
}

function hasOwnContextCode(obj: object): boolean {
  if (isContextOverflowCode(field(obj, "code")) || isContextOverflowCode(field(obj, "type"))) return true;
  const data = field(obj, "data");
  if (data !== null && typeof data === "object") {
    if (isContextOverflowCode(field(data, "code")) || isContextOverflowCode(field(data, "type"))) return true;
    const inner = field(data, "error");
    if (inner !== null && typeof inner === "object") {
      if (isContextOverflowCode(field(inner, "code")) || isContextOverflowCode(field(inner, "type"))) return true;
    }
  }
  const err = field(obj, "error");
  if (err !== null && typeof err === "object") {
    if (isContextOverflowCode(field(err, "code")) || isContextOverflowCode(field(err, "type"))) return true;
  }
  return false;
}

/** The deployed proxy serializes its semantic context code as the HTTP status
 * string. Recognize only that exact typed envelope and its fixed guard prefix. */
function hasGatewayContextGuard(obj: object, status: 400 | 422): boolean {
  const data = field(obj, "data");
  if (data === null || typeof data !== "object") return false;
  const error = field(data, "error");
  if (error === null || typeof error !== "object") return false;
  if (field(error, "type") !== "invalid_request_error" || field(error, "param") !== "messages"
    || field(error, "code") !== String(status)) return false;
  const message = field(error, "message");
  return typeof message === "string" && message.length <= 2048
    && gatewayContextPrefixes.some(prefix => message.startsWith(prefix + gatewayContextGuard));
}

function streamedProviderCode(value: unknown): NativeFailureCode | undefined {
  if (typeof value !== "string" || value.length > 64) return undefined;
  return streamedProviderCodes.get(value);
}

/** OpenAI-compatible SSE errors arrive without an HTTP status. Inspect only
 * fixed structural fields emitted by the adapter; provider messages stay out. */
function ownStreamFailureCode(obj: object): NativeFailureCode | undefined {
  const categories = new Set([
    streamedProviderCode(field(obj, "code")),
    streamedProviderCode(field(obj, "type")),
  ].filter((value): value is NativeFailureCode => value !== undefined));
  // A specific context code can accompany the generic invalid-request type.
  if (categories.has("provider-context-exceeded")
    && (categories.size === 1
      || (categories.size === 2 && categories.has("provider-request-rejected")))) {
    return "provider-context-exceeded";
  }
  return categories.size === 1 ? [...categories][0] : undefined;
}

/** Mastra 1.85 emits these fixed structural fields when an HTTP 200 stream
 * ends without an answer. Its message and raw finish reason are untrusted. */
function mastraSyntheticStreamCode(obj: object): NativeFailureCode | undefined {
  if (field(obj, "id") !== "AGENT_STREAM_ERROR" || field(obj, "domain") !== "AGENT") return undefined;
  const details = field(obj, "details");
  if (details === null || typeof details !== "object" || typeof field(details, "runId") !== "string") return undefined;
  const category = field(obj, "category");
  if (category === "USER" && field(details, "finishReason") === "length") return "provider-output-incomplete";
  if (category === "SYSTEM" && field(details, "finishReason") === undefined) return "provider-response-invalid";
  return undefined;
}

function chainHasContextCode(error: unknown): boolean {
  let curr = error;
  const visited = new Set<unknown>();
  for (let depth = 0; depth < 6 && curr !== null && typeof curr === "object" && !visited.has(curr); depth++) {
    visited.add(curr);
    if (hasOwnContextCode(curr)) return true;
    curr = field(curr, "cause") ?? field(curr, "lastError");
  }
  return false;
}

function chainHasStructuralRejectionCode(error: unknown): NativeFailureCode | undefined {
  let curr = error;
  const visited = new Set<unknown>();
  for (let depth = 0; depth < 6 && curr !== null && typeof curr === "object" && !visited.has(curr); depth++) {
    visited.add(curr);
    const data = field(curr, "data");
    const dataError = data !== null && typeof data === "object" ? field(data, "error") : undefined;
    const param = (dataError !== null && typeof dataError === "object" ? field(dataError, "param") : undefined) ?? field(curr, "param");
    if (typeof param === "string") {
      if (param === "tools" || param.startsWith("tools[") || param.startsWith("functions[")) {
        return "provider-tool-schema-rejected";
      }
      if (param === "tool_choice" || param === "parallel_tool_calls") {
        return "provider-tool-choice-rejected";
      }
      if (param === "messages" || param === "prompt") {
        return "provider-prompt-rejected";
      }
    }
    const candidates = [
      field(curr, "code"),
      field(curr, "type"),
      dataError !== null && typeof dataError === "object" ? field(dataError, "code") : undefined,
      dataError !== null && typeof dataError === "object" ? field(dataError, "type") : undefined,
    ];
    for (const val of candidates) {
      if (typeof val === "string") {
        if (val === "invalid_tool_schema" || val === "tools_not_supported") {
          return "provider-tool-schema-rejected";
        }
        if (val === "unsupported_tool_choice" || val === "invalid_tool_choice") {
          return "provider-tool-choice-rejected";
        }
        if (val === "invalid_prompt" || val === "messages_rejected") {
          return "provider-prompt-rejected";
        }
      }
    }
    curr = field(curr, "cause") ?? field(curr, "lastError");
  }
  return undefined;
}

export type NativeProviderFailureDetails = ({ httpStatus: number; providerCode?: string; retryAfterSeconds?: number }
  | { providerCode: string }
  | { reasoningTokens: number; reasoningTokensEstimated?: true; providerCode?: never }
  | { transportCode: string; providerCode?: never }) & {
    errorBodyType?: "empty" | "json" | "html" | "text"; transportCode?: string; localNetworkEndpoint?: true;
  };

function safeErrorBodyType(error: object): "empty" | "json" | "html" | "text" | undefined {
  const body = field(error, "responseBody");
  if (typeof body !== "string") return undefined;
  if (body.length === 0) return "empty";
  const prefix = body.slice(0, 256).trimStart();
  if (prefix.startsWith("{") || prefix.startsWith("[")) return "json";
  if (/^<(?:!doctype\s+html|html)(?:\s|>)/i.test(prefix)) return "html";
  return "text";
}

function safeRetryAfterSeconds(error: object): number | undefined {
  const headers = field(error, "responseHeaders");
  if (headers === null || typeof headers !== "object") return undefined;
  const raw = field(headers, "retry-after");
  if (typeof raw !== "string" || raw.length > 64) return undefined;
  const value = raw.trim();
  if (/^[0-9]{1,5}$/.test(value)) {
    const seconds = Number(value);
    return seconds <= 86_400 ? seconds : undefined;
  }
  if (!/^(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun), [0-9]{2} (?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) [0-9]{4} [0-9]{2}:[0-9]{2}:[0-9]{2} GMT$/.test(value)) return undefined;
  const timestamp = Date.parse(value);
  if (!Number.isFinite(timestamp) || new Date(timestamp).toUTCString() !== value) return undefined;
  const seconds = Math.max(0, Math.ceil((timestamp - Date.now()) / 1000));
  return seconds <= 86_400 ? seconds : undefined;
}

function safeProviderCode(obj: object, status: number): string | undefined {
  const data = field(obj, "data");
  const body = data !== null && typeof data === "object" ? field(data, "error") : undefined;
  const direct = field(obj, "error");
  const candidates = [body, direct, data, obj];
  for (const item of candidates) {
    if (item === null || typeof item !== "object") continue;
    for (const key of ["code", "type"]) {
      const value = field(item, key);
      if (typeof value === "string" && (value === String(status) || streamedProviderCodes.has(value))) return value;
    }
  }
  return undefined;
}

/** Inspect only bounded, documented error fields; never stringify an error. */
export function nativeFailureDiagnostic(error: unknown): { code: NativeFailureCode; message: string; provider?: NativeProviderFailureDetails } {
  let current = error;
  let code: NativeFailureCode = "provider-failure";
  let transportDetail: string | undefined;
  let observedHTTPStatus = false;
  let provider: NativeProviderFailureDetails | undefined;
  let reasoningDetail = "";
  const seen = new Set<unknown>();
  for (let depth = 0; depth < 6 && current !== null && typeof current === "object" && !seen.has(current); depth++) {
    seen.add(current);
    if (current instanceof NativeTurnOutputBudgetError) { code = current.code === "overrun" ? "provider-output-budget-overrun" : "provider-output-budget-exhausted"; break; }
    if (current instanceof NativeCriticalStateWitnessError) { code = "provider-critical-state-unverified"; break; }
    if (current instanceof NativeToolsUnsupportedError) { code = "provider-tools-unsupported"; break; }
    if (current instanceof NativeOllamaMemoryError) { return { code: "provider-model-memory-exceeded", message: current.message }; }
    if (current instanceof NativeContextError && current.code === "newest-input-too-large") { code = "provider-newest-input-too-large"; break; }
    if (current instanceof NativeProviderStreamDisconnectedError) { code = "provider-stream-disconnected"; break; }
    if (current instanceof NativePreRequestConnectionError) {
      code = current.beforeFirstRequest ? "provider-connection-failed-before-request" : "provider-unreachable";
      if (current.reachabilityCode) {
        transportDetail = current.reachabilityCode;
        provider = { transportCode: transportDetail,
          ...(current.beforeFirstRequest && current.localNetworkEndpoint ? { localNetworkEndpoint: true } : {}) };
      }
      break;
    }
    if (current instanceof NativeDiagnosticError) {
      code = current.code;
      const stop = current.reasoningStop;
      if (code === "provider-output-incomplete" && stop && Number.isSafeInteger(stop.tokens)
          && stop.tokens > 0 && stop.tokens <= 65_536 && typeof stop.estimated === "boolean") {
        provider = { reasoningTokens: stop.tokens, ...(stop.estimated ? { reasoningTokensEstimated: true } : {}) };
        reasoningDetail = ` Stopped after ${stop.estimated ? "about " : ""}${stop.tokens} reasoning tokens.`;
      }
      break;
    }
    const status = field(current, "statusCode");
    if (typeof status === "number" && Number.isInteger(status)) {
      observedHTTPStatus ||= status >= 100 && status <= 599;
      if (status === 401 || status === 403) code = "provider-authentication";
      else if (status === 404 || status === 405) code = "provider-model-unavailable";
      else if (status === 429) code = "provider-rate-limited";
      else if (status >= 500 && status <= 599) code = "provider-unavailable";
      else if (status === 413) code = "provider-context-exceeded";
      else if (status === 400 || status === 422) {
        if (chainHasContextCode(error) || hasGatewayContextGuard(current, status)) {
          code = "provider-context-exceeded";
        } else {
          code = chainHasStructuralRejectionCode(error) ?? "provider-request-rejected";
        }
      } else if (status >= 400 && status <= 499) code = "provider-request-rejected";
      if (code !== "provider-failure") {
        const providerCode = safeProviderCode(current, status);
        const retryAfterSeconds = status === 429 ? safeRetryAfterSeconds(current) : undefined;
        const errorBodyType = safeErrorBodyType(current);
        provider = { httpStatus: status, ...(providerCode === undefined ? {} : { providerCode }),
          ...(retryAfterSeconds === undefined ? {} : { retryAfterSeconds }),
          ...(errorBodyType === undefined ? {} : { errorBodyType }) };
        break;
      }
    }
    const transportCode = field(current, "code");
    if (transportCode === "FUSION_TAILSCALE_DISCONNECTED") { code = "provider-tailscale-disconnected"; break; }
    if (transportCode === "FUSION_MODEL_ROUTE_UNAVAILABLE") { code = "provider-unreachable"; break; }
    if (typeof transportCode === "string" && connectionCodes.has(transportCode)) {
      code = "provider-unreachable"; transportDetail = transportCode; provider = { transportCode }; break;
    }
    if (isNativeModelCertificateCode(transportCode)) { code = "provider-secure-connection"; break; }
    const streamedCode = ownStreamFailureCode(current);
    if (streamedCode) {
      code = streamedCode;
      for (const key of ["code", "type"]) {
        const value = field(current, key);
        if (typeof value === "string" && streamedProviderCode(value) === streamedCode) {
          provider = { providerCode: value };
          break;
        }
      }
      break;
    }
    const name = field(current, "name");
    if (typeof name === "string" && ["AI_NoOutputGeneratedError", "AI_NoContentGeneratedError", "AI_EmptyResponseBodyError"].includes(name)) {
      // AI SDK uses these exact structural names when a provider stream ends
      // before it yields a terminal response. Do not inspect the error text:
      // it may contain provider details or user content.
      code = "provider-response-invalid"; break;
    }
    if (typeof name === "string" && ["AI_InvalidResponseDataError", "AI_TypeValidationError", "AI_JSONParseError", "AI_UnsupportedFunctionalityError"].includes(name)) {
      code = "provider-response-invalid"; break;
    }
    if (name === "NativeProviderErrorEnvelopeError") { code = "provider-error-envelope"; break; }
    if (name === "NativeProviderUnexpectedJSONError") { code = "provider-response-invalid"; break; }
    const syntheticStreamCode = mastraSyntheticStreamCode(current);
    if (syntheticStreamCode && field(current, "cause") === undefined && field(current, "lastError") === undefined) {
      code = syntheticStreamCode; break;
    }
    current = field(current, "cause") ?? field(current, "lastError");
  }
  // The existing signed message carries fixed enums only, never raw errors.
  // "unobserved" means no status in the bounded chain, not proof of no response.
  const detail = transportDetail === undefined ? ""
    : ` [transport=${transportDetail};http=${observedHTTPStatus ? "observed" : "unobserved"}]`;
  return { code, message: NATIVE_FAILURE_MESSAGES[code] + detail + reasoningDetail, ...(provider === undefined ? {} : { provider }) };
}
