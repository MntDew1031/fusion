import { nativeLiteLLMQwenFamily } from "./native-qwen-model-family";
import type { NativeTurnOutputBudget } from "./native-turn-output-budget";
import { RequestContext } from "@mastra/core/request-context";
import { combineReportedTokenUsage, reportedNativeTokenUsage } from "./native-token-usage";
import { nativeProviderConfigSchema, type NativeProviderConfig } from "./native-provider-config";
import { nativeContextSummaryAgent } from "./agents/native-context-summary-agent";
import { accountSerializedProviderBody, nativeWireEstimateRatio, type ContextBudgetPolicy } from "./native-context-budget";
import { contextSummaryPolicy, type ContextSummarize, type ContextSummaryCharge } from "./native-context-coordinator";
import { NativeProviderResponseScope } from "./native-provider-response-scope";
import { NativeContextError } from "./native-context-cycles";
import type { NativeOllamaTurn } from "./native-model";
import type { NativeProviderMessagePreparation } from "./native-provider-message-preparation";

/** Preserve ordinary Qwen reasoning; disable it only for the recognized local
 * LiteLLM summary routes whose output budget must contain replacement memory.
 * @ai-sdk/openai-compatible derives the provider-options namespace from the
 * portion of its configured provider name before the first dot. */
export function qwenChatReasoningProviderOptions(provider: NativeProviderConfig, internalSummary = false) {
  const family = nativeLiteLLMQwenFamily(provider);
  if (family !== "qwen3.8" && !(internalSummary && family === "qwen4")) return undefined;
  const providerOptionKey = provider.providerId.split(".", 1)[0].trim();
  return {
    [providerOptionKey]: { reasoning_format: "deepseek",
      ...(internalSummary ? { chat_template_kwargs: { enable_thinking: false } } : {}) },
  };
}

/** Trusted, request-scoped provider settings for tool-free internal summaries.
 * The wire carries only the semantic profile; vendor transport details stay here. */
export function nativeContextSummaryModelProfile(provider: NativeProviderConfig, requestedMaxOutputTokens: number) {
  // All four local kinds, including custom, must pass the native private-route
  // endpoint validator before dispatch. The bundled compatible adapter maps
  // reasoningEffort to reasoning_effort; llama.cpp also supports template flags.
  // A server may reject/ignore these preferences. Such a summary fails boundedly
  // rather than replaying accepted inference or treating reasoning as memory.
  const summaryOptions: Record<string, string | { enable_thinking: boolean }> | undefined = provider.kind === "llamacpp"
    ? { chat_template_kwargs: { enable_thinking: false } }
    : ["ollama", "litellm", "custom"].includes(provider.kind) ? { reasoningEffort: "none" } : undefined;
  const providerOptions = qwenChatReasoningProviderOptions(provider, true) ?? (summaryOptions
    ? { [provider.providerId.split(".", 1)[0].trim()]: summaryOptions } : undefined);
  return {
    modelSettings: {
      maxOutputTokens: providerOptions ? Math.min(requestedMaxOutputTokens, 1536) : requestedMaxOutputTokens,
      maxRetries: 0,
    },
    ...(providerOptions ? { providerOptions } : {}),
  };
}

import type { NativeModelRouteDiagnostic, NativeNetworkRoute } from "./native-away-transport";

/** Pin the same connection/model once; no provider resolution or fallback during
 * compaction. The callback only accounts summary bodies, never calls a coordinator. */
export function createNativeContextSummarizer(config: NativeProviderConfig, policy: ContextBudgetPolicy,
  turnBudget?: NativeTurnOutputBudget, networkRoute?: NativeNetworkRoute,
  reportRoute?: (decision: NativeModelRouteDiagnostic) => Promise<void>, ollamaTurn?: NativeOllamaTurn): ContextSummarize {
  const provider = Object.freeze(nativeProviderConfigSchema.parse(config));
  const ratio = nativeWireEstimateRatio(provider);
  const budget = contextSummaryPolicy(policy);
  return async (input, signal, reportUsage) => {
    signal.throwIfAborted();
    const preparation: NativeProviderMessagePreparation = async (body, sdkSignal) => {
      signal.throwIfAborted(); sdkSignal?.throwIfAborted();
      if (!accountSerializedProviderBody(body, budget, ratio).isAdmitted) throw new NativeContextError("context-exceeded");
      return JSON.parse(body).messages;
    };
    const context = new RequestContext<{ "provider-config": NativeProviderConfig;
      "native-network-route"?: NativeNetworkRoute;
      "native-route-diagnostic"?: (decision: NativeModelRouteDiagnostic) => Promise<void>;
      "native-provider-message-preparation": NativeProviderMessagePreparation;
      "native-provider-response-scope": NativeProviderResponseScope;
      "native-turn-output-budget"?: NativeTurnOutputBudget;
      "native-output-context-policy": ContextBudgetPolicy;
      "native-ollama-turn"?: NativeOllamaTurn;
      "native-summary-usage-report": (rawUsage: unknown) => void }>();
    context.set("provider-config", provider);
    if (networkRoute) context.set("native-network-route", networkRoute);
    if (networkRoute && reportRoute) context.set("native-route-diagnostic", reportRoute);
    if (turnBudget) context.set("native-turn-output-budget", turnBudget);
    context.set("native-output-context-policy", budget);
    if (ollamaTurn) context.set("native-ollama-turn", ollamaTurn);
    context.set("native-summary-usage-report", raw => reportUsage(reportedNativeTokenUsage(raw)));
    context.set("native-provider-message-preparation", preparation);
    const responseScope = new NativeProviderResponseScope(262_144);
    context.set("native-provider-response-scope", responseScope);
    try {
    const output = await nativeContextSummaryAgent.generate([{ role: "user", content: input }], {
      requestContext: context, abortSignal: signal, maxSteps: 1, activeTools: [],
      toolChoice: "none", disableBackgroundTasks: true,
      // Agent.generate throws a terminal error before returning fullOutput. Own
      // reports as each step finishes so an error cannot erase already-known use.
      onStepFinish: step => { reportUsage(reportedSummaryUsage(step.usage)); },
      ...nativeContextSummaryModelProfile(provider, budget.outputReserveTokens),
    });
    // Preserve reported fields only. Missing summary usage never becomes zero;
    // the coordinator retains its conservative reservation on failure/absence.
    if (output.steps.length !== 1) throw new NativeContextError("summary-failed");
    const usage = reportedSummaryUsage(output.steps[0].usage);
    reportUsage(usage);
    return { text: output.text, finishReason: output.finishReason,
      ...(Object.keys(usage).length ? { usage } : {}) };
    } finally { await responseScope.close(); }
  };
}

/** Read raw provider fields, never SDK-synthesized counts. */
export function reportedSummaryUsage(usage: { inputTokens?: number; outputTokens?: number; raw?: unknown }) {
  return reportedNativeTokenUsage(usage.raw);
}

export function combineContextUsage(primary: { inputTokens?: number; outputTokens?: number; totalTokens?: number } | undefined,
  charges: readonly ContextSummaryCharge[]) {
  if (!charges.length) return primary;
  return combineReportedTokenUsage([primary, ...charges.map(charge => charge.reported)]);
}
