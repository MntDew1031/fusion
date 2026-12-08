import assert from "node:assert/strict";
import { mkdtemp, readFile, readdir, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

const policyRoot = await mkdtemp(path.join(os.tmpdir(), "fusion-admin-policy-"));
const budgetRoot = await mkdtemp(path.join(os.tmpdir(), "fusion-admin-budget-"));
const membershipRoot = await mkdtemp(path.join(os.tmpdir(), "fusion-admin-members-"));
const auditRoot = await mkdtemp(path.join(os.tmpdir(), "fusion-admin-audit-"));
process.env.FUSION_POLICY_DATA_ROOT = policyRoot;
process.env.FUSION_MODEL_BUDGET_DATA_ROOT = budgetRoot;
process.env.FUSION_MEMBERSHIP_DATA_ROOT = membershipRoot;
process.env.FUSION_AUDIT_DATA_ROOT = auditRoot;
process.env.FUSION_CONNECTION_SECRET = "fusion-admin-observability-secret-at-least-32-characters";
process.env.FUSION_MODEL_PROVIDER_ALLOWLIST = "server,codex-subscription";
process.env.FUSION_MODEL_MAX_REQUESTS_PER_MONTH = "5";
process.env.FUSION_MODEL_MAX_INPUT_TOKENS_PER_MONTH = "10000";

const { reserveModelBudget } = await import("../src/lib/model-budget");
const { createMembership } = await import("../src/lib/membership-store");
const {
  AdminControlError,
  assertCapabilityAvailable,
  readDeploymentObservability,
  readIncidentControls,
  setIncidentControl,
} = await import("../src/lib/admin-observability");

const environmentKeys = [
  "FUSION_POLICY_DATA_ROOT",
  "FUSION_MODEL_BUDGET_DATA_ROOT",
  "FUSION_MEMBERSHIP_DATA_ROOT",
  "FUSION_AUDIT_DATA_ROOT",
  "FUSION_CONNECTION_SECRET",
  "FUSION_MODEL_PROVIDER_ALLOWLIST",
  "FUSION_MODEL_MAX_REQUESTS_PER_MONTH",
  "FUSION_MODEL_MAX_INPUT_TOKENS_PER_MONTH",
];

try {
  // Capabilities start available, and an untouched deployment reports idle
  // controls rather than failing on a missing file.
  const initial = await readIncidentControls();
  assert.equal(initial.agentExecution.suspended, false);
  assert.equal(initial.browserSessions.suspended, false);
  assert.equal(initial.subscriptionRuntimes.suspended, false);
  assert.doesNotThrow(() => assertCapabilityAvailable(initial, "agentExecution"));

  // A suspension without a stated reason is refused, so the audit record can
  // never be empty.
  await assert.rejects(setIncidentControl({ control: "agentExecution", suspended: true }), /requires a reason/);
  await assert.rejects(setIncidentControl({ control: "agentExecution", suspended: true, reason: "   " }), /requires a reason/);

  const suspended = await setIncidentControl({
    control: "agentExecution",
    suspended: true,
    reason: "Provider incident 4821",
  });
  assert.equal(suspended.agentExecution.suspended, true);
  assert.equal(suspended.agentExecution.reason, "Provider incident 4821");
  assert.equal(suspended.browserSessions.suspended, false, "suspending one capability must not affect another");

  // Enforcement carries the reason and a retryable status.
  const rejection = (() => {
    try {
      assertCapabilityAvailable(suspended, "agentExecution");
      return null;
    } catch (error) {
      assert.ok(error instanceof AdminControlError);
      return error;
    }
  })();
  assert.ok(rejection, "a suspended capability must throw");
  assert.equal(rejection.status, 503);
  assert.match(rejection.message, /Provider incident 4821/);

  // Suspension survives a reload rather than living in process memory.
  assert.equal((await readIncidentControls()).agentExecution.suspended, true);

  // Lifting a suspension clears the reason and restores the capability.
  const restored = await setIncidentControl({ control: "agentExecution", suspended: false });
  assert.equal(restored.agentExecution.suspended, false);
  assert.equal(restored.agentExecution.reason, null);
  assert.doesNotThrow(() => assertCapabilityAvailable(restored, "agentExecution"));

  // Controls are encrypted at rest: no plaintext reason on disk.
  const policyFiles = await Promise.all(
    (await readdir(policyRoot)).map((entry) => readFile(path.join(policyRoot, entry), "utf8")),
  );
  assert.equal(
    policyFiles.some((value) => /Provider incident|agentExecution|suspended/.test(value)),
    false,
    "incident controls must not be readable on disk",
  );

  // Aggregates count consumption across identities without exposing them.
  await reserveModelBudget("owner-one", "server", 400);
  await reserveModelBudget("owner-one", "server", 400);
  await reserveModelBudget("owner-two", "server", 100);
  await createMembership({ email: "admin@example.test", role: "admin" });
  await createMembership({ email: "viewer@example.test", role: "viewer" });

  const observability = await readDeploymentObservability();
  assert.equal(observability.quotas.consumption.identities, 2);
  assert.equal(observability.quotas.consumption.requests, 3);
  assert.equal(observability.quotas.consumption.estimatedInputTokens, 900);
  assert.equal(observability.quotas.consumption.unreadableRecords, 0);
  assert.equal(observability.quotas.ceiling.monthlyRequestLimit, 5);
  assert.equal(observability.membership.total, 2);
  assert.equal(observability.membership.byRole.admin, 1);
  assert.equal(observability.membership.byRole.viewer, 1);
  assert.equal(observability.membership.byRole.member, 0);

  const budgetStore = observability.storage.stores.find((entry) => entry.store === "model-budgets");
  assert.ok(budgetStore, "model budget store must be inventoried");
  assert.equal(budgetStore.records, 2);
  assert.ok(budgetStore.bytes > 0);

  // The critical isolation property: nothing in the aggregate names an owner.
  const serialized = JSON.stringify(observability);
  assert.equal(/owner-one|owner-two/.test(serialized), false, "aggregates must not expose owner identifiers");
  assert.equal(
    /admin@example\.test|viewer@example\.test/.test(serialized),
    false,
    "aggregates must not expose member addresses",
  );

  // A store that was never created reports zero rather than throwing.
  const unusedStore = observability.storage.stores.find((entry) => entry.store === "chat-shares");
  assert.ok(unusedStore);
  assert.equal(unusedStore.records, 0);
  assert.equal(unusedStore.newestAt, null);

  // Retention and keyring status are reported for operators.
  assert.ok(observability.retention.governanceAudit.retentionDays >= 7);
  assert.equal(observability.keyring.currentKeyId, "primary");
} finally {
  for (const directory of [policyRoot, budgetRoot, membershipRoot, auditRoot]) {
    await rm(directory, { recursive: true, force: true });
  }
  for (const key of environmentKeys) delete process.env[key];
}

console.log("Fusion admin observability, quota aggregation, and incident-control regression passed.");
