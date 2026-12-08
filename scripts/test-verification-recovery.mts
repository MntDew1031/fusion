import assert from "node:assert/strict";
import { Mastra } from "@mastra/core/mastra";
import { LibSQLStore } from "@mastra/libsql";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { executeVerificationWorkflow } from "../src/lib/verification-run.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { createVerificationWorkflow, verificationWorkflow } from "../src/mastra/workflows/verification-workflow.ts";

let fixtureExitCode = 9;
const testMastra = new Mastra({
  workflows: {
    verificationWorkflow: createVerificationWorkflow(async () => [{
      attempt: 1,
      exitCode: fixtureExitCode,
      stdout: fixtureExitCode === 0 ? "repaired" : "",
      stderr: "",
      durationMs: 0,
    }]),
    hostedVerificationWorkflow: verificationWorkflow,
  },
  storage: new LibSQLStore({ id: "verification-test", url: ":memory:" }),
});
const registeredWorkflow = testMastra.getWorkflow("verificationWorkflow");
const workflowInput = {
  summary: "prove repair continuity",
  commands: [{
    label: "repairable check",
    command: "node",
    args: ["repairable.mjs"],
    cwd: ".",
    timeoutMs: 5_000,
  }],
  retries: 0,
  workspaceRoot: ".",
};
const hostedRun = await testMastra.getWorkflow("hostedVerificationWorkflow").createRun({ resourceId: "user-a:thread-a" });
const hostedResult = await hostedRun.start({ inputData: workflowInput });
assert.equal(hostedResult.status, "failed");
assert.match(JSON.stringify(hostedResult.error), /isolated execution runtime/);

const firstCycle = await executeVerificationWorkflow({
  workflow: registeredWorkflow,
  workflowInput,
  resourceId: "user-a:thread-a",
});
assert.equal(firstCycle.status, "failed");
assert.equal(firstCycle.verificationCycle, 1);
assert.equal(firstCycle.recoveryMode, "initial");
assert.match(firstCycle.workflowRunId, /^[0-9a-f-]{36}$/);

fixtureExitCode = 0;
const repairedCycle = await executeVerificationWorkflow({
  workflow: registeredWorkflow,
  workflowInput,
  workflowRunId: firstCycle.workflowRunId,
  recoveryMode: "repair",
  resourceId: "user-a:thread-a",
});
assert.equal(repairedCycle.status, "passed");
assert.equal(repairedCycle.workflowRunId, firstCycle.workflowRunId);
assert.equal(repairedCycle.verificationCycle, 2);
assert.equal(repairedCycle.recoveryMode, "time-travel");
assert.equal(repairedCycle.results[0].attempts[0].stdout, "repaired");

await assert.rejects(
  executeVerificationWorkflow({
    workflow: registeredWorkflow,
    workflowInput,
    workflowRunId: firstCycle.workflowRunId,
    recoveryMode: "restart",
    resourceId: "user-a:thread-a",
  }),
  /Only an interrupted active verification can restart/,
);
await assert.rejects(
  executeVerificationWorkflow({
    workflow: registeredWorkflow,
    workflowInput,
    workflowRunId: firstCycle.workflowRunId,
    recoveryMode: "repair",
    resourceId: "user-b:thread-b",
  }),
  /belongs to a different Fusion session/,
);

let restartCalls = 0;
const interruptedResult = {
  ...repairedCycle,
  verificationCycle: 3,
  recoveryMode: "restart" as const,
};
const interruptedWorkflow = {
  getWorkflowRunById: async () => ({
    runId: firstCycle.workflowRunId,
    resourceId: "user-a:thread-a",
    status: "running" as const,
  }),
  createRun: async ({ runId }: { runId: string }) => ({
    runId,
    restart: async () => {
      restartCalls += 1;
      return { status: "success" as const, result: interruptedResult };
    },
  }),
};
const restartedCycle = await executeVerificationWorkflow({
  // This bounded fake isolates the interrupted-run branch; real storage and
  // time travel are exercised above against the registered Mastra workflow.
  workflow: interruptedWorkflow as unknown as typeof registeredWorkflow,
  workflowInput,
  workflowRunId: firstCycle.workflowRunId,
  recoveryMode: "restart",
  resourceId: "user-a:thread-a",
});
assert.equal(restartCalls, 1);
assert.equal(restartedCycle.workflowRunId, firstCycle.workflowRunId);
assert.equal(restartedCycle.recoveryMode, "restart");

console.log("verification recovery regression passed: repair identity, time travel, interrupted restart, restart policy, and session isolation");
