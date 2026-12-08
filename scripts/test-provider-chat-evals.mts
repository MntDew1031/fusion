import assert from "node:assert/strict";
import type { UIMessage } from "ai";
import {
  extractModelPresentation,
  sanitizeMessagesForMastra,
} from "../src/lib/chat-message-safety";
import { projectChatMessageParts } from "../src/lib/chat-message-parts";
import type { ChatMessage } from "../src/lib/chat-ui-types";

interface TextProtocolFixture {
  readonly provider: string;
  readonly payload: string;
  readonly visibleText: string;
  readonly reasoningText: string;
  readonly toolName: string | null;
}

const textProtocolFixtures: readonly TextProtocolFixture[] = [
  {
    provider: "constrained local OpenAI-compatible",
    payload: "<think>Inspect the page first.</think>Checking the shared browser.\n<tool_call>\n{\"name\":\"mcp_browser_browser_snapshot\",\"arguments\":{}}\n</tool_call>",
    visibleText: "Checking the shared browser.",
    reasoningText: "Inspect the page first.",
    toolName: "mcp_browser_browser_snapshot",
  },
  {
    provider: "LiteLLM OpenAI-compatible",
    payload: "I will inspect the repository.\n{\"type\":\"function\",\"function\":{\"name\":\"getRepositoryContext\",\"arguments\":{}}}",
    visibleText: "I will inspect the repository.",
    reasoningText: "",
    toolName: "getRepositoryContext",
  },
  {
    provider: "Codex documentation answer",
    payload: "Ordinary example:\n\n```xml\n<tool_call>\n{\"name\":\"documentExample\",\"arguments\":{}}\n</tool_call>\n```",
    visibleText: "Ordinary example:\n\n```xml\n<tool_call>\n{\"name\":\"documentExample\",\"arguments\":{}}\n</tool_call>\n```",
    reasoningText: "",
    toolName: "documentExample",
  },
];

for (const fixture of textProtocolFixtures) {
  const presentation = extractModelPresentation(fixture.payload);
  assert.equal(presentation.visibleText, fixture.visibleText, `${fixture.provider} visible text`);
  assert.equal(presentation.reasoningText, fixture.reasoningText, `${fixture.provider} reasoning`);
  assert.equal(presentation.protocolRequests.length, 1, `${fixture.provider} protocol count`);
  assert.equal(presentation.protocolRequests[0]?.toolName, fixture.toolName, `${fixture.provider} tool name`);
}

const replayedNativeParts: ChatMessage["parts"] = [
  { type: "text", text: "I inspected the active file." },
  { type: "tool-readEditor", toolCallId: "native-read-1", state: "input-available", input: {} },
  { type: "tool-readEditor", toolCallId: "native-read-1", state: "output-available", input: {}, output: { content: "export {}" } },
];
const projected = projectChatMessageParts(replayedNativeParts);
assert.equal(projected.length, 2, "native provider replay keeps text and only the newest tool state");
assert.equal(projected[1]?.originalIndex, 2, "the terminal native tool state remains authoritative");

const providerHistory: UIMessage[] = [{
  id: "claude-mixed-content",
  role: "assistant",
  parts: [
    { type: "reasoning", text: "private provider reasoning", state: "done" },
    { type: "text", text: "Visible Claude answer." },
    {
      type: "tool-runTerminalCommand",
      toolCallId: "malformed-output-1",
      state: "output-error",
      input: { command: "false" },
      errorText: "untrusted provider stack trace",
    },
  ],
}];
const sanitizedHistory = sanitizeMessagesForMastra(providerHistory);
assert.equal(sanitizedHistory[0]?.parts.length, 2, "reasoning is excluded and failed output is retained safely");
assert.deepEqual(sanitizedHistory[0]?.parts[0], { type: "text", text: "Visible Claude answer." });
assert.match(
  (sanitizedHistory[0]?.parts[1] as { readonly text: string }).text,
  /previous run terminal command action failed/i,
  "malformed provider output becomes bounded recovery context",
);
assert.doesNotMatch(
  JSON.stringify(sanitizedHistory),
  /untrusted provider stack trace|private provider reasoning/,
  "private reasoning and raw malformed output must not enter model history",
);

console.log("Fusion provider protocol and mixed-content eval fixtures passed.");
