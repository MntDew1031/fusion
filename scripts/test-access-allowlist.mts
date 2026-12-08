import assert from "node:assert/strict";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { isFusionIdentityAllowed, readFusionAccessAllowlist } from "../src/lib/access-allowlist.ts";

const identity = { id: "user_01OWNER", email: "Operator@Example.com" };

assert.equal(isFusionIdentityAllowed(identity, readFusionAccessAllowlist({})), false);
assert.equal(isFusionIdentityAllowed(identity, readFusionAccessAllowlist({
  FUSION_ACCESS_ALLOWED_EMAILS: " other@example.com, operator@example.com ",
})), true);
assert.equal(isFusionIdentityAllowed(identity, readFusionAccessAllowlist({
  FUSION_ACCESS_ALLOWED_USER_IDS: "user_OTHER;user_01OWNER",
})), true);
assert.equal(isFusionIdentityAllowed(identity, readFusionAccessAllowlist({
  FUSION_ACCESS_ALLOWED_EMAILS: "random@example.com",
  FUSION_ACCESS_ALLOWED_USER_IDS: "user_OTHER",
})), false);

console.log("Fusion identity allowlist regression passed: empty is closed and email/user ID matches are exact");
