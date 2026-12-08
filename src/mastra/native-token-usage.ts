type ReportedTokenUsage = { inputTokens?: number; outputTokens?: number; totalTokens?: number };
const tokenFields = {
  inputTokens: ["prompt_tokens"],
  outputTokens: ["completion_tokens"],
  totalTokens: ["total_tokens", "totalTokens", "total_token_count", "totalTokenCount"],
} as const;
const validCount = (value: unknown): value is number => typeof value === "number"
  && Number.isSafeInteger(value) && value >= 0 && value <= 1_000_000_000;
const record = (value: unknown): Record<string, unknown> | undefined =>
  value !== null && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown> : undefined;

function providerUsageRecord(rawUsage: unknown) {
  let provider = record(rawUsage);
  if (provider && Object.hasOwn(provider, "raw")) provider = record(provider.raw);
  if (provider && Object.hasOwn(provider, "usage")) provider = record(provider.usage);
  return provider;
}

/** Mastra preserves the compatible adapter's original usage as step.usage.raw.
 * Only its raw provider fields are evidence; normalized counters may invent zero. */
export function reportedNativeTokenUsage(rawUsage: unknown): ReportedTokenUsage {
  const provider = providerUsageRecord(rawUsage);
  const result: ReportedTokenUsage = {};
  if (!provider) return result;
  for (const field of ["inputTokens", "outputTokens", "totalTokens"] as const) {
    for (const key of tokenFields[field]) {
      if (!Object.hasOwn(provider, key)) continue;
      const value = provider[key];
      if (validCount(value)) result[field] = value;
      break;
    }
  }
  return result;
}

export function reportedNativeReasoningTokens(rawUsage: unknown): number | undefined {
  const usage = providerUsageRecord(rawUsage);
  const details = record(usage?.completion_tokens_details);
  const tokens = details?.reasoning_tokens ?? usage?.reasoning_tokens;
  const completion = usage?.completion_tokens;
  if (validCount(tokens) && tokens <= 65_536 && (!validCount(completion) || tokens <= completion)) return tokens;
}

/** A whole-run field needs evidence from every invocation, including summaries. */
export function combineReportedTokenUsage(reports: readonly (ReportedTokenUsage | undefined)[]): ReportedTokenUsage | undefined {
  const result: ReportedTokenUsage = {};
  if (!reports.length) return undefined;
  for (const field of ["inputTokens", "outputTokens", "totalTokens"] as const) {
    const values = reports.map(report => report?.[field]);
    if (!values.every(validCount)) continue;
    const total = values.reduce((sum, value) => sum + value, 0);
    if (validCount(total)) result[field] = total;
  }
  return Object.keys(result).length ? result : undefined;
}

/** Call only for the OpenRouter route, where raw usage.cost is in credits. */
export function reportedOpenRouterCostMicros(rawUsage: unknown): number | undefined {
  const cost = providerUsageRecord(rawUsage)?.cost;
  return typeof cost === "number" && Number.isFinite(cost) && cost >= 0 && cost <= 1_000_000
    ? Math.round(cost * 1_000_000) : undefined;
}
