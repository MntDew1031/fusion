import type { Processor, ProcessLLMRequestArgs } from "@mastra/core/processors";
import { nativeBrowserResultSchema, nativeBrowserSnapshotResultSchema, type NativeBrowser } from "../../../src/mastra/tools/native-browser-tool-schema";

type Prompt = ProcessLLMRequestArgs["prompt"];
type ToolMessage = Extract<Prompt[number], { role: "tool" }>;
type ToolPart = ToolMessage["content"][number];
type Snapshot = ReturnType<typeof nativeBrowserSnapshotResultSchema.parse>;
type Observation = { part: ToolPart; result: { success: boolean; output: string }; snapshot: Snapshot };

// Small observations cost less than their reference. This is not a context
// capacity estimate: unique page text is never shortened to meet a quota.
const MINIMUM_REPEAT_BYTES = 1_024;

function observation(part: ToolPart, browser: NativeBrowser): Observation | undefined {
  if (part.toolName !== "browser_snapshot" || part.output.type !== "json"
    || !part.toolCallId || part.toolCallId.length > 256) return undefined;
  const result = nativeBrowserResultSchema.safeParse(part.output.value);
  if (!result.success || !result.data.success) return undefined;
  try {
    const snapshot = nativeBrowserSnapshotResultSchema.parse(JSON.parse(result.data.output));
    if ((!browser.tabScoped && snapshot.origin !== browser.origin) || new URL(snapshot.url).origin !== snapshot.origin
      || Buffer.byteLength(snapshot.text, "utf8") < MINIMUM_REPEAT_BYTES) return undefined;
    return { part, result: result.data, snapshot };
  } catch { return undefined; }
}

/** Lossless, per-provider-call view of repeated page text. Original tool results,
 * MessageList, native receipts and canonical chat history are never changed.
 * All unique text and every control/identity remain in the outgoing prompt.
 * An earlier identical text points directly to the latest full occurrence; no
 * chains, hashes-as-equality, summaries, extra inference or cross-run cache.
 */
export function deduplicateNativeBrowserSnapshotText(prompt: Prompt, browser: NativeBrowser): Prompt {
  if (!browser.tools.includes("browser_snapshot")) return prompt;
  const occurrences: Observation[] = [];
  const ids = new Set<string>();
  for (const message of prompt) {
    if (message.role !== "tool") continue;
    for (const part of message.content) {
      // Ambiguous IDs cannot safely be reference targets. Leave the request
      // unchanged so its existing protocol/provider validation can reject it.
      if (ids.has(part.toolCallId)) return prompt;
      ids.add(part.toolCallId);
      const candidate = observation(part, browser);
      if (candidate) occurrences.push(candidate);
    }
  }
  const latestByOrigin = new Map<string, Map<string, Observation>>();
  for (const item of occurrences) {
    let latestByText = latestByOrigin.get(item.snapshot.origin);
    if (!latestByText) {
      latestByText = new Map();
      latestByOrigin.set(item.snapshot.origin, latestByText);
    }
    latestByText.set(item.snapshot.text, item);
  }
  const replacements = new Map<ToolPart, ToolPart>();
  for (const item of occurrences) {
    const latest = latestByOrigin.get(item.snapshot.origin)!.get(item.snapshot.text)!;
    if (latest === item) continue;
    const snapshot = {
      ...item.snapshot,
      text: "[Repeated page text. The complete identical text is in the snapshot identified by textReference.]",
      textReference: {
        kind: "identical-browser-snapshot-text",
        toolCallId: latest.part.toolCallId,
        utf8Bytes: Buffer.byteLength(item.snapshot.text, "utf8"),
      },
    };
    replacements.set(item.part, { ...item.part, output: {
      type: "json", value: { ...item.result, output: JSON.stringify(snapshot) },
    } });
  }
  if (!replacements.size) return prompt;
  return prompt.map(message => message.role === "tool"
    ? { ...message, content: message.content.map(part => replacements.get(part) ?? part) }
    : message);
}

export function nativeBrowserSnapshotContextProcessor(browser: NativeBrowser): Processor & {
  processLLMRequest: NonNullable<Processor["processLLMRequest"]>;
} {
  return {
    id: "native-browser-snapshot-context",
    processLLMRequest({ prompt }) {
      return { prompt: deduplicateNativeBrowserSnapshotText(prompt, browser) };
    },
  };
}
