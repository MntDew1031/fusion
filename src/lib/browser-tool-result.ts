type BrowserToolContent = {
  readonly type?: unknown;
  readonly text?: unknown;
};

const MCP_CALL_TOOL_CONTENT = Symbol.for("mastra.mcp.callToolContent");

function contentBlocks(result: unknown): readonly BrowserToolContent[] {
  if (!result || typeof result !== "object") return [];
  const record = result as Record<PropertyKey, unknown>;
  if (Array.isArray(record.content)) return record.content as BrowserToolContent[];
  return Array.isArray(record[MCP_CALL_TOOL_CONTENT])
    ? record[MCP_CALL_TOOL_CONTENT] as BrowserToolContent[]
    : [];
}

function nestedContentText(value: string) {
  const trimmed = value.trim();
  if (!trimmed.startsWith("{") || !trimmed.endsWith("}")) return null;
  try {
    const parsed = JSON.parse(trimmed) as unknown;
    return contentBlocks(parsed).length > 0 ? browserToolText(parsed) : null;
  } catch {
    return null;
  }
}

/**
 * Mastra MCP clients expose author content either as a CallToolResult or as a
 * non-enumerable symbol attached to structured output. A proxied MCP server
 * can add one more JSON envelope around a CallToolResult. Normalize all three
 * forms so browser chrome and agents receive the actual Playwright text.
 */
export function browserToolText(result: unknown): string {
  if (typeof result === "string") return nestedContentText(result) ?? result;
  return contentBlocks(result).flatMap((part) => {
    if (part.type !== "text" || typeof part.text !== "string") return [];
    return [nestedContentText(part.text) ?? part.text];
  }).join("\n");
}

/** Preserve structured outputs while flattening unstructured MCP proxy
 * results before they cross another MCPServer boundary. */
export function browserProxyResult(result: unknown, hasOutputSchema: boolean) {
  if (hasOutputSchema) return result;
  const text = browserToolText(result);
  return text || result;
}
