import { nativeReasoningResponse } from "./native-reasoning-response";
import { nativeRecoverableResponse } from "./native-stream-recovery";
import { createOpenAICompatible } from "@ai-sdk/openai-compatible";
import type { RequestContext } from "@mastra/core/request-context";
import { isNativeModelConnectionID, nativeProviderConfigSchema, type NativeProviderConfig } from "./native-provider-config";
import { createNativeAwayTransport, NativePreRequestConnectionError,
  nativeAwayRecoveryTransport, type NativeModelRouteDiagnostic, type NativeNetworkRoute } from "./native-away-transport";
import { isPrivateNativeModelEndpoint, validateNativeModelBaseUrl } from "./native-model-endpoint";
import { prepareNativeProviderMessages, type NativeProviderMessagePreparation } from "./native-provider-message-preparation";
import { NativeTurnOutputBudget, type NativeTurnOutputInvocation } from "./native-turn-output-budget";
import { accountSerializedProviderBody, MIN_OUTPUT_RESERVE_TOKENS, nativeWireEstimateRatio, snapshotAndValidatePolicy, type ContextBudgetPolicy } from "./native-context-budget";
import { NativeContextError } from "./native-context-cycles";
import { NativeProviderResponseScope } from "./native-provider-response-scope";
import { NativeCriticalStateWitness, NativeCriticalStateWitnessError } from "./native-critical-state-witness";
import { nativeCompatibleToolRejection, NativeToolsUnsupportedError } from "./native-compatible-tools";
import { nativeAnthropicMessagesHeaders, nativeAnthropicMessagesRequest, nativeAnthropicMessagesResponse } from "./native-anthropic-messages";
import { isOllamaMemoryErrorText, NativeOllamaMemoryError, nativeOllamaChatRequest, nativeOllamaChatResponse, nativeOllamaFailureResponse,
  nativeOllamaNumCtx, nativeOllamaURL, readOllamaContext, readOllamaResponseText } from "./native-ollama-chat";
export type { NativeProviderMessagePreparation } from "./native-provider-message-preparation";

const sendHostedModelRequest: typeof fetch = (input, init) => {
  const method = init?.method ?? (input instanceof Request ? input.method : "GET");
  if (method !== "POST") return fetch(input, init);
  if (typeof init?.body !== "string") throw new Error("Hosted model requests require a serialized body.");
  const bytes = new TextEncoder().encode(init.body);
  const headers = new Headers(init.headers);
  headers.set("content-length", String(bytes.length));
  // A reusable fetch body can be resent automatically after HTTP 421.
  const body = new ReadableStream<Uint8Array>({
    start(controller) { controller.enqueue(bytes); controller.close(); },
  });
  const request = { ...init, headers, body, duplex: "half" as const };
  return fetch(input, request);
};

export type NativeOllamaTurn = {
  readonly requestedNumCtx: number;
  readonly contextPolicy?: ContextBudgetPolicy;
  nativeAvailable: boolean;
  sentNativeChat: boolean;
  readback: () => Promise<{ requestedTokens: number; activeTokens: number } | undefined>;
};

export async function prepareNativeOllamaTurn(config: NativeProviderConfig, policy: ContextBudgetPolicy | undefined,
  route: NativeNetworkRoute | undefined, signal: AbortSignal): Promise<NativeOllamaTurn | undefined> {
  if (config.kind !== "ollama") return undefined;
  const baseURL = validateNativeModelBaseUrl(config.baseUrl, config.kind, route?.path, config.namedAdapter);
  if (!route && new URL(baseURL).hostname.endsWith(".local")) {
    throw new Error("Save your home network in Providers and models before using a .local address.");
  }
  if (route?.path === "home" && route.fallbackBaseURL !== undefined) {
    // A probe must not affect legacy endpoint switch decisions. In that case
    // use the selected request's configured capacity and leave readback unset.
    return { requestedNumCtx: nativeOllamaNumCtx(policy), contextPolicy: policy, nativeAvailable: true,
      sentNativeChat: false, readback: async () => undefined };
  }
  if (config.apiKey !== undefined && !/^[\x21-\x7E]{1,1000}$/.test(config.apiKey)) {
    throw new Error("Model configuration contains invalid characters.");
  }
  const headers = new Headers({ accept: "application/json" });
  if (config.apiKey !== undefined) headers.set("authorization", `Bearer ${config.apiKey}`);
  const transport = route || isPrivateNativeModelEndpoint(baseURL) || !config.namedAdapter
    ? createNativeAwayTransport(baseURL, config.kind, route, {}, "/api/chat")
    : sendHostedModelRequest;
  const read = (loadIfNeeded: boolean) => readOllamaContext({ baseURL, modelId: config.modelId, headers, transport,
    signal, loadIfNeeded });
  // The Mac owns the preceding receipt. Each send uses a fresh child
  // runtime, and the running model has to confirm that this clamp still holds.
  const rememberedClamp = config.ollamaPreviousContext;
  const generalDefault = config.ollamaGeneralDefaultTokens;
  const explicit = policy?.capacityProvenance === "manual" && generalDefault === undefined;
  const observed = !explicit || rememberedClamp ? await read(!explicit) : undefined;
  signal.throwIfAborted();
  const planningPolicy = generalDefault === undefined ? policy : observed === undefined
    ? { capacityTokens: generalDefault, capacityProvenance: "manual" }
    : undefined;
  const wanted = nativeOllamaNumCtx(planningPolicy, observed);
  const stillClamped = rememberedClamp !== undefined
    && rememberedClamp.requestedTokens === wanted && rememberedClamp.activeTokens === observed;
  const requestedNumCtx = stillClamped ? rememberedClamp.activeTokens : wanted;
  const contextPolicy = policy && (stillClamped || !explicit)
    ? { ...policy, capacityTokens: requestedNumCtx,
      outputReserveTokens: requestedNumCtx < policy.capacityTokens
        ? Math.min(policy.outputReserveTokens, Math.floor(requestedNumCtx / 2)) : policy.outputReserveTokens,
      capacityProvenance: observed !== undefined && observed >= requestedNumCtx ? "advertised" as const
        : generalDefault !== undefined && observed === undefined ? "manual" as const
        : observed !== undefined || requestedNumCtx > policy.capacityTokens ? "fallback" as const : policy.capacityProvenance }
    : policy;
  return { requestedNumCtx, contextPolicy, nativeAvailable: true, sentNativeChat: false, readback: async () => {
    const activeTokens = await read(false);
    if (activeTokens === undefined || activeTokens >= requestedNumCtx) return undefined;
    return { requestedTokens: wanted, activeTokens };
  } };
}

/** Repair only a wrapping fence and commas immediately before a closing delimiter. */
export function normalizeNativeToolInput(input: string): string {
  if (input.length > 2_097_152 || (!input.includes(",") && !input.includes("```"))) return input;
  try { JSON.parse(input); return input; } catch { /* Try the narrowly supported syntax errors. */ }
  const source = input.trim().match(/^```(?:json)?[ \t]*\r?\n([\s\S]*?)\r?\n```$/i)?.[1] ?? input;
  let quoted = false;
  let start = 0;
  const fragments: string[] = [];
  for (let index = 0; index < source.length; index++) {
    const character = source[index];
    if (quoted && character === "\\") { index++; continue; }
    if (character === '"') { quoted = !quoted; continue; }
    if (!quoted && character === ",") {
      let next = index + 1;
      while (next < source.length && /[ \t\r\n]/.test(source[next])) next++;
      if (source[next] === "}" || source[next] === "]") {
        fragments.push(source.slice(start, index));
        start = index + 1;
      }
    }
  }
  const repaired = fragments.join("") + source.slice(start);
  try { JSON.parse(repaired); return repaired; } catch { return input; }
}

/** The native runtime never inherits ambient web-provider credentials or config. */
export function nativeProviderModel<TContext>({ requestContext }: { requestContext: RequestContext<TContext> }) {
  const prepare = requestContext.get("native-provider-message-preparation" as never);
  const responseScope = requestContext.get("native-provider-response-scope" as never);
  const turnBudget = requestContext.get("native-turn-output-budget" as never);
  const omitResponseLimit = requestContext.get("native-omit-response-limit" as never) === true;
  const reportLengthStop = requestContext.get("native-report-length-stop" as never);
  const continuationInstruction = requestContext.get("native-continuation-instruction" as never);
  const contextPolicy = requestContext.get("native-output-context-policy" as never);
  const reportSummaryUsage = requestContext.get("native-summary-usage-report" as never);
  const reportRoute = requestContext.get("native-route-diagnostic" as never);
  const claimFirstRequest = requestContext.get("native-claim-first-provider-request" as never);
  const criticalStateWitness = requestContext.get("native-critical-state-witness" as never);
  const ollamaTurn = requestContext.get("native-ollama-turn" as never);
  const reportEstimatedTokens = requestContext.get("native-request-estimated-tokens" as never);
  if (prepare !== undefined && typeof prepare !== "function") {
    throw new Error("Native provider message preparation is invalid.");
  }
  return createNativeProviderModel(requestContext.get("provider-config" as never) as NativeProviderConfig,
    { networkRoute: requestContext.get("native-network-route" as never) as NativeNetworkRoute | undefined,
      prepareMessages: prepare as NativeProviderMessagePreparation | undefined,
      responseScope: responseScope as NativeProviderResponseScope | undefined,
      turnBudget: turnBudget as NativeTurnOutputBudget | undefined,
      omitResponseLimit,
      normalizeToolInput: requestContext.get("native-normalize-tool-input" as never) === true,
      reportLengthStop: reportLengthStop as ((needsContextMarker: boolean) => void) | undefined,
      continuationInstruction: continuationInstruction as (() => string | undefined) | undefined,
      contextPolicy: contextPolicy as ContextBudgetPolicy | undefined,
      criticalStateWitness: criticalStateWitness as NativeCriticalStateWitness | undefined,
      reportSummaryUsage: reportSummaryUsage as ((rawUsage: unknown) => void) | undefined,
      ollamaTurn: ollamaTurn as NativeOllamaTurn | undefined,
      reportRoute: reportRoute as ((decision: NativeModelRouteDiagnostic) => Promise<void>) | undefined,
      claimFirstRequest: claimFirstRequest as (() => boolean) | undefined,
      onRequestEstimatedTokens: reportEstimatedTokens as ((tokens: number) => void) | undefined });
}

export function createNativeProviderModel(candidate: NativeProviderConfig,
  options: { networkRoute?: NativeNetworkRoute; prepareMessages?: NativeProviderMessagePreparation; responseScope?: NativeProviderResponseScope;
    transport?: typeof fetch;
    turnBudget?: NativeTurnOutputBudget; contextPolicy?: ContextBudgetPolicy;
    omitResponseLimit?: boolean;
    normalizeToolInput?: boolean;
    reportLengthStop?: (needsContextMarker: boolean) => void;
    continuationInstruction?: () => string | undefined;
    criticalStateWitness?: NativeCriticalStateWitness;
    reportSummaryUsage?: (rawUsage: unknown) => void;
    reportRoute?: (decision: NativeModelRouteDiagnostic) => Promise<void>;
    claimFirstRequest?: () => boolean;
    ollamaTurn?: NativeOllamaTurn;
    onRequestEstimatedTokens?: (tokens: number) => void } = {}) {
  const prepareMessages = options.prepareMessages;
  const responseScope = options.responseScope;
  const turnBudget = options.turnBudget;
  const reportSummaryUsage = options.reportSummaryUsage;
  const criticalStateWitness = options.criticalStateWitness;
  const reportLengthStop = options.reportLengthStop;
  const normalizeToolInput = options.normalizeToolInput === true;
  if (reportLengthStop !== undefined && typeof reportLengthStop !== "function") throw new Error("Native continuation policy is invalid.");
  if (options.continuationInstruction !== undefined && (typeof options.continuationInstruction !== "function" || !options.omitResponseLimit)) {
    throw new Error("Native continuation instruction is invalid.");
  }
  if (reportSummaryUsage !== undefined && typeof reportSummaryUsage !== "function") throw new Error("Native summary usage reporter is invalid.");
  if (turnBudget !== undefined && !(turnBudget instanceof NativeTurnOutputBudget)) throw new Error("Native output allowance is invalid.");
  const contextPolicy = options.contextPolicy === undefined ? undefined : snapshotAndValidatePolicy(options.contextPolicy);
  if (responseScope !== undefined && !(responseScope instanceof NativeProviderResponseScope)) {
    throw new Error("Native provider response limit is invalid.");
  }
  if (criticalStateWitness !== undefined && !(criticalStateWitness instanceof NativeCriticalStateWitness)) {
    throw new NativeCriticalStateWitnessError();
  }
  if (prepareMessages !== undefined && typeof prepareMessages !== "function") {
    throw new Error("Native provider message preparation is invalid.");
  }
  const config = nativeProviderConfigSchema.parse(candidate);
  const anthropicMessages = config.namedAdapter === "anthropic-compatible";
  // Old and named Ollama connections use Ollama native chat so options.num_ctx reaches the server.
  const ollamaConnection = config.kind === "ollama";
  let nativeAvailable = true;
  if (config.kind === "anthropic" && !anthropicMessages && !config.apiKey?.trim()) {
    throw new Error("An Anthropic API key is required.");
  }
  const estimateRatio = nativeWireEstimateRatio(config);
  if (!/^[A-Za-z0-9._-]{1,80}$/.test(config.providerId)
    || /[\p{Cc}\p{Cf}]/u.test(config.modelId)
    || (config.apiKey !== undefined && !/^[\x21-\x7E]{1,1000}$/.test(config.apiKey))) {
    throw new Error("Model configuration contains invalid characters.");
  }
  const baseURL = validateNativeModelBaseUrl(config.baseUrl, config.kind, options.networkRoute?.path, config.namedAdapter);
  // A .local name is resolved by multicast DNS, which anyone on the network can answer.
  // It is used only on a checked home route, never on its own.
  if (!options.networkRoute && new URL(baseURL).hostname.endsWith(".local")) {
    throw new Error("Save your home network in Providers and models before using a .local address.");
  }
  const route = options.networkRoute;
  const scopedConnection = isNativeModelConnectionID(config.providerId);
  if (route && options.transport) throw new Error("Model transport override is invalid with a network route.");
  if (scopedConnection && route?.path === "home" && route.fallbackBaseURL !== undefined) {
    throw new Error("A named connection must use one exact endpoint.");
  }
  // Legacy Anthropic remains on its pinned Chat Completions compatibility path.
  const compatibleEndpoint = ["litellm", "llamacpp", "ollama", "custom", "anthropic"].includes(config.kind);
  const usesPrivateTransport = !options.transport && (config.namedAdapter
    ? route !== undefined || isPrivateNativeModelEndpoint(baseURL)
    : compatibleEndpoint && config.kind !== "anthropic");
  // Private requests own the socket before posting and can retry only the connection.
  const transport = options.transport ?? (usesPrivateTransport
    ? createNativeAwayTransport(baseURL, config.kind, route, { reportRoute: route ? options.reportRoute : undefined },
      anthropicMessages ? "/messages" : "/chat/completions")
    : sendHostedModelRequest);
  const ollamaTransport = usesPrivateTransport && ollamaConnection
    ? createNativeAwayTransport(baseURL, config.kind, route, { reportRoute: route ? options.reportRoute : undefined }, "/api/chat")
    : transport;
  const destination = `${baseURL}/chat/completions`;
  const apiKey = config.apiKey;
  let omitSerialToolHint = false;
  const createModel = (invocation?: NativeTurnOutputInvocation) => createOpenAICompatible({
    name: config.providerId,
    baseURL,
    ...(apiKey === undefined || anthropicMessages ? {} : { apiKey }),
    supportsStructuredOutputs: !anthropicMessages,
    // Terminal usage releases the unused portion of a tool step's reservation.
    includeUsage: config.kind === "litellm" || config.kind === "llamacpp",
    // The native host validates and settles one tool call before the next.
    // Express that contract to compatible servers instead of relying only on
    // prompt instructions. Keep ordinary text requests unchanged.
    transformRequestBody: body => ({
      ...body,
      ...(!omitSerialToolHint && Array.isArray(body.tools) && body.tools.length > 0 && body.tool_choice !== "none"
        ? { parallel_tool_calls: false } : {}),
      ...(config.kind === "openrouter" ? { usage: { include: true } } : {}),
    }),
    fetch: async (input, init) => {
      const target = input instanceof Request ? input.url : String(input);
      if (target !== destination || (init?.method ?? (input instanceof Request ? input.method : "GET")) !== "POST") {
        throw new Error("Model request destination is invalid.");
      }
      let body = init?.body;
      if (prepareMessages || invocation) {
        // Admission runs after preparation: it can consume this same budget in summaries.
        if (typeof input !== "string" || typeof body !== "string") {
          throw new Error("Native provider message preparation requires a serialized request.");
        }
        const signal = init?.signal ?? undefined;
        if (prepareMessages) {
          try {
            body = await prepareNativeProviderMessages(body, signal, prepareMessages);
          } catch (error) {
            if (error instanceof NativeContextError && contextPolicy && typeof body === "string") {
              try {
                options.onRequestEstimatedTokens?.(accountSerializedProviderBody(body, contextPolicy, estimateRatio).estimatedInputTokens);
              } catch { /* Retain the original failure if accounting cannot read the request. */ }
            }
            throw error;
          }
        }
        signal?.throwIfAborted();
        if (invocation) body = invocation.dispatch(body, contextPolicy, estimateRatio);
        if (invocation && contextPolicy && typeof body === "string") {
          try { options.onRequestEstimatedTokens?.(accountSerializedProviderBody(body, contextPolicy, estimateRatio).estimatedInputTokens); } catch { /* Best-effort size telemetry. */ }
        }
      }
      const instruction = options.continuationInstruction?.();
      if (instruction !== undefined) {
        if (typeof instruction !== "string" || instruction.length > 1024 || typeof body !== "string" || invocation) {
          throw new Error("Native continuation instruction is invalid.");
        }
        // Add trusted control only after original context capture/projection.
        // It is not assistant-authored history and must not enter summaries.
        // The final serialized fit check below includes this exact overhead.
        const prepared = JSON.parse(body);
        const messages = [...prepared.messages];
        const system = messages.findIndex(message => message.role === "system" && typeof message.content === "string");
        if (system < 0) messages.unshift({ role: "system", content: instruction });
        else messages[system] = { ...messages[system], content: `${messages[system].content}\n\n${instruction}` };
        body = JSON.stringify({ ...prepared, messages });
      }
      let effectiveContextPolicy = contextPolicy;
      if (effectiveContextPolicy && !invocation) {
        if (typeof body !== "string") throw new Error("Native provider context request requires a serialized body.");
        const accounting = accountSerializedProviderBody(body, effectiveContextPolicy, estimateRatio);
        options.onRequestEstimatedTokens?.(accounting.estimatedInputTokens);
        if (!accounting.isAdmitted) {
          if (effectiveContextPolicy.capacityProvenance === "fallback") {
            const available = effectiveContextPolicy.capacityTokens - accounting.estimatedInputTokens - accounting.safetyMarginTokens;
            const adjustedReserve = Math.max(
              MIN_OUTPUT_RESERVE_TOKENS,
              Math.min(effectiveContextPolicy.outputReserveTokens, available),
            );
            const prepared = JSON.parse(body);
            if (typeof prepared.max_tokens === "number" && adjustedReserve < prepared.max_tokens) {
              prepared.max_tokens = adjustedReserve;
              body = JSON.stringify(prepared);
              effectiveContextPolicy = { ...effectiveContextPolicy, outputReserveTokens: adjustedReserve };
            }
          } else {
            throw new NativeContextError("context-exceeded");
          }
        }
      }
      // Ordinary chat keeps an output reservation for input-fit accounting,
      // but lets the selected model/server choose its response length. This
      // runs only after the exact serialized input and reservation were checked.
      if (options.omitResponseLimit && !anthropicMessages) {
        if (typeof body !== "string" || invocation) throw new Error("Native response policy is invalid.");
        const prepared = JSON.parse(body);
        delete prepared.max_tokens;
        body = JSON.stringify(prepared);
      }
      const witnessInvocation = criticalStateWitness?.verify(String(body));
      let providerInput = input;
      let providerBody = body;
      let providerHeaders = init?.headers;
      let streaming = false;
      let ollamaStreaming = false;
      const ollamaRequestedNumCtx = options.ollamaTurn?.requestedNumCtx ?? nativeOllamaNumCtx(effectiveContextPolicy);
      let ollamaNative = ollamaConnection && (options.ollamaTurn?.nativeAvailable ?? nativeAvailable);
      if (ollamaNative) {
        if (typeof body !== "string") throw new Error("Native provider requests require a serialized body.");
        providerInput = nativeOllamaURL(baseURL, "/api/chat");
        providerBody = nativeOllamaChatRequest(body, ollamaRequestedNumCtx);
        ollamaStreaming = JSON.parse(body).stream === true;
      }
      if (anthropicMessages) {
        if (typeof body !== "string") throw new Error("Native provider requests require a serialized body.");
        providerInput = baseURL + "/messages";
        providerBody = nativeAnthropicMessagesRequest(body, effectiveContextPolicy?.outputReserveTokens);
        providerHeaders = nativeAnthropicMessagesHeaders(init?.headers, apiKey);
        const finalBody = JSON.parse(providerBody);
        streaming = finalBody.stream === true;
        if (effectiveContextPolicy) {
          const allowance = invocation ? { ...effectiveContextPolicy, outputReserveTokens: finalBody.max_tokens } : effectiveContextPolicy;
          const anthropicAccounting = accountSerializedProviderBody(providerBody, allowance, estimateRatio);
          if (!anthropicAccounting.isAdmitted) {
            if (effectiveContextPolicy.capacityProvenance === "fallback") {
              const available = effectiveContextPolicy.capacityTokens - anthropicAccounting.estimatedInputTokens - anthropicAccounting.safetyMarginTokens;
              const adjustedReserve = Math.max(
                MIN_OUTPUT_RESERVE_TOKENS,
                Math.min(allowance.outputReserveTokens, available),
              );
              if (typeof finalBody.max_tokens === "number" && adjustedReserve < finalBody.max_tokens) {
                finalBody.max_tokens = adjustedReserve;
                providerBody = JSON.stringify(finalBody);
              }
            } else {
              throw new NativeContextError("context-exceeded");
            }
          }
        }
      }
      // Never follow a redirect with the selected file context, prompt, or key.
      const requestInit: RequestInit = { ...init, body: providerBody, headers: providerHeaders, redirect: "error" };
      const first = options.claimFirstRequest?.() === true;
      const send = (target: typeof providerInput, nextInit: RequestInit, selected: typeof fetch) =>
        responseScope ? responseScope.fetch(target, nextInit, selected) : selected(target, nextInit);
      let response: Response;
      try {
        response = await send(providerInput, requestInit, ollamaNative ? ollamaTransport : transport);
      } catch (error) {
        if (first && error instanceof NativePreRequestConnectionError && !requestInit.signal?.aborted) {
          throw new NativePreRequestConnectionError(true, error.reachabilityCode, error.localNetworkEndpoint);
        }
        throw error;
      }
      if (ollamaNative && !response.ok) {
        const status = response.status;
        const errorText = await readOllamaResponseText(response, 8192).catch(() => undefined);
        requestInit.signal?.throwIfAborted();
        if ((status === 400 || status === 500) && errorText && isOllamaMemoryErrorText(errorText)) {
          throw new NativeOllamaMemoryError(ollamaRequestedNumCtx);
        }
        if ((status === 400 || status === 422) && errorText && typeof body === "string") {
          const proposed = JSON.parse(body);
          if (Array.isArray(proposed.tools) && proposed.tools.length > 0 && proposed.tool_choice !== "none") {
            const detail = new Response(errorText, { status, headers: { "content-type": "application/json" } });
            if (await nativeCompatibleToolRejection(detail) === "tools-unsupported") throw new NativeToolsUnsupportedError();
          }
        }
        // Retry only when the proxy clearly lacks the route. A model lookup
        // failure or an unrecognized error must not send the prompt twice.
        let routeMissing = errorText !== undefined && /^(?:404 page not found|not found)?$/i.test(errorText.trim());
        if (!routeMissing && errorText) {
          try { routeMissing = /^not found$/i.test(JSON.parse(errorText)?.error ?? ""); } catch { /* Unknown failure. */ }
        }
        if (status === 404 && routeMissing) {
          nativeAvailable = false;
          if (options.ollamaTurn) options.ollamaTurn.nativeAvailable = false;
          ollamaNative = false;
          response = await send(input, { ...requestInit, body, headers: init?.headers }, transport);
        } else {
          response = nativeOllamaFailureResponse(response, errorText);
        }
      }
      if (!ollamaNative && !anthropicMessages && compatibleEndpoint && typeof body === "string" && (response.status === 400 || response.status === 422)) {
        const proposed = JSON.parse(body);
        if (Array.isArray(proposed.tools) && proposed.tools.length > 0 && proposed.tool_choice !== "none") {
          let rejection = await nativeCompatibleToolRejection(response);
          if (rejection === "parallel-option" && proposed.parallel_tool_calls === false
              && !omitSerialToolHint && !invocation && !responseScope) {
            // The endpoint explicitly rejected this option before generation.
            // Only the serial hint changes. The host still accepts one tool at
            // a time and sees the same grant, schema and accumulated history.
            await response.body?.cancel();
            requestInit.signal?.throwIfAborted();
            delete proposed.parallel_tool_calls;
            const headers = new Headers(requestInit.headers);
            headers.delete("content-length");
            omitSerialToolHint = true;
            response = await transport(input, { ...requestInit, headers, body: JSON.stringify(proposed) });
            rejection = await nativeCompatibleToolRejection(response);
          }
          if (rejection === "tools-unsupported") {
            await response.body?.cancel();
            throw new NativeToolsUnsupportedError();
          }
        }
      }
      if (criticalStateWitness && witnessInvocation !== undefined) {
        try { await criticalStateWitness.responded(witnessInvocation, init?.signal); }
        catch {
          try { await response.body?.cancel(); } catch { /* Preserve the fixed witness failure. */ }
          throw new NativeCriticalStateWitnessError();
        }
      }
      if (ollamaNative) {
        // Compatible-speaking proxies and old fixtures can return SSE even at the native route.
        if (/^text\/event-stream/i.test(response.headers.get("content-type") ?? "")) {
          return nativeReasoningResponse(response, !responseScope, scopedConnection);
        }
        if (response.ok && options.ollamaTurn) options.ollamaTurn.sentNativeChat = true;
        if (!ollamaStreaming && response.ok && /json/i.test(response.headers.get("content-type") ?? "")) {
          const text = await readOllamaResponseText(response, 1_048_576);
          let parsed: unknown;
          try { parsed = JSON.parse(text); } catch { parsed = undefined; }
          if (parsed && typeof parsed === "object" && Array.isArray((parsed as { choices?: unknown }).choices)) {
            return new Response(text, { status: response.status, headers: { "content-type": "application/json" } });
          }
          response = new Response(text, { status: response.status, headers: response.headers });
        }
        return nativeOllamaChatResponse(response, ollamaStreaming, ollamaRequestedNumCtx);
      }
      if (anthropicMessages) return nativeAnthropicMessagesResponse(response, streaming);
      if (scopedConnection && !response.ok) {
        await response.body?.cancel().catch(() => undefined);
        // An upstream error can echo the selected endpoint's key. The native
        // diagnostic needs the status, not the vendor's untrusted body.
        return Response.json({ error: { message: "The selected model server rejected the request." } },
          { status: response.status >= 400 ? response.status : 502 });
      }
      // A streaming request cannot use a JSON reply. Some compatible servers
      // send an error envelope with HTTP 200; inspect at most 8 KiB and keep
      // provider text out of diagnostics and IPC.
      if (response.ok && response.body && typeof body === "string"
          && /^application\/(?:json|[^;]+\+json)(?:\s*;|$)/i.test(response.headers.get("content-type") ?? "")) {
        let streamingRequest = false;
        try { streamingRequest = JSON.parse(body)?.stream === true; } catch { /* The adapter validates its serialized request. */ }
        if (streamingRequest) {
          const reader = response.body.getReader();
          const chunks: Uint8Array[] = [];
          let size = 0;
          while (size <= 8192) {
            const next = await reader.read();
            if (next.done) break;
            size += next.value.byteLength;
            if (size > 8192) break;
            chunks.push(next.value);
          }
          await reader.cancel().catch(() => undefined);
          let envelope: unknown;
          if (size <= 8192) {
            try { envelope = JSON.parse(new TextDecoder().decode(Buffer.concat(chunks))); } catch { /* Invalid JSON is still an invalid streaming reply. */ }
          }
          const error = new Error("Model server returned JSON instead of a response stream.");
          error.name = envelope !== null && typeof envelope === "object" && "error" in envelope
            ? "NativeProviderErrorEnvelopeError" : "NativeProviderUnexpectedJSONError";
          throw error;
        }
      }
      const readback = usesPrivateTransport ? nativeAwayRecoveryTransport(response) : transport;
      const stream = responseScope || !readback ? response
        : nativeRecoverableResponse(response, destination, readback, init?.headers, init?.signal);
      return nativeReasoningResponse(stream, !responseScope, scopedConnection);
    },
  }).chatModel(config.modelId);
  const model = createModel();
  if (!turnBudget && !reportLengthStop && !normalizeToolInput) return model;
  return {
    specificationVersion: model.specificationVersion,
    provider: model.provider,
    modelId: model.modelId,
    supportedUrls: model.supportedUrls,
    doGenerate: async (options: Parameters<typeof model.doGenerate>[0]) => {
      const invocation = turnBudget?.invocation();
      try {
        const result = await createModel(invocation).doGenerate(options);
        // Retain provider evidence even when admission rejects an overrun before onStepFinish.
        reportSummaryUsage?.(result.usage.raw);
        invocation?.observe(result.usage.raw);
        if (!options.abortSignal?.aborted && ["stop", "length", "tool-calls"].includes(result.finishReason.unified)) {
          invocation?.complete(result.usage.raw);
        }
        return result;
      } finally { invocation?.close(); }
    },
    doStream: async (options: Parameters<typeof model.doStream>[0]) => {
      const invocation = turnBudget?.invocation();
      try {
        const result = await createModel(invocation).doStream(options);
        const reader = result.stream.getReader();
        let terminalUsage: unknown;
        let successfulTerminal = false;
        let failed = false;
        let answerContent = false;
        let endedAtLength = false;
        const stream = new ReadableStream<NonNullable<Awaited<ReturnType<typeof reader.read>>["value"]>>({
          async pull(controller) {
            try {
              const next = await reader.read();
              if (next.done) {
                if (successfulTerminal && !failed && !options.abortSignal?.aborted) {
                  invocation?.complete(terminalUsage);
                  if (endedAtLength) reportLengthStop?.(!answerContent);
                }
                else invocation?.close();
                controller.close();
                return;
              }
              if (next.value.type === "error") failed = true;
              if (normalizeToolInput && next.value.type === "tool-call" && !next.value.providerExecuted) {
                next.value = { ...next.value, input: normalizeNativeToolInput(next.value.input) };
              }
              if (next.value.type === "tool-call" || next.value.type === "text-delta" && next.value.delta.length > 0) answerContent = true;
              if (next.value.type === "finish") {
                invocation?.observe(next.value.usage.raw);
                terminalUsage = next.value.usage.raw;
                successfulTerminal = ["stop", "length", "tool-calls"].includes(next.value.finishReason.unified);
                if (reportLengthStop && !failed && !options.abortSignal?.aborted && next.value.finishReason.unified === "length") {
                  endedAtLength = true;
                  // Mastra 1.85 otherwise turns a completed reasoning-only
                  // length response into a synthetic error before its iteration
                  // hook. Preserve that real terminal in the request-owned
                  // callback and permit the hook to continue the same turn.
                  if (!answerContent) next.value = { ...next.value, finishReason: { ...next.value.finishReason, unified: "stop" } };
                }
              }
              controller.enqueue(next.value);
            } catch (error) {
              invocation?.close();
              try { await reader.cancel(error); } catch { /* Preserve the original failure. */ }
              controller.error(error);
            }
          },
          async cancel(reason) { invocation?.close(); await reader.cancel(reason); },
        });
        return { ...result, stream };
      } catch (error) { invocation?.close(); throw error; }
    },
  };
}
