import assert from "node:assert/strict";
import type { AgentRun } from "@mastra/core/agent";
import type { UIMessage } from "ai";
// @ts-expect-error Node's strip-types runner requires the explicit TypeScript extension.
import { companionApprovalAvailability, getApprovalTargets, mergeSuspendedApprovals, recoveredApprovalCount, suspendedApprovalWorkspace } from "../src/lib/suspended-approval.ts";

const run: AgentRun = {
  runId: "11111111-1111-4111-8111-111111111111",
  status: "suspended",
  threadId: "thread-a",
  resourceId: "resource-a",
  suspendedAt: new Date("2026-08-12T12:00:00Z"),
  toolCalls: [{
    toolCallId: "call-edit-1",
    toolName: "apply-code-change",
    args: {
      path: "src/app.tsx",
      language: "typescript",
      mode: "overwrite",
      explanation: "Prove durable approval recovery.",
      content: "export const recovered = true;\n",
    },
    requiresApproval: true,
  }, {
    toolCallId: "call-read-1",
    toolName: "read-editor-state",
    args: {},
    requiresApproval: false,
  }],
};

const staleHistory: UIMessage[] = [{
  id: "user-1",
  role: "user",
  parts: [{ type: "text", text: "Make the change." }],
}, {
  id: "stale-approval-copy",
  role: "assistant",
  parts: [{
    type: "tool-applyCodeChange",
    toolCallId: "call-edit-1",
    state: "approval-requested",
    input: run.toolCalls[0].args,
    approval: { id: "non-durable-id" },
  }],
}];

const restored = mergeSuspendedApprovals(staleHistory, [run]);
assert.equal(restored.length, 2, "the stale in-memory card is replaced, not duplicated");
const restoredMessage = restored.at(-1);
assert.ok(restoredMessage);
assert.equal(recoveredApprovalCount(restoredMessage), 1);
assert.equal(restoredMessage.parts.length, 1);
const restoredPart = restoredMessage.parts[0];
assert.equal(restoredPart.type, "tool-applyCodeChange");
assert.equal("toolCallId" in restoredPart ? restoredPart.toolCallId : null, "call-edit-1");
assert.equal(
  "approval" in restoredPart && restoredPart.approval ? restoredPart.approval.id : null,
  "11111111-1111-4111-8111-111111111111::call-edit-1",
  "Mastra receives the exact composite durable approval identity",
);

const completedHistory: UIMessage[] = [{
  id: "completed",
  role: "assistant",
  parts: [{
    type: "tool-applyCodeChange",
    toolCallId: "call-edit-1",
    state: "output-available",
    input: run.toolCalls[0].args,
    output: { applied: true },
  }],
}];
assert.deepEqual(
  mergeSuspendedApprovals(completedHistory, [run]),
  completedHistory,
  "a terminal tool result wins over a stale suspended snapshot",
);

const dynamic = mergeSuspendedApprovals([], [{
  ...run,
  runId: "22222222-2222-4222-8222-222222222222",
  toolCalls: [{
    toolCallId: "call-custom-1",
    toolName: "custom-provider-action",
    args: { value: 1 },
    requiresApproval: true,
  }],
}]).at(-1)?.parts[0];
assert.equal(dynamic?.type, "dynamic-tool");
assert.equal(dynamic && "toolName" in dynamic ? dynamic.toolName : null, "custom-provider-action");

const pendingApproval: UIMessage = {
  id: "reply-approval",
  role: "assistant",
  parts: [{
    type: "dynamic-tool",
    toolName: "custom-provider-action",
    toolCallId: "call-edit-1",
    state: "approval-responded",
    input: {},
    approval: { id: `${run.runId}::call-edit-1`, approved: true },
  }],
};
const finalAssistant: UIMessage = { id: "next-assistant", role: "assistant", parts: [] };
const targets = getApprovalTargets([pendingApproval, finalAssistant]);
assert.equal(targets.size, 1, "pending approvals in earlier assistant messages are included");
assert.equal(companionApprovalAvailability(targets, [run]), "code-workspace", "the persisted tool identity determines scope");
assert.equal(companionApprovalAvailability(targets, []), "stale", "unverified targets fail closed");
assert.equal(companionApprovalAvailability(targets, [{
  ...run,
  toolCalls: [{ ...run.toolCalls[0], toolName: "writeMemoryVault" }],
}]), "available", "known companion approvals remain available");
const ownerRun = { ...run, threadId: "thread", resourceId: "owner" };
const originatingServer = "server-fixture-origin";
const movedServer = "server-fixture-moved";
const originScope = { threadId: "thread", resourceId: "owner", workspaceKey: originatingServer, workspaceRoot: "." };
const loadSnapshot = async (runId: string) => ({
  runId,
  status: "suspended",
  requestContext: { "memory-vault": { workspaceKey: originatingServer }, "workspace-root": "." },
});
assert.equal(await suspendedApprovalWorkspace(targets, [ownerRun], originScope, loadSnapshot), "available");
assert.equal(await suspendedApprovalWorkspace(targets, [ownerRun], { ...originScope, workspaceKey: movedServer }, loadSnapshot), "server-changed",
  "a run that suspends after a move keeps its originating server");
assert.equal(await suspendedApprovalWorkspace(targets, [ownerRun], { ...originScope, workspaceRoot: "different-worktree" }, loadSnapshot), "server-changed");
assert.equal(await suspendedApprovalWorkspace(targets, [ownerRun], originScope, async () => null), "stale");
assert.equal(await suspendedApprovalWorkspace(targets, [{ ...ownerRun, resourceId: "another-owner" }], originScope, async () => {
  throw new Error("foreign snapshots must not be read");
}), "stale");

console.log("approval recovery regression passed: durable identity, static and dynamic tools, deduplication, and terminal-state precedence");
