import assert from "node:assert/strict";
import { canManageGovernance, canMutateWorkspace, organizationScopeKey, principalFromAuth, requireFusionRole } from "../src/lib/organization-policy";
const admin = principalFromAuth({ ownerId: "owner-a", organizationId: "org-a", roles: ["admin"] }); const viewer = principalFromAuth({ ownerId: "owner-b", organizationId: "org-a", role: "viewer" }); const member = principalFromAuth({ ownerId: "owner-c", role: "member" });
assert.equal(admin.role, "admin"); assert.equal(canManageGovernance(admin), true); assert.equal(canMutateWorkspace(viewer), false); assert.equal(canMutateWorkspace(member), true); assert.equal(organizationScopeKey(admin), "org-org-a"); assert.equal(organizationScopeKey(member), "owner-c"); assert.throws(() => requireFusionRole(viewer, ["admin"]), /requires admin/);
console.log("Fusion organization role policy regression passed.");
