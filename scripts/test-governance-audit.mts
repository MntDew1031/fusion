import assert from "node:assert/strict";
import { mkdtemp, readFile, readdir, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

const root = await mkdtemp(path.join(os.tmpdir(), "fusion-governance-audit-"));
process.env.FUSION_AUDIT_DATA_ROOT = root;
process.env.FUSION_CONNECTION_SECRET = "fusion-governance-audit-secret-at-least-32-characters";
process.env.FUSION_AUDIT_RETENTION_DAYS = "7";
process.env.FUSION_AUDIT_MAX_EVENTS_PER_OWNER = "100";
const { deleteGovernanceAudit, governanceAuditLimits, listGovernanceAudit, recordGovernanceAudit } = await import("../src/lib/governance-audit");
try {
  assert.deepEqual(governanceAuditLimits(), { retentionDays: 7, maxEventsPerOwner: 100 });
  await recordGovernanceAudit("owner-a", { category: "credential", action: "git-remote-create", target: "origin", workspaceKey: "server-mounted", outcome: "success", detail: "token=super-secret" });
  await recordGovernanceAudit("owner-a", { category: "runtime", action: "preview-start", target: "preview", workspaceKey: "server-mounted", outcome: "success", detail: "status running" });
  await recordGovernanceAudit("owner-b", { category: "policy", action: "policy-update", target: "tools", workspaceKey: null, outcome: "success", detail: null });
  const ownerEvents = await listGovernanceAudit("owner-a");
  assert.equal(ownerEvents.length, 2);
  assert.equal(ownerEvents.some((event) => event.detail?.includes("super-secret")), false);
  assert.equal((await listGovernanceAudit("owner-a", { category: "runtime" })).length, 1);
  assert.equal((await listGovernanceAudit("owner-b")).length, 1);
  const files = await Promise.all((await readdir(path.join(root, "owners"))).map((entry) => readFile(path.join(root, "owners", entry), "utf8")));
  assert.equal(files.some((value) => /owner-a|super-secret|git-remote-create/.test(value)), false);
  await assert.rejects(deleteGovernanceAudit("owner-a", "wrong"), /DELETE AUDIT HISTORY/);
  assert.deepEqual(await deleteGovernanceAudit("owner-a", "DELETE AUDIT HISTORY"), { deleted: true });
  assert.equal((await listGovernanceAudit("owner-a")).length, 0);
} finally {
  await rm(root, { recursive: true, force: true });
  for (const key of ["FUSION_AUDIT_DATA_ROOT", "FUSION_CONNECTION_SECRET", "FUSION_AUDIT_RETENTION_DAYS", "FUSION_AUDIT_MAX_EVENTS_PER_OWNER"]) delete process.env[key];
}
console.log("Fusion encrypted governance audit regression passed.");
