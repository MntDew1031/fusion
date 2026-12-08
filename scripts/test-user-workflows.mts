import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

const root = await mkdtemp(path.join(os.tmpdir(), "fusion-user-workflows-test-"));
process.env.FUSION_WORKFLOWS_DATA_ROOT = root;

const {
  createUserWorkflow,
  deleteUserWorkflow,
  getEnabledUserWorkflow,
  listUserWorkflows,
  updateUserWorkflow,
  UserWorkflowStoreError,
} = await import("../src/lib/user-workflows");
const { userRunbookWorkflow } = await import("../src/mastra/workflows/user-runbook-workflow");

try {
  const owner = "workos-workflow-owner";
  const otherOwner = "workos-workflow-other";
  const browserWorkspace = "browser-browser";
  const serverWorkspace = "server-example-compute-5";
  const firstStep = {
    id: crypto.randomUUID(),
    title: "Inspect",
    instructions: "Read the relevant files and summarize the current behavior.",
  };
  const secondStep = {
    id: crypto.randomUUID(),
    title: "Verify",
    instructions: "Run focused checks and preserve the evidence.",
  };
  const saved = await createUserWorkflow(owner, {
    name: "release-readiness",
    description: "Prepare a bounded release-readiness report.",
    steps: [firstStep, secondStep],
    workspaceKey: browserWorkspace,
    enabled: true,
  });

  assert.equal((await listUserWorkflows(owner)).length, 1);
  assert.equal((await listUserWorkflows(otherOwner)).length, 0, "workflows must be identity isolated");
  assert.equal((await getEnabledUserWorkflow(owner, saved.id, browserWorkspace)).id, saved.id);
  await assert.rejects(
    () => getEnabledUserWorkflow(owner, saved.id, serverWorkspace),
    (error) => error instanceof UserWorkflowStoreError && error.status === 409,
  );

  const updated = await updateUserWorkflow(owner, {
    id: saved.id,
    workspaceKey: serverWorkspace,
    enabled: true,
  });
  assert.deepEqual(updated.enabledWorkspaceKeys, [browserWorkspace, serverWorkspace]);

  const run = await userRunbookWorkflow.createRun({ resourceId: owner });
  const result = await run.start({
    inputData: {
      workflowId: updated.id,
      name: updated.name,
      description: updated.description,
      workspaceLabel: "example-compute-5",
      objective: "Prepare version 1.0 without skipping security checks.",
      steps: updated.steps,
    },
  });
  assert.equal(result.status, "success");
  if (result.status !== "success") throw new Error("runbook workflow did not complete");
  assert.equal(result.result.stepCount, 2);
  assert.match(result.result.prompt, /Step 1: Inspect/);
  assert.match(result.result.prompt, /Step 2: Verify/);
  assert.match(result.result.prompt, /Prepare version 1\.0/);
  assert.match(result.result.prompt, /Do not bypass Fusion approvals/);

  await assert.rejects(
    () => createUserWorkflow(owner, {
      name: "release-readiness",
      description: "Duplicate",
      steps: [firstStep],
      workspaceKey: browserWorkspace,
      enabled: true,
    }),
    (error) => error instanceof UserWorkflowStoreError && error.status === 409,
  );

  await deleteUserWorkflow(owner, saved.id);
  assert.equal((await listUserWorkflows(owner)).length, 0);
  console.log("Fusion identity-scoped reusable workflows regression passed.");
} finally {
  await rm(root, { recursive: true, force: true });
}
