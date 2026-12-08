import assert from "node:assert/strict";
import type { UIMessage } from "ai";
import {
  extractModelPresentation,
  sanitizeMessagesForMastra,
  stripHiddenModelReasoning,
} from "../src/lib/chat-message-safety";

assert.equal(stripHiddenModelReasoning("<think>private analysis</think>Visible answer."), "Visible answer.");
assert.equal(stripHiddenModelReasoning("<think>private analysis"), "");
assert.equal(stripHiddenModelReasoning("<thi"), "");
assert.equal(stripHiddenModelReasoning("Normal answer."), "Normal answer.");

assert.deepEqual(extractModelPresentation("<think>Compare both options.</think>**Use the safer path.**"), {
  visibleText: "**Use the safer path.**",
  reasoningText: "Compare both options.",
  reasoningState: "done",
  protocolRequests: [],
});
assert.deepEqual(extractModelPresentation("Answer pending.<think>Still checking"), {
  visibleText: "Answer pending.",
  reasoningText: "Still checking",
  reasoningState: "streaming",
  protocolRequests: [],
});
const protocolPresentation = extractModelPresentation('Let me inspect it.\n<tool_call>\n{"name":"mcp_browser_browser_snapshot","arguments":{}}\n</function>\n</tool_calls>');
assert.equal(protocolPresentation.visibleText, "Let me inspect it.");
assert.equal(protocolPresentation.protocolRequests.length, 1);
assert.equal(protocolPresentation.protocolRequests[0]?.toolName, "mcp_browser_browser_snapshot");

const xmlDocumentationExample = `<p>Example integration payload:</p>

\`\`\`xml
<tool_call>
{"name":"documentExample","arguments":{"visible":true}}
</tool_call>
\`\`\``;
const xmlDocumentationPresentation = extractModelPresentation(xmlDocumentationExample);
assert.equal(xmlDocumentationPresentation.visibleText, xmlDocumentationExample);
assert.equal(xmlDocumentationPresentation.protocolRequests.length, 1);
assert.equal(xmlDocumentationPresentation.protocolRequests[0]?.toolName, "documentExample");

const looseProtocolPresentation = extractModelPresentation('}; {"name":"verifyWorkspace","parameters":{"recoveryMode":"repair","summary":"","commands":[],"workflowRunId":"","retries":0,"commands":[]}}\n\n**Fusion demo smoke passed.**');
assert.equal(looseProtocolPresentation.visibleText, "**Fusion demo smoke passed.**");
assert.equal(looseProtocolPresentation.protocolRequests.length, 1);
assert.equal(looseProtocolPresentation.protocolRequests[0]?.toolName, "verifyWorkspace");
assert.equal(extractModelPresentation('{"name":"documentExample","parameters":{"visible":true}}').visibleText, '{"name":"documentExample","parameters":{"visible":true}}');

const openAiFunctionPresentation = extractModelPresentation(`## Get Repository Context

- **Read Fusion's deterministic repository context plan**

\`\`\`json
{"type":"function","function":{"name":"getRepositoryContext","parameters":{}}}
\`\`\``);
assert.equal(openAiFunctionPresentation.visibleText, `## Get Repository Context

- **Read Fusion's deterministic repository context plan**`);
assert.equal(openAiFunctionPresentation.protocolRequests.length, 1);
assert.equal(openAiFunctionPresentation.protocolRequests[0]?.toolName, "getRepositoryContext");
assert.equal(
  extractModelPresentation('{"type":"function","function":{"name":"documentExample","parameters":{"visible":true}}}').visibleText,
  '{"type":"function","function":{"name":"documentExample","parameters":{"visible":true}}}',
);

const messages: UIMessage[] = [
  { id: "user", role: "user", parts: [{ type: "text", text: "Explain literal <think> tags." }] },
  { id: "assistant", role: "assistant", parts: [
    { type: "reasoning", text: "provider reasoning", state: "done" },
    { type: "text", text: "<think>hidden</think>Here is the result." },
  ] },
];
const sanitized = sanitizeMessagesForMastra(messages);
assert.equal((sanitized[0].parts[0] as { text: string }).text, "Explain literal <think> tags.");
assert.equal((sanitized[1].parts[0] as { text: string }).text, "Here is the result.");
assert.equal(sanitized[1].parts.length, 1);

console.log("Fusion chat reasoning-safety regression passed.");
