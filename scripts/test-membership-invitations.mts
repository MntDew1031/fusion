import assert from "node:assert/strict";
import { mkdtemp, readFile, readdir, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

const root = await mkdtemp(path.join(os.tmpdir(), "fusion-invitation-"));
process.env.FUSION_MEMBERSHIP_DATA_ROOT = root;
process.env.FUSION_CONNECTION_SECRET = "fusion-invitation-secret-at-least-32-characters";

const { createMembership, findMembership, invitationExpired, listMemberships, membershipSummary, updateMembership } =
  await import("../src/lib/membership-store");

try {
  // An invitation must name the identity it is for.
  await assert.rejects(createMembership({ role: "member", invite: true }), /requires an email/);

  const invitation = await createMembership({ email: "Invited@Example.com", role: "member", invite: true });
  assert.equal(invitation.status, "invited");
  assert.equal(invitation.email, "invited@example.com", "invitation email is normalized");
  assert.equal(invitation.userId, null, "an invitation is not yet bound to an identity");
  assert.ok(invitation.expiresAt, "an invitation expires");
  assert.equal(invitation.acceptedAt, null);

  // A different address gets nothing, so an invitation is not a general opening.
  assert.equal(await findMembership({ id: "stranger", email: "stranger@example.com" }), null);

  // First sign-in by the invited address claims the invitation and binds it.
  const claimed = await findMembership({ id: "workos-user-1", email: "invited@example.com" });
  assert.ok(claimed);
  assert.equal(claimed.status, "active");
  assert.equal(claimed.userId, "workos-user-1");
  assert.equal(claimed.role, "member", "the invited role is preserved on acceptance");
  assert.ok(claimed.acceptedAt);
  assert.equal(claimed.expiresAt, null, "an accepted membership no longer expires");

  // The claim is durable, and the same invitation cannot be reused by another
  // identity afterwards.
  const stored = await listMemberships();
  assert.equal(stored.length, 1);
  assert.equal(stored[0].status, "active");
  assert.equal(stored[0].userId, "workos-user-1");
  const impostor = await findMembership({ id: "workos-user-2", email: "invited@example.com" });
  assert.equal(impostor?.userId, "workos-user-1", "an accepted membership resolves to its bound identity only");

  // An expired invitation grants nothing.
  const expiring = await createMembership({ email: "late@example.com", role: "viewer", invite: true, expiresInDays: 1 });
  const afterExpiry = new Date(Date.now() + 2 * 86_400_000);
  assert.equal(invitationExpired(expiring, afterExpiry), true);
  assert.equal(await findMembership({ id: "late-user", email: "late@example.com" }, afterExpiry), null);

  // Renewal reopens the window without changing who it is for.
  const renewed = await updateMembership({ id: expiring.id, renewInvitation: true, expiresInDays: 30 });
  assert.equal(renewed.status, "invited");
  assert.equal(renewed.email, "late@example.com");
  assert.equal(invitationExpired(renewed, afterExpiry), false);
  assert.ok(await findMembership({ id: "late-user", email: "late@example.com" }, afterExpiry));

  // A suspended member is denied even though the record still exists.
  const suspended = await updateMembership({ id: stored[0].id, status: "suspended" });
  assert.equal(suspended.status, "suspended");
  assert.equal(await findMembership({ id: "workos-user-1", email: "invited@example.com" }), null);

  // An accepted membership cannot be quietly reverted to an unbound invitation.
  await assert.rejects(updateMembership({ id: stored[0].id, status: "invited" }), /cannot be returned to an invitation/);

  // Summaries never expose a raw WorkOS user ID.
  const summary = membershipSummary(suspended);
  assert.match(summary.userId ?? "", /^…/);
  assert.equal(/workos-user-1/.test(JSON.stringify(summary)), false);

  // Everything stays encrypted at rest.
  const files = await Promise.all((await readdir(root)).map((entry) => readFile(path.join(root, entry), "utf8")));
  assert.equal(
    files.some((value) => /invited@example|late@example|workos-user-1|invited/.test(value)),
    false,
    "membership records must not be readable on disk",
  );
} finally {
  await rm(root, { recursive: true, force: true });
  delete process.env.FUSION_MEMBERSHIP_DATA_ROOT;
  delete process.env.FUSION_CONNECTION_SECRET;
}

console.log("Fusion membership invitation lifecycle regression passed.");
