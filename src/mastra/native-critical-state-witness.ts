import { NATIVE_WORKSPACE_MAX_CALLS } from "./tools/native-workspace-tool-schema";
import { NATIVE_BROWSER_MAX_CALLS } from "./tools/native-browser-tool-schema";

export class NativeCriticalStateWitnessError extends Error {
  constructor() { super("Critical tool history request verification failed."); this.name = "NativeCriticalStateWitnessError"; }
}

/** Request-owned proof of exact text in the local fetch body after HTTP response headers arrive. */
export class NativeCriticalStateWitness {
  private invocation = 0;
  private readonly expectedText: string;
  readonly receiptCount: number;
  private readonly maximumInvocations: number;
  private readonly publish: (invocation: number, receiptCount: number) => Promise<void>;
  constructor(expectedText: string, receiptCount: number, maximumInvocations: number,
    publish: (invocation: number, receiptCount: number) => Promise<void>) {
    if (!expectedText || !Number.isSafeInteger(receiptCount) || receiptCount < 1 || receiptCount > 512
      || !Number.isSafeInteger(maximumInvocations) || maximumInvocations < 1 || maximumInvocations > NATIVE_WORKSPACE_MAX_CALLS + NATIVE_BROWSER_MAX_CALLS + 1) {
      throw new NativeCriticalStateWitnessError();
    }
    this.expectedText = expectedText;
    this.receiptCount = receiptCount;
    this.maximumInvocations = maximumInvocations;
    this.publish = publish;
  }

  verify(body: string): number {
    try {
      const messages: unknown = JSON.parse(body).messages;
      if (!Array.isArray(messages)) throw new NativeCriticalStateWitnessError();
      let copies = 0;
      let assistantCopies = 0;
      for (const candidate of messages) {
        if (!candidate || typeof candidate !== "object" || Array.isArray(candidate)) throw new NativeCriticalStateWitnessError();
        const message = candidate as { role?: unknown; content?: unknown; tool_calls?: unknown };
        if (!["system", "user", "assistant", "tool"].includes(String(message.role))) {
          throw new NativeCriticalStateWitnessError();
        }
        let content: string;
        if (typeof message.content === "string") content = message.content;
        else if (Array.isArray(message.content)) {
          content = message.content.map(part => {
            if (!part || typeof part !== "object" || Array.isArray(part)
              || part.type !== "text" || typeof part.text !== "string"
              || Object.keys(part).length !== 2) throw new NativeCriticalStateWitnessError();
            return part.text;
          }).join("");
        } else if (message.role === "assistant" && (message.content === null || message.content === undefined)
          && Array.isArray(message.tool_calls) && message.tool_calls.length > 0) content = "";
        else throw new NativeCriticalStateWitnessError();
        let from = 0;
        while (true) {
          const index = content.indexOf(this.expectedText, from);
          if (index < 0) break;
          copies += 1;
          if (message.role === "assistant") assistantCopies += 1;
          from = index + 1;
        }
      }
      if (copies !== 1 || assistantCopies !== 1 || this.invocation >= this.maximumInvocations) {
        throw new NativeCriticalStateWitnessError();
      }
      return ++this.invocation;
    } catch { throw new NativeCriticalStateWitnessError(); }
  }

  async responded(invocation: number, signal?: AbortSignal | null) {
    try {
      signal?.throwIfAborted();
      await this.publish(invocation, this.receiptCount);
      signal?.throwIfAborted();
    } catch { throw new NativeCriticalStateWitnessError(); }
  }
}
