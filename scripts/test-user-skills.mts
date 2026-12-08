import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { RequestContext } from "@mastra/core/request-context";

const root = await mkdtemp(path.join(os.tmpdir(), "fusion-user-skills-test-"));
process.env.FUSION_SKILLS_DATA_ROOT = root;

const {
  createUserSkill,
  deleteUserSkill,
  enabledMastraSkills,
  enabledUserSkills,
  formatUserSkillsForSubscription,
  listUserSkills,
  updateUserSkill,
  UserSkillStoreError,
} = await import("../src/lib/user-skills");
const { codingAgent } = await import("../src/mastra/agents/coding-agent");

try {
  const owner = "workos-user-owner";
  const otherOwner = "workos-user-other";
  const browserWorkspace = "browser-browser";
  const serverWorkspace = "server-example-compute-5";
  const skill = await createUserSkill(owner, {
    name: "release-checklist",
    description: "Use when preparing a production release.",
    instructions: "## Release checklist\n\n1. Run checks.\n2. Report unresolved risk.",
    workspaceKey: browserWorkspace,
    enabled: true,
  });

  assert.equal((await listUserSkills(owner)).length, 1);
  assert.equal((await listUserSkills(otherOwner)).length, 0, "skills must be identity isolated");
  assert.equal((await enabledUserSkills(owner, browserWorkspace)).length, 1);
  assert.equal((await enabledUserSkills(owner, serverWorkspace)).length, 0, "skills must be workspace scoped");
  assert.match(formatUserSkillsForSubscription([skill]), /release-checklist/);
  assert.match(formatUserSkillsForSubscription([skill]), /Run checks/);

  const inline = await enabledMastraSkills(owner, browserWorkspace);
  assert.equal(inline.length, 1);
  assert.equal(inline[0].name, "release-checklist");
  assert.equal(inline[0].metadata?.source, "fusion-user-skill");

  const requestContext = new RequestContext();
  requestContext.set("memory-owner-id", owner);
  requestContext.set("workspace-mode", "browser");
  const agentSkills = await codingAgent.listSkills({ requestContext });
  assert.equal(agentSkills.some((entry) => entry.name === "release-checklist"), true, "coding agent must resolve identity skills dynamically");

  const updated = await updateUserSkill(owner, {
    id: skill.id,
    instructions: "## Release checklist\n\n1. Run focused checks.\n2. Record evidence.",
    workspaceKey: serverWorkspace,
    enabled: true,
  });
  assert.deepEqual(updated.enabledWorkspaceKeys, [browserWorkspace, serverWorkspace]);
  assert.equal((await enabledUserSkills(owner, serverWorkspace)).length, 1);

  await assert.rejects(
    () => createUserSkill(owner, {
      name: "release-checklist",
      description: "Duplicate",
      instructions: "Duplicate",
      workspaceKey: browserWorkspace,
      enabled: true,
    }),
    (error) => error instanceof UserSkillStoreError && error.status === 409,
  );

  await deleteUserSkill(owner, skill.id);
  assert.equal((await listUserSkills(owner)).length, 0);
  console.log("Fusion identity-scoped user skills regression passed.");
} finally {
  await rm(root, { recursive: true, force: true });
}
