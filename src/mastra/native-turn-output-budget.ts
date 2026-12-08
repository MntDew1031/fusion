import { accountSerializedProviderBody, MAX_LEGACY_OUTPUT_RESERVE_TOKENS, MAX_OUTPUT_RESERVE_TOKENS, type ContextBudgetPolicy, type NativeWireEstimateRatio } from "./native-context-budget";
import { NativeContextError } from "./native-context-cycles";
import { reportedNativeTokenUsage } from "./native-token-usage";

export const NATIVE_TURN_OUTPUT_BUDGET = Object.freeze({ version: 1, minimumTokens: 64, maximumTokens: 65_536 });

export class NativeTurnOutputBudgetError extends Error {
  readonly code: "exhausted" | "overrun";
  constructor(code: "exhausted" | "overrun") {
    super(`Native generation output allowance ${code}.`);
    this.name = "NativeTurnOutputBudgetError";
    this.code = code;
  }
}

/** Admission charges are not provider usage. Missing/failed usage keeps its reservation. */
export class NativeTurnOutputBudget {
  private charged = 0;
  private closed = false;
  private failure?: "exhausted" | "overrun";
  private readonly maximum: number;
  constructor(maximum: number) {
    this.maximum = maximum;
    if (!Number.isSafeInteger(maximum) || maximum < NATIVE_TURN_OUTPUT_BUDGET.minimumTokens
      || maximum > NATIVE_TURN_OUTPUT_BUDGET.maximumTokens) throw new Error("Invalid native generation output allowance.");
  }

  invocation(): NativeTurnOutputInvocation { return new NativeTurnOutputInvocation(this); }
  close() { this.closed = true; }
  assertWithinAllowance() { if (this.failure) throw new NativeTurnOutputBudgetError(this.failure); }

  reserve(requested: number, validate: (amount: number) => void) {
    if (!Number.isSafeInteger(requested) || requested < 64 || requested > MAX_OUTPUT_RESERVE_TOKENS) throw new Error("Native per-call output limit is invalid.");
    this.assertWithinAllowance();
    if (this.closed) throw new Error("Native generation output allowance is closed.");
    const amount = Math.min(requested, this.maximum - this.charged);
    if (amount < NATIVE_TURN_OUTPUT_BUDGET.minimumTokens) {
      this.failure = "exhausted";
      throw new NativeTurnOutputBudgetError("exhausted");
    }
    validate(amount);
    this.charged += amount;
    let settled = false;
    let observed = amount;
    return {
      amount,
      observe: (rawUsage: unknown) => {
        const output = reportedNativeTokenUsage(rawUsage).outputTokens;
        if (output !== undefined && output > observed) {
          this.charged += output - observed;
          observed = output;
          this.failure = "overrun";
          throw new NativeTurnOutputBudgetError("overrun");
        }
      },
      complete: (rawUsage: unknown) => {
        if (settled || this.closed) return;
        settled = true;
        const output = reportedNativeTokenUsage(rawUsage).outputTokens;
        if (output !== undefined && output <= amount && !this.failure) this.charged -= amount - output;
      },
      close: () => { settled = true; },
    };
  }
}

/** Exactly one SDK invocation owns this reservation, even when preparation runs summaries. */
export class NativeTurnOutputInvocation {
  private reservation?: ReturnType<NativeTurnOutputBudget["reserve"]>;
  private closed = false;
  private readonly budget: NativeTurnOutputBudget;
  constructor(budget: NativeTurnOutputBudget) { this.budget = budget; }

  dispatch(body: string, policy?: ContextBudgetPolicy, ratio: NativeWireEstimateRatio = 4): string {
    if (this.closed || this.reservation) throw new Error("Native output reservation cannot be dispatched twice.");
    if (Buffer.byteLength(body, "utf8") > 8_388_608) throw new Error("Native model request is too large.");
    const parsed = JSON.parse(body);
    const maximum = Math.max(MAX_LEGACY_OUTPUT_RESERVE_TOKENS, policy?.outputReserveTokens ?? 0);
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)
      || !Number.isSafeInteger(parsed.max_tokens) || parsed.max_tokens < 64 || parsed.max_tokens > maximum
      || Object.hasOwn(parsed, "max_completion_tokens")) throw new Error("Native per-call output limit is invalid.");
    let clamped = body;
    this.reservation = this.budget.reserve(parsed.max_tokens, amount => {
      clamped = JSON.stringify({ ...parsed, max_tokens: amount });
      if (policy && !accountSerializedProviderBody(clamped,
        { ...policy, outputReserveTokens: amount }, ratio).isAdmitted) throw new NativeContextError("context-exceeded");
    });
    return clamped;
  }

  observe(rawUsage: unknown) { this.reservation?.observe(rawUsage); }
  complete(rawUsage: unknown) {
    if (!this.closed) { this.observe(rawUsage); this.reservation?.complete(rawUsage); }
    this.close();
  }
  close() { this.closed = true; this.reservation?.close(); }
}
