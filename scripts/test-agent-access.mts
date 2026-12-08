import assert from "node:assert/strict";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { agentAccessAllowed, capAgentAccessMode, capUserToolPolicy, DEFAULT_USER_TOOL_POLICY, maximumToolPolicy, requiresAgentApproval } from "../src/lib/agent-access.ts";

const editTools = ["applyCodeChange", "multiFileImplementation", "mastra_workspace_write_file", "writeMemoryVault"];

for (const toolName of editTools) {
  assert.equal(requiresAgentApproval(toolName, "ask"), true, `${toolName} should pause in Ask mode`);
  assert.equal(requiresAgentApproval(toolName, "approve-edits"), false, `${toolName} should run in Approve for Me mode`);
  assert.equal(requiresAgentApproval(toolName, "full-access"), false, `${toolName} should run in Full Access mode`);
}

assert.equal(requiresAgentApproval("runTerminalCommand", "ask"), true);
assert.equal(requiresAgentApproval("runTerminalCommand", "approve-edits"), true);
assert.equal(requiresAgentApproval("runTerminalCommand", "full-access"), false);
assert.equal(requiresAgentApproval("verifyWorkspace", "ask"), true);
assert.equal(requiresAgentApproval("verifyWorkspace", "approve-edits"), true);
assert.equal(requiresAgentApproval("verifyWorkspace", "full-access"), false);
assert.equal(requiresAgentApproval("readEditor", "ask"), false);
assert.equal(requiresAgentApproval("readEditor", "approve-edits"), false);
assert.equal(requiresAgentApproval("readEditor", "full-access"), false);

const askForEdits = { ...DEFAULT_USER_TOOL_POLICY, fileEdits: "ask" as const };
const allowChecks = { ...DEFAULT_USER_TOOL_POLICY, verification: "allow" as const };
const allowCommands = { ...DEFAULT_USER_TOOL_POLICY, agentCommands: "allow" as const };
assert.equal(requiresAgentApproval("applyCodeChange", "approve-edits", askForEdits), true);
assert.equal(requiresAgentApproval("verifyWorkspace", "approve-edits", allowChecks), false);
assert.equal(requiresAgentApproval("runTerminalCommand", "approve-edits", allowCommands), false);
assert.equal(requiresAgentApproval("runTerminalCommand", "ask", allowCommands), true);
assert.equal(requiresAgentApproval("runTerminalCommand", "full-access", DEFAULT_USER_TOOL_POLICY), false);

assert.deepEqual(maximumToolPolicy("ask"), {
  version: 1,
  fileEdits: "ask",
  verification: "ask",
  agentCommands: "ask",
});
assert.deepEqual(capUserToolPolicy({
  version: 1,
  fileEdits: "allow",
  verification: "allow",
  agentCommands: "allow",
}, "approve-edits"), {
  version: 1,
  fileEdits: "allow",
  verification: "ask",
  agentCommands: "ask",
});
assert.equal(capAgentAccessMode("full-access", "ask"), "ask");
assert.equal(capAgentAccessMode("full-access", "approve-edits"), "approve-edits");
assert.equal(capAgentAccessMode("ask", "approve-edits"), "ask");
assert.equal(agentAccessAllowed("approve-edits", "ask"), false);
assert.equal(agentAccessAllowed("ask", "ask"), true);

console.log("Agent access policy regression passed.");
