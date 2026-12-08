import assert from "node:assert/strict";
import { mkdtemp, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
const root = await mkdtemp(path.join(os.tmpdir(), "fusion-extension-governance-"));
process.env.FUSION_EXTENSION_GOVERNANCE_DATA_ROOT = path.join(root, "governance");
process.env.FUSION_SKILLS_DATA_ROOT = path.join(root, "skills");
process.env.FUSION_WORKFLOWS_DATA_ROOT = path.join(root, "workflows");
process.env.FUSION_MCP_DATA_ROOT = path.join(root, "mcp");
process.env.FUSION_CONNECTION_SECRET = "fusion-extension-governance-secret-at-least-32";
process.env.FUSION_MCP_HOST_ALLOWLIST = "tools.example.test";
const { revokeExtension, restoreExtension, userExtensionProvenance } = await import("../src/lib/extension-governance");
const { createUserSkill, enabledUserSkills } = await import("../src/lib/user-skills");
const { createUserWorkflow, getEnabledUserWorkflow } = await import("../src/lib/user-workflows");
const { createUserMcpServer, enabledStoredUserMcpServers } = await import("../src/lib/user-mcp-servers");
try {
  const owner = "owner-a", workspaceKey = "server-mounted";
  const provenance = userExtensionProvenance({ name: "sample" }, "2026-08-16T12:00:00.000Z");
  assert.equal(provenance.source, "user"); assert.match(provenance.digest, /^[a-f0-9]{64}$/);
  const skill = await createUserSkill(owner, { name: "release-check", description: "Check releases", instructions: "Verify evidence.", workspaceKey, enabled: true });
  assert.equal(skill.provenance?.publisher, "current-user");
  await revokeExtension(owner, "skill", skill.id, "incident response"); assert.equal((await enabledUserSkills(owner, workspaceKey)).length, 0); await restoreExtension(owner, "skill", skill.id); assert.equal((await enabledUserSkills(owner, workspaceKey)).length, 1);
  const workflow = await createUserWorkflow(owner, { name: "release-flow", description: "Release", steps: [{ id: crypto.randomUUID(), title: "Check", instructions: "Check" }], workspaceKey, enabled: true });
  await revokeExtension(owner, "workflow", workflow.id, "blocked"); await assert.rejects(getEnabledUserWorkflow(owner, workflow.id, workspaceKey), /revoked/);
  const mcp = await createUserMcpServer(owner, { name: "project-tools", description: "Tools", url: "https://tools.example.test/mcp", authType: "none", allowedToolNames: ["read"], workspaceKey, enabled: true });
  await revokeExtension(owner, "mcp", mcp.id, "blocked"); assert.equal((await enabledStoredUserMcpServers(owner, workspaceKey)).length, 0);
} finally { await rm(root, { recursive: true, force: true }); for (const key of ["FUSION_EXTENSION_GOVERNANCE_DATA_ROOT","FUSION_SKILLS_DATA_ROOT","FUSION_WORKFLOWS_DATA_ROOT","FUSION_MCP_DATA_ROOT","FUSION_CONNECTION_SECRET","FUSION_MCP_HOST_ALLOWLIST"]) delete process.env[key]; }
console.log("Fusion extension provenance and revocation regression passed.");
