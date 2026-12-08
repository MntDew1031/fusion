import type { UIMessage } from "ai";

const THINK_TAG = "<think>";
const FUSION_TOOL_NAMES = new Set([
  "getRepositoryContext",
  "get-repository-context",
  "readEditor",
  "read-editor-state",
  "applyCodeChange",
  "apply-code-change",
  "runTerminalCommand",
  "run-terminal-command",
  "verifyWorkspace",
  "verify-workspace",
  "inspectMemoryVault",
  "inspect-memory-vault",
  "writeMemoryVault",
  "write-memory-vault",
  "multiFileImplementation",
  "multi-file-implementation",
]);

export interface ModelProtocolRequest {
  readonly toolName: string | null;
  readonly raw: string;
}

export interface ModelPresentation {
  readonly visibleText: string;
  readonly reasoningText: string;
  readonly reasoningState: "done" | "streaming";
  readonly protocolRequests: readonly ModelProtocolRequest[];
}

function stripTrailingThinkPrefix(text: string) {
  const lower = text.toLowerCase();
  for (let length = THINK_TAG.length - 1; length > 0; length -= 1) {
    if (lower.endsWith(THINK_TAG.slice(0, length))) return text.slice(0, -length);
  }
  return text;
}

function toolNameFromProtocol(raw: string) {
  const jsonName = /["']name["']\s*:\s*["']([^"']+)["']/i.exec(raw)?.[1];
  const xmlName = /<tool_name>\s*([^<]+?)\s*<\/tool_name>/i.exec(raw)?.[1];
  return (jsonName ?? xmlName)?.trim() || null;
}

function isKnownProtocolTool(toolName: string) {
  return FUSION_TOOL_NAMES.has(toolName) || toolName.startsWith("mcp_");
}

function jsonObjectEnd(text: string, start: number) {
  let depth = 0;
  let quote: '"' | "'" | null = null;
  let escaped = false;
  for (let index = start; index < text.length; index += 1) {
    const character = text[index];
    if (quote) {
      if (escaped) {
        escaped = false;
      } else if (character === "\\") {
        escaped = true;
      } else if (character === quote) {
        quote = null;
      }
      continue;
    }
    if (character === '"' || character === "'") {
      quote = character;
      continue;
    }
    if (character === "{") depth += 1;
    if (character !== "}") continue;
    depth -= 1;
    if (depth === 0) return index + 1;
  }
  return text.length;
}

function protocolRemovalRange(text: string, objectStart: number, objectEnd: number) {
  const lineStart = text.lastIndexOf("\n", objectStart - 1) + 1;
  const leadingDebris = text.slice(lineStart, objectStart);
  let removalStart = /^[\s;\]}),]*$/.test(leadingDebris) ? lineStart : objectStart;
  let removalEnd = objectEnd;

  const previousLineEnd = Math.max(0, lineStart - 1);
  const previousLineStart = text.lastIndexOf("\n", previousLineEnd - 1) + 1;
  if (/^\s*```(?:json|javascript|js|typescript|ts)?\s*$/i.test(text.slice(previousLineStart, previousLineEnd))) {
    removalStart = previousLineStart;
    const closingFence = /^\s*```\s*(?:\n|$)/.exec(text.slice(objectEnd));
    if (closingFence) removalEnd = objectEnd + closingFence[0].length;
  }

  return { removalEnd, removalStart };
}

function stripOpenAiFunctionEnvelopes(text: string, protocolRequests: ModelProtocolRequest[]) {
  let visible = text;
  let cursor = 0;
  while (cursor < visible.length) {
    const match = /["']type["']\s*:\s*["']function["']/i.exec(visible.slice(cursor));
    if (!match) break;
    const typeIndex = cursor + (match.index ?? 0);
    const objectStart = visible.lastIndexOf("{", typeIndex);
    if (objectStart < 0 || !/^\{\s*$/.test(visible.slice(objectStart, typeIndex))) {
      cursor = typeIndex + match[0].length;
      continue;
    }
    const objectEnd = jsonObjectEnd(visible, objectStart);
    const rawObject = visible.slice(objectStart, objectEnd);
    const toolName = toolNameFromProtocol(rawObject);
    if (
      !toolName
      || !isKnownProtocolTool(toolName)
      || !/["']function["']\s*:\s*\{/i.test(rawObject)
      || !/["'](?:arguments|parameters)["']\s*:/i.test(rawObject)
    ) {
      cursor = typeIndex + match[0].length;
      continue;
    }
    const { removalEnd, removalStart } = protocolRemovalRange(visible, objectStart, objectEnd);
    protocolRequests.push({ raw: visible.slice(removalStart, removalEnd), toolName });
    const before = visible.slice(0, removalStart).trimEnd();
    const after = visible.slice(removalEnd).trimStart();
    visible = before && after ? `${before}\n\n${after}` : before || after;
    cursor = removalStart;
  }
  return visible;
}

function stripLooseProtocolRequests(text: string, protocolRequests: ModelProtocolRequest[]) {
  let visible = text;
  let cursor = 0;
  while (cursor < visible.length) {
    const match = /["']name["']\s*:\s*["']([^"']+)["']/i.exec(visible.slice(cursor));
    if (!match || !match[1]) break;
    const nameIndex = cursor + (match.index ?? 0);
    const toolName = match[1].trim();
    if (!isKnownProtocolTool(toolName)) {
      cursor = nameIndex + match[0].length;
      continue;
    }
    const objectStart = visible.lastIndexOf("{", nameIndex);
    if (objectStart < 0 || !/^\{\s*$/.test(visible.slice(objectStart, nameIndex))) {
      cursor = nameIndex + match[0].length;
      continue;
    }
    const objectEnd = jsonObjectEnd(visible, objectStart);
    const rawObject = visible.slice(objectStart, objectEnd);
    if (!/["'](?:arguments|parameters)["']\s*:/i.test(rawObject)) {
      cursor = nameIndex + match[0].length;
      continue;
    }
    const { removalEnd, removalStart } = protocolRemovalRange(visible, objectStart, objectEnd);
    protocolRequests.push({ raw: visible.slice(removalStart, removalEnd), toolName });
    const before = visible.slice(0, removalStart).trimEnd();
    const after = visible.slice(removalEnd).trimStart();
    visible = before && after ? `${before}\n\n${after}` : before || after;
    cursor = removalStart;
  }
  return visible;
}

function stripXmlProtocolRequests(text: string, protocolRequests: ModelProtocolRequest[]) {
  return text.replace(/<tool_call>[\s\S]*?(?:<\/tool_calls?>|$)/gi, (raw) => {
    const toolName = toolNameFromProtocol(raw);
    protocolRequests.push({ raw, toolName });
    // Text never becomes an executable tool event. Withhold only envelopes
    // that target a real Fusion/MCP capability; keep unknown examples visible
    // so documentation and code review are not silently damaged.
    return toolName && isKnownProtocolTool(toolName) ? "" : raw;
  });
}

/**
 * Separates provider-neutral answer text from two local-provider fallbacks:
 * literal `<think>` blocks and tool-call XML emitted as ordinary text. Native
 * AI SDK reasoning and tool parts remain structured and bypass this parser.
 */
export function extractModelPresentation(text: string): ModelPresentation {
  const reasoning: string[] = [];
  let visible = "";
  let cursor = 0;
  let reasoningState: ModelPresentation["reasoningState"] = "done";
  const lower = text.toLowerCase();

  while (cursor < text.length) {
    const open = lower.indexOf(THINK_TAG, cursor);
    if (open < 0) {
      visible += text.slice(cursor);
      break;
    }
    visible += text.slice(cursor, open);
    const contentStart = open + THINK_TAG.length;
    const close = lower.indexOf("</think>", contentStart);
    if (close < 0) {
      reasoning.push(text.slice(contentStart));
      reasoningState = "streaming";
      cursor = text.length;
      break;
    }
    reasoning.push(text.slice(contentStart, close));
    cursor = close + "</think>".length;
  }

  visible = stripTrailingThinkPrefix(visible.replace(/<\/?think>/gi, ""));
  const protocolRequests: ModelProtocolRequest[] = [];
  visible = stripXmlProtocolRequests(visible, protocolRequests);
  visible = stripOpenAiFunctionEnvelopes(visible, protocolRequests);
  visible = stripLooseProtocolRequests(visible, protocolRequests);

  return {
    visibleText: visible.trimEnd(),
    reasoningText: reasoning.map((entry) => entry.trim()).filter(Boolean).join("\n\n"),
    reasoningState,
    protocolRequests,
  };
}

/**
 * Some OpenAI-compatible local models serialize private reasoning inside
 * literal <think> tags instead of the provider reasoning channel. Keep that
 * material out of the visible transcript and out of future model history.
 * An unfinished block is withheld while streaming so it never flashes in UI.
 */
export function stripHiddenModelReasoning(text: string) {
  return extractModelPresentation(text).visibleText;
}

function isFailedToolPart(part: UIMessage["parts"][number]) {
  if (typeof part !== "object" || part === null || !("state" in part)) return false;
  if (part.state !== "output-error") return false;
  if (typeof part.type !== "string") return false;
  return part.type === "dynamic-tool" || part.type.startsWith("tool-");
}

/**
 * Mastra's observational-memory token counter currently rejects AI SDK tool
 * parts in the `output-error` state. Keep the useful conversation context but
 * replace those transport-specific parts before they enter the memory pipeline.
 */
export function sanitizeMessagesForMastra<Message extends UIMessage>(
  messages: Message[],
  { preserveReasoning = false } = {},
): Message[] {
  return messages.map((message) => {
    const parts = message.parts.flatMap((part) => {
      if (message.role === "assistant" && part.type === "reasoning") return preserveReasoning ? [part] : [];
      if (message.role === "assistant" && part.type === "text") {
        const { visibleText, reasoningText, reasoningState } = extractModelPresentation(part.text);
        const textPart = { ...part, text: visibleText };
        if (!preserveReasoning || !reasoningText) return [textPart];
        return [{ type: "reasoning" as const, text: reasoningText, state: reasoningState }, textPart];
      }
      if (!isFailedToolPart(part)) return [part];
      const toolName = part.type === "dynamic-tool"
        ? "tool"
        : part.type.slice("tool-".length).replaceAll(/([a-z])([A-Z])/g, "$1 $2").toLowerCase();
      return [{
        type: "text" as const,
        text: `[A previous ${toolName || "tool"} action failed. Retry it from the current workspace state if it is still needed.]`,
      }];
    });
    return { ...message, parts };
  });
}
