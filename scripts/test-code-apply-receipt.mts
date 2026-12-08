import assert from "node:assert/strict";
import {
  buildCodeApplyReceiptEvent,
  codeApplyReceiptRequestSchema,
} from "../src/lib/code-apply-receipt";
import { codeApplyReceiptWorkflow } from "../src/mastra/workflows/code-apply-receipt-workflow";
import { executeApprovedCodeApply } from "../src/lib/code-apply-gate";

const request = codeApplyReceiptRequestSchema.parse({
  executionId: crypto.randomUUID(),
  threadId: "thread-code-apply",
  sourceMessageId: "assistant-message-1",
  sourcePartIndex: 2,
  workspaceMode: "browser",
  workspaceRoot: ".",
  path: "src/example.ts",
  language: "typescript",
  mode: "overwrite",
  baseVersion: 4,
  beforeContent: "export const value = 1;\n",
  proposedContent: "export const value = 2;\n",
  policyDecision: "approved",
  outcome: "applied",
  checkpointId: "checkpoint-before-example",
});
const event = buildCodeApplyReceiptEvent(request, "browser-browser");
assert.equal(event.path, "src/example.ts");
assert.equal(event.additions, 1);
assert.equal(event.removals, 1);
assert.match(event.baseContentHash, /^[a-f0-9]{64}$/);
assert.notEqual(event.baseContentHash, event.proposedContentHash);
assert.equal("beforeContent" in event, false, "durable receipts must store hashes, not source text");

for (const unsafePath of ["../secret", "/etc/passwd", "src/../secret", "src\\secret.ts", "src/"]) {
  assert.equal(codeApplyReceiptRequestSchema.safeParse({ ...request, path: unsafePath }).success, false, unsafePath);
}
assert.equal(codeApplyReceiptRequestSchema.safeParse({ ...request, policyDecision: "rejected", outcome: "applied" }).success, false);
assert.equal(codeApplyReceiptRequestSchema.safeParse({ ...request, checkpointId: null }).success, false);
const mountedConflict = { ...request, workspaceMode: "server", workspaceConnectionId: "mounted", outcome: "conflict", checkpointId: null };
assert.equal(codeApplyReceiptRequestSchema.safeParse(mountedConflict).success, true);
assert.equal(codeApplyReceiptRequestSchema.safeParse({ ...mountedConflict, workspaceConnectionId: "ssh-test" }).success, false);
assert.equal(codeApplyReceiptRequestSchema.safeParse({ ...mountedConflict, outcome: "applied" }).success, false);
assert.equal(codeApplyReceiptRequestSchema.safeParse({ ...request, mode: "create", baseVersion: 1 }).success, false);

const run = await codeApplyReceiptWorkflow.createRun({ resourceId: "receipt-owner" });
const result = await run.start({ inputData: event });
assert.equal(result.status, "success");
if (result.status !== "success") throw new Error("Code Apply receipt workflow did not complete.");
assert.equal(result.result.executionId, request.executionId);
assert.equal(result.result.outcome, "applied");
assert.equal(result.result.workflowRunId, run.runId);
assert.match(result.result.recordedAt, /^\d{4}-\d{2}-\d{2}T/);

const sequence: string[] = [];
const gated = await executeApprovedCodeApply({
  recordReviewed: async () => { sequence.push("reviewed"); return "workflow-review"; },
  mutate: async () => { sequence.push("mutated"); return { outcome: "applied" as const, checkpointId: "checkpoint-1", detail: null }; },
  recordOutcome: async () => { sequence.push("outcome"); },
});
assert.deepEqual(sequence, ["reviewed", "mutated", "outcome"]);
assert.equal(gated.reviewed, "workflow-review");

let mutationAttempted = false;
await assert.rejects(() => executeApprovedCodeApply({
  recordReviewed: async () => { throw new Error("receipt unavailable"); },
  mutate: async () => {
    mutationAttempted = true;
    return { outcome: "applied" as const, checkpointId: "checkpoint-never", detail: null };
  },
  recordOutcome: async () => undefined,
}), /receipt unavailable/);
assert.equal(mutationAttempted, false, "workspace mutation must not start before the durable review receipt succeeds");

console.log("Fusion durable Code Apply receipt regression passed.");
