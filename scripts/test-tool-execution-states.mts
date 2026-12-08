import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import type { AgentRun } from "@mastra/core/agent";
import type { UIMessage } from "ai";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { toolExecutionState } from "../src/lib/chat-ui-types.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { mergeSuspendedApprovals, recoveredApprovalCount } from "../src/lib/suspended-approval.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { toolExecutionReceipt, toolExecutionRetryLabel, toolExecutionRetryRequest } from "../src/lib/tool-execution-receipt.ts";

const lifecycle = [
  ["input-streaming", "running", "Receiving input"],
  ["input-available", "running", "Running"],
  ["approval-requested", "approval", "Approval needed"],
  ["approval-responded", "running", "Resuming"],
  ["output-available", "complete", "Completed"],
  ["output-error", "failed", "Failed"],
  ["output-denied", "denied", "Rejected"],
] as const;

for (const [state, phase, label] of lifecycle) {
  const projection = toolExecutionState(state);
  assert.equal(projection.phase, phase, `${state} should project one deterministic phase`);
  assert.equal(projection.label, label, `${state} should keep one stable user label`);
}

const completedReceipt = toolExecutionReceipt({ toolCallId: "apply-1", state: "output-available", approval: { approved: true } });
assert.deepEqual(completedReceipt, {
  id: completedReceipt.id,
  result: "succeeded",
  decision: "approved",
  retry: "not-needed",
  terminal: true,
});
assert.equal(toolExecutionReceipt({ toolCallId: "apply-1", state: "output-available", approval: { approved: true } }).id, completedReceipt.id);
assert.notEqual(toolExecutionReceipt({ toolCallId: "apply-2", state: "output-available" }).id, completedReceipt.id);
const failedReceipt = toolExecutionReceipt({ toolCallId: "terminal-1", state: "output-error" });
assert.deepEqual(failedReceipt, {
  id: failedReceipt.id,
  result: "failed",
  decision: "unknown",
  retry: "retry-available",
  terminal: true,
});
assert.equal(toolExecutionRetryLabel("retry-available"), "Retry eligible");
const failedRetry = toolExecutionRetryRequest(failedReceipt, "Run terminal command");
assert.ok(failedRetry, "failed tools should offer an explicit governed retry turn");
assert.equal(failedRetry.receiptId, failedReceipt.id);
assert.equal(failedRetry.requiresFreshApproval, false);
assert.match(failedRetry.prompt, /Inspect the current workspace state/);
assert.match(failedRetry.prompt, /Do not replay the previous tool call or reuse its approval/);
assert.match(failedRetry.prompt, /Request fresh approval before every mutation/);
const deniedReceipt = toolExecutionReceipt({ toolCallId: "edit-denied", state: "output-denied" });
assert.equal(deniedReceipt.retry, "fresh-approval-required");
const deniedRetry = toolExecutionRetryRequest(deniedReceipt, "Apply code change");
assert.ok(deniedRetry, "denied mutations should be retryable only through a new governed turn");
assert.equal(deniedRetry.requiresFreshApproval, true);
assert.equal(toolExecutionRetryRequest(completedReceipt, "Apply code change"), null, "successful tools must never expose retry");
assert.equal(toolExecutionReceipt({ toolCallId: "edit-pending", state: "approval-requested" }).terminal, false);

const toolCardSource = readFileSync(new URL("../src/components/chat/tool-execution-card.tsx", import.meta.url), "utf8");
const primaryWorkspaceSource = readFileSync(new URL("../src/components/ide-workspace.tsx", import.meta.url), "utf8");
const primaryPaneEventsSource = readFileSync(new URL("../src/hooks/use-primary-workspace-pane-events.ts", import.meta.url), "utf8");
const primaryChatPaneSource = readFileSync(new URL("../src/components/chat/primary-chat-workspace-pane.tsx", import.meta.url), "utf8");
const auxiliaryPaneSource = readFileSync(new URL("../src/components/workspace/workspace-pane-boundaries.tsx", import.meta.url), "utf8");
assert.match(toolCardSource, /onRetryIntent\?: \(request: ToolExecutionRetryRequest\) => boolean/, "retry dispatch must report whether a new turn was accepted");
assert.match(toolCardSource, /Retry in new turn/, "failed tools need an explicit governed retry action");
assert.match(toolCardSource, /Retry with fresh approval/, "denied mutations need honest fresh-approval copy");
assert.match(primaryWorkspaceSource, /usePrimaryWorkspacePaneEvents\(/, "the coordinator must compose the typed primary pane event boundary");
assert.match(primaryPaneEventsSource, /retryTool: useStableEvent\(\(request: ToolExecutionRetryRequest\) => chat\.submitMessage\(\{ text: request\.prompt \}\)\)/, "primary chat retry must retain a stable durable-turn bridge");
assert.match(primaryChatPaneSource, /onRetryIntent=\{toolControls\.onRetryIntent\}/, "primary chat must route retry through its typed pane boundary");
assert.match(auxiliaryPaneSource, /onRetryIntent=\{\(\{ prompt \}\) => submitMessage\(\{ text: prompt \}\)\}/, "secondary chat must use the same governed retry path");

const stalePending: UIMessage[] = [{
  id: "stale-pending-copy",
  role: "assistant",
  parts: [{
    type: "tool-applyCodeChange",
    toolCallId: "edit-1",
    state: "approval-requested",
    input: { path: "src/app.tsx", language: "tsx", content: "next", mode: "overwrite", explanation: "Update app" },
    approval: { id: "old-approval" },
  }],
}];
const suspendedRun = {
  runId: "run-restored",
  toolCalls: [{
    toolCallId: "edit-1",
    toolName: "applyCodeChange",
    requiresApproval: true,
    args: { path: "src/app.tsx", language: "tsx", content: "next", mode: "overwrite", explanation: "Update app" },
  }],
} as unknown as AgentRun;

const restored = mergeSuspendedApprovals(stalePending, [suspendedRun]);
const restoredParts = restored.flatMap((message) => message.parts).filter((part) => "toolCallId" in part && part.toolCallId === "edit-1" && "state" in part);
assert.equal(restoredParts.length, 1, "reconnect must replace a stale pending copy instead of duplicating it");
const restoredPart = restoredParts[0];
assert.ok(restoredPart && "state" in restoredPart);
assert.equal(restoredPart.state, "approval-requested");
assert.equal(recoveredApprovalCount(restored.at(-1)!), 1);

const completed: UIMessage[] = [{
  id: "completed-edit",
  role: "assistant",
  parts: [{
    type: "tool-applyCodeChange",
    toolCallId: "edit-1",
    state: "output-available",
    input: { path: "src/app.tsx", language: "tsx", content: "next", mode: "overwrite", explanation: "Update app" },
    output: { path: "src/app.tsx", language: "tsx", content: "next", mode: "overwrite", explanation: "Update app", applied: true, version: 2 },
  }],
}];
assert.equal(mergeSuspendedApprovals(completed, [suspendedRun]).length, 1, "completed output must suppress a stale suspended approval");

console.log("Fusion native tool lifecycle and reconnect regression passed.");
