import { accountSerializedProviderBody, newestUserContentExceedsBudget, snapshotAndValidatePolicy, type ContextBudgetPolicy, type NativeWireEstimateRatio } from "./native-context-budget";
import { inspectOriginalContext, coverOriginalCycles, assertOriginalCoverage, projectOriginalContext,
  projectOriginalObservationPayloads, NativeContextError, type OriginalCoverage, type OriginalMessage } from "./native-context-cycles";
import { nativeBrowserResultSchema, nativeBrowserSnapshotResultSchema } from "./tools/native-browser-tool-schema";
import type { NativeProviderMessagePreparation } from "./native-provider-message-preparation";
import { historicalTextProjection, type NativeHistoricalMessage } from "./native-historical-context";
import { NativeProviderCleanupError } from "./native-provider-response-scope";

export interface ContextSummaryResult {
  text: string;
  finishReason: string | undefined;
  usage?: { inputTokens?: number; outputTokens?: number; totalTokens?: number };
}
export type ContextSummarize = (input: string, signal: AbortSignal,
  reportUsage: (usage: NonNullable<ContextSummaryResult["usage"]>) => void) => Promise<ContextSummaryResult>;
export interface ContextProgress {
  phase: "summarizing" | "ready";
  coveredCycles: number;
  summaryRequests: number;
}
export interface ContextSummaryCharge {
  readonly reservedInputTokens: number;
  readonly reservedOutputTokens: number;
  readonly reported?: ContextSummaryResult["usage"];
}

const omittedObservationNotice = "Additional original observation text was omitted to fit the context; it was not summarized. "
  + "The unchanged original action reports remain below. Do not repeat completed actions. "
  + "Reread exact source only when needed; absent text does not mean an action or observation was absent.";

/** Derive the same pinned window for tool-free summary requests, with a smaller
 * explicit summary-output allowance. This is not the primary output reserve. */
export function contextSummaryPolicy(policy: ContextBudgetPolicy): ContextBudgetPolicy {
  return snapshotAndValidatePolicy({ ...policy,
    outputReserveTokens: Math.min(policy.outputReserveTokens, 1024, Math.max(64, Math.floor(policy.capacityTokens / 8))) });
}

// Equivalent exact-text projection after selecting originals. Every reference
// points into this projected request, never to a discarded original cycle.
function deduplicate(messages: readonly OriginalMessage[], origin: string | undefined, tabScoped: boolean): readonly OriginalMessage[] {
  if (!origin) return messages;
  const toolNames = new Map<string, string>();
  const observations: { index: number; id: string; outer: { success: boolean; output: string };
    snapshot: ReturnType<typeof nativeBrowserSnapshotResultSchema.parse> }[] = [];
  for (let index = 0; index < messages.length; index++) {
    const message = messages[index];
    if (message.role === "assistant" && Array.isArray(message.tool_calls)) {
      for (const call of message.tool_calls) toolNames.set(call.id, call.function.name);
    }
    if (message.role !== "tool" || typeof message.tool_call_id !== "string"
      || toolNames.get(message.tool_call_id) !== "browser_snapshot" || typeof message.content !== "string") continue;
    try {
      const outer = nativeBrowserResultSchema.parse(JSON.parse(message.content));
      if (!outer.success) continue;
      const snapshot = nativeBrowserSnapshotResultSchema.parse(JSON.parse(outer.output));
      if ((!tabScoped && snapshot.origin !== origin) || new URL(snapshot.url).origin !== snapshot.origin
        || Buffer.byteLength(snapshot.text, "utf8") < 1024) continue;
      observations.push({ index, id: message.tool_call_id, outer, snapshot });
    } catch { /* Unrecognized results stay intact. */ }
  }
  const latest = new Map<string, Map<string, typeof observations[number]>>();
  for (const item of observations) {
    let latestByText = latest.get(item.snapshot.origin);
    if (!latestByText) {
      latestByText = new Map();
      latest.set(item.snapshot.origin, latestByText);
    }
    latestByText.set(item.snapshot.text, item);
  }
  const replacements = new Map<number, OriginalMessage>();
  for (const item of observations) {
    const target = latest.get(item.snapshot.origin)!.get(item.snapshot.text)!;
    if (target === item) continue;
    replacements.set(item.index, Object.freeze({ ...messages[item.index], content: JSON.stringify({
      ...item.outer, output: JSON.stringify({ ...item.snapshot,
        text: "[Repeated page text. The complete identical text is in the snapshot identified by textReference.]",
        textReference: { kind: "identical-browser-snapshot-text", toolCallId: target.id,
          utf8Bytes: Buffer.byteLength(item.snapshot.text, "utf8") },
      }),
    }) }));
  }
  return Object.freeze(messages.map((message, index) => replacements.get(index) ?? message));
}

/** One primary generation owns this coordinator and every nested summary. It
 * never executes tools, restarts the primary stream, or replaces original records.
 * close() revokes publication and joins the original flight, even if a transport
 * ignores cancellation temporarily. No detached race releases that ownership. */
export class NativeContextCoordinator {
  readonly policy: ContextBudgetPolicy;
  readonly summaryPolicy: ContextBudgetPolicy;
  readonly #summaryReservation: ContextBudgetPolicy;
  readonly bytesPerTokenEstimate: NativeWireEstimateRatio;
  readonly signal: AbortSignal;
  readonly #cancel = new AbortController();
  readonly #summarize: ContextSummarize;
  readonly #progress?: (value: ContextProgress) => Promise<void>;
  readonly #origin?: string;
  readonly #tabScoped: boolean;
  readonly #allowObservationProjection: boolean;
  readonly #historicalMessages: readonly NativeHistoricalMessage[];
  readonly #protectedHistoricalText?: string;
  readonly #newestUserInput?: Readonly<{ prompt: string; attachmentCount: number }>;
  #historicalSummary?: string;
  #historicalCoveredCount = 0;
  #closed = false;
  #cleanupFailed = false;
  #flight?: Promise<readonly unknown[]>;
  #coverage?: OriginalCoverage;
  #summary = "";
  #omittedObservationText = false;
  #charges: ContextSummaryCharge[] = [];
  #chargedInput = 0;
  #originalCount = 0;
  #originalJSON = "[]";
  readonly #isRejectedToolCall?: import("./native-context-cycles").RejectedNativeToolCall;
  constructor(options: { policy: ContextBudgetPolicy; signal: AbortSignal; summarize: ContextSummarize;
    progress?: (value: ContextProgress) => Promise<void>; browserOrigin?: string; browserTabScoped?: boolean;
    allowObservationProjection?: boolean; historicalMessages?: readonly NativeHistoricalMessage[];
    protectedHistoricalText?: string;
    newestUserInput?: { prompt: string; attachmentCount: number };
    bytesPerTokenEstimate?: NativeWireEstimateRatio;
    summaryAdmissionPolicy?: ContextBudgetPolicy;
    summaryReservationPolicy?: ContextBudgetPolicy;
    isRejectedToolCall?: import("./native-context-cycles").RejectedNativeToolCall }) {
    this.policy = snapshotAndValidatePolicy(options.policy);
    this.bytesPerTokenEstimate = options.bytesPerTokenEstimate ?? 4;
    if (this.bytesPerTokenEstimate !== 3 && this.bytesPerTokenEstimate !== 4) throw new NativeContextError("context-exceeded");
    this.summaryPolicy = contextSummaryPolicy(options.summaryAdmissionPolicy ?? this.policy);
    this.#summaryReservation = contextSummaryPolicy(options.summaryReservationPolicy ?? this.policy);
    this.signal = AbortSignal.any([options.signal, this.#cancel.signal]);
    this.#summarize = options.summarize;
    this.#progress = options.progress;
    this.#origin = options.browserOrigin;
    this.#tabScoped = options.browserTabScoped === true;
    this.#allowObservationProjection = options.allowObservationProjection === true;
    this.#historicalMessages = Object.freeze((options.historicalMessages ?? []).map(message => Object.freeze({ ...message })));
    this.#protectedHistoricalText = options.protectedHistoricalText;
    this.#newestUserInput = options.newestUserInput && Object.freeze({ ...options.newestUserInput });
    this.#isRejectedToolCall = options.isRejectedToolCall;
  }
  get charges(): readonly ContextSummaryCharge[] { return Object.freeze([...this.#charges]); }
  get coverage(): OriginalCoverage | undefined { return this.#coverage; }
  get cleanupConfirmed(): boolean { return !this.#cleanupFailed; }
  #check(signal?: AbortSignal) {
    this.signal.throwIfAborted(); signal?.throwIfAborted();
    if (this.#closed) throw new NativeContextError("source-changed");
  }
  readonly prepare: NativeProviderMessagePreparation = async (body, sdkSignal) => {
    this.#check(sdkSignal);
    if (this.#flight) throw new NativeContextError("source-changed");
    const operationSignal = sdkSignal ? AbortSignal.any([this.signal, sdkSignal]) : this.signal;
    const flight = Promise.resolve().then(() => this.#prepare(body, operationSignal));
    this.#flight = flight;
    try { const messages = await flight; this.#check(operationSignal); return messages; }
    finally { if (this.#flight === flight) this.#flight = undefined; }
  };
  async close(): Promise<void> {
    this.#closed = true; this.#cancel.abort();
    const flight = this.#flight;
    if (flight) { try { await flight; } catch { /* Original caller retains failure. */ } }
  }
  async #prepare(body: string, signal: AbortSignal): Promise<readonly unknown[]> {
    this.#check(signal);
    accountSerializedProviderBody(body, this.policy, this.bytesPerTokenEstimate);
    const originals = inspectOriginalContext(body, this.#isRejectedToolCall, this.#allowObservationProjection);
    const latestUser = originals.messages[originals.start - 1];
    const newest = this.#newestUserInput;
    // Bind the diagnosis to this send's host prompt. A future adapter merging
    // an older user message cannot make historical bytes look like newest input.
    const newestOnly = newest?.attachmentCount === 0 ? { role: "user", content: newest.prompt }
      : newest && Array.isArray(latestUser.content) && latestUser.content.length === newest.attachmentCount + 1
        && latestUser.content[0]?.type === "text" && latestUser.content[0]?.text === newest.prompt ? latestUser : undefined;
    if (this.policy.capacityProvenance !== "fallback" && this.#allowObservationProjection && newestOnly && newestUserContentExceedsBudget(
      newestOnly, this.policy, this.bytesPerTokenEstimate)) {
      throw new NativeContextError("newest-input-too-large");
    }
    if (JSON.stringify(originals.messages.slice(0, this.#originalCount)) !== this.#originalJSON) {
      throw new NativeContextError("source-changed");
    }
    this.#originalCount = originals.messages.length;
    this.#originalJSON = JSON.stringify(originals.messages);
    if (this.#coverage) assertOriginalCoverage(originals, this.#coverage);
    const envelope = JSON.parse(body);
    const historical = this.#allowObservationProjection
      ? historicalTextProjection(originals.messages, this.#historicalMessages, this.#protectedHistoricalText) : undefined;
    const historyProject = (messages: readonly OriginalMessage[]) => historical && this.#historicalSummary !== undefined
      ? historical.project(messages, this.#historicalSummary) : messages;
    const projectedMemory = () => this.#omittedObservationText
      ? `${omittedObservationNotice}\nEarlier derived memory (may omit later observations):\n${this.#summary}` : this.#summary;
    const project = (coverage?: OriginalCoverage, summary = projectedMemory()) => deduplicate(
      historyProject(coverage ? projectOriginalContext(originals, coverage, summary) : originals.messages), this.#origin, this.#tabScoped);
    const measure = (messages: readonly OriginalMessage[]) => accountSerializedProviderBody(
      JSON.stringify({ ...envelope, messages }), this.policy, this.bytesPerTokenEstimate);
    const reduceObservations = (messages: readonly OriginalMessage[]) => {
      if (!this.#allowObservationProjection) return messages;
      for (const maximumExcerptBytes of [4096, 1024, 0]) {
        const projected = projectOriginalObservationPayloads(originals, messages, maximumExcerptBytes);
        if (measure(projected).isAdmitted) return projected;
      }
      return messages;
    };
    let messages = project(this.#coverage);
    if (measure(messages).isAdmitted) return messages;
    if (historical && this.#historicalSummary === undefined) {
      const minimumCycles = coverOriginalCycles(originals);
      const minimum = minimumCycles ? projectOriginalContext(originals, minimumCycles, "Context summary pending.") : originals.messages;
      if (measure(reduceObservations(historical.project(minimum, "Historical summary pending."))).isAdmitted) {
        const beforeCharges = this.#charges.length;
        const summarized = await this.summarizeOriginalSource(historical.source, historical.coverage,
          historical.count, "", signal);
        this.#check(signal);
        this.#historicalCoveredCount = historical.count;
        this.#historicalSummary = summarized.omitted
          ? `Some original historical text was omitted, not summarized. Original messages remain in the chat.\n${summarized.summary}`
          : summarized.summary;
        messages = reduceObservations(project(this.#coverage));
        if (!measure(messages).isAdmitted && !minimumCycles) {
          this.#historicalSummary = "Historical text was omitted to fit the context; it was not retained as a reliable summary. Original messages remain in the chat.";
          messages = reduceObservations(project(this.#coverage));
        }
        if (this.#charges.length > beforeCharges) await this.#progress?.({ phase: "ready",
          coveredCycles: historical.count, summaryRequests: this.#charges.length });
        this.#check(signal);
        if (measure(messages).isAdmitted) return messages;
      }
    }
    const coverage = coverOriginalCycles(originals);
    if (!coverage || (this.#coverage && coverage.end <= this.#coverage.end)) {
      const reduced = reduceObservations(messages);
      if (measure(reduced).isAdmitted || this.policy.capacityProvenance === "fallback") return reduced;
      throw new NativeContextError("context-exceeded");
    }
    // Protect receipts/latest observations even if the generated prose were tiny.
    if (!measure(reduceObservations(project(coverage, "Context summary pending."))).isAdmitted) {
      if (this.policy.capacityProvenance === "fallback") return reduceObservations(messages);
      throw new NativeContextError("context-exceeded");
    }
    const previousEnd = this.#coverage?.end ?? coverage.start;
    const newOriginals = originals.messages.slice(previousEnd, coverage.end);
    const source = JSON.stringify(newOriginals);
    const beforeCharges = this.#charges.length;
    const summarized = await this.summarizeOriginalSource(source, coverage,
      this.#historicalCoveredCount + coverage.cycleCount, this.#summary, signal);
    let summary = summarized.summary;
    if (summarized.omitted) summary = `${omittedObservationNotice}\nEarlier derived memory (may omit later observations):\n${summary}`;
    messages = reduceObservations(project(coverage, summary));
    if (!measure(messages).isAdmitted && this.#allowObservationProjection) {
      summary = omittedObservationNotice;
      messages = reduceObservations(project(coverage, summary));
    }
    const final = measure(messages);
    this.#check(signal);
    if (!final.isAdmitted && this.policy.capacityProvenance !== "fallback") throw new NativeContextError("context-exceeded");
    // The working target is a goal, not authority to discard a protected suffix.
    // Original generation/work budgets and receipts survive every projection.
    this.#coverage = coverage;
    this.#summary = summary === omittedObservationNotice ? "" : summarized.summary;
    this.#omittedObservationText ||= summarized.omitted || summary === omittedObservationNotice;
    if (this.#charges.length > beforeCharges) await this.#progress?.({ phase: "ready",
      coveredCycles: this.#historicalCoveredCount + coverage.cycleCount, summaryRequests: this.#charges.length });
    this.#check(signal);
    return messages;
  }
  private async summarizeOriginalSource(source: string, coverage: unknown, coveredCount: number,
    summary: string, signal: AbortSignal): Promise<{ summary: string; omitted: boolean }> {
    // Bounded UTF-16 chunks preserve every scalar and offsets. No truncation or
    // prior derived summary is passed off as an original record. Actual summary
    // requests are independently accounted at their own serialized-body seam.
    const summaryMargin = Math.max(128, Math.ceil(this.summaryPolicy.capacityTokens * 0.05));
    // Reserve additional room for the fixed summary-agent instructions/envelope.
    // Measure both JSON quoting layers of each proposed fragment; the actual
    // serialized summary request is still independently checked before fetch.
    const fragmentBudgetBytes = Math.max(0, Math.floor((this.summaryPolicy.capacityTokens
      - this.summaryPolicy.outputReserveTokens - summaryMargin) * 0.8) * this.bytesPerTokenEstimate - 4096);
    let omitted = false;
    for (let offset = 0; offset < source.length;) {
      this.#check(signal);
      const inputForEnd = (end: number) => JSON.stringify({ kind: "fusion.original-context-fragment.v1", coverage,
        previousDerivedSummary: summary || null,
        source: { encoding: "UTF-16 scalar-aligned JSON text", offset, end, total: source.length,
          text: source.slice(offset, end) } });
      let lower = offset; let upper = source.length;
      while (lower < upper) {
        const middle = Math.ceil((lower + upper) / 2);
        if (Buffer.byteLength(JSON.stringify(inputForEnd(middle)), "utf8") <= fragmentBudgetBytes) lower = middle;
        else upper = middle - 1;
      }
      let end = lower;
      const last = source.charCodeAt(end - 1);
      if (last >= 0xd800 && last <= 0xdbff && end < source.length) end--;
      if (end <= offset) {
        if (this.#allowObservationProjection && summary) {
          summary = ""; omitted = true; continue;
        }
        if (this.#allowObservationProjection) return { summary, omitted: true };
        throw new NativeContextError("summary-limit");
      }
      if (this.#charges.length >= 32
        || this.#chargedInput + this.#summaryReservation.capacityTokens > this.#summaryReservation.capacityTokens * 16) {
        if (this.#allowObservationProjection) return { summary, omitted: true };
        throw new NativeContextError("summary-limit");
      }
      const input = inputForEnd(end);
      const chargeIndex = this.#charges.length;
      const charge = Object.freeze({ reservedInputTokens: this.#summaryReservation.capacityTokens,
        reservedOutputTokens: this.#summaryReservation.outputReserveTokens });
      this.#charges.push(charge); this.#chargedInput += charge.reservedInputTokens;
      await this.#progress?.({ phase: "summarizing", coveredCycles: coveredCount,
        summaryRequests: this.#charges.length });
      this.#check(signal);
      // Await the exact operation. Cancellation revokes publication, not lifetime.
      let usageLeaseOpen = true;
      const reportUsage = (usage: NonNullable<ContextSummaryResult["usage"]>) => {
        if (!usageLeaseOpen) return;
        const reported = { ...this.#charges[chargeIndex].reported };
        for (const field of ["inputTokens", "outputTokens", "totalTokens"] as const) {
          const value = usage[field];
          if (value === undefined) continue;
          if (!Number.isSafeInteger(value) || value < 0 || value > 1_000_000_000
            || (reported[field] !== undefined && reported[field] !== value)) {
            throw new NativeContextError("summary-failed");
          }
          reported[field] = value;
        }
        this.#charges[chargeIndex] = Object.freeze({ ...charge,
          ...(Object.keys(reported).length ? { reported: Object.freeze(reported) } : {}) });
      };
      let result: ContextSummaryResult;
      try {
        result = await this.#summarize(input, signal, reportUsage);
        if (result.usage) reportUsage(result.usage);
      } catch (error) {
        if (error instanceof NativeProviderCleanupError) this.#cleanupFailed = true;
        throw error;
      } finally { usageLeaseOpen = false; }
      this.#check(signal);
      if (result.finishReason !== "stop" || !result.text.trim()
        || Buffer.byteLength(result.text, "utf8") > 65_536) throw new NativeContextError("summary-failed");
      summary = result.text; offset = end;
    }
    return { summary, omitted };
  }

}
