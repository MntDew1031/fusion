import type { FusionMembership } from "@/lib/membership-store";
import type { FusionAccessAllowlist } from "@/lib/access-allowlist";
import type { NativeGrant, NativeUser } from "./contracts";
import { NativeAuthError } from "./errors";
function denyConflictingMembership(user: NativeUser, members: readonly FusionMembership[]) {
  const email = user.email.toLowerCase();
  if (members.some((member) =>
    (member.userId === user.id && member.status === "suspended") ||
    (member.email?.toLowerCase() === email && (member.status === "suspended" || (member.userId !== null && member.userId !== user.id))),
  )) throw new NativeAuthError("access_denied");
}
/** Native-only, read-only policy. Invitations must first be accepted in the web application. */
export function selectNativeGrant(user: NativeUser, members: readonly FusionMembership[], allowlist: FusionAccessAllowlist): NativeGrant {
  denyConflictingMembership(user, members);
  const member = members.find((entry) => entry.status === "active" && entry.userId === user.id);
  if (member) return { kind: "membership", membershipId: member.id, userId: user.id };
  if (allowlist.userIds.has(user.id)) return { kind: "allowlist-user", userId: user.id };
  const email = user.email.toLowerCase();
  if (user.emailVerified && allowlist.emails.has(email)) return { kind: "allowlist-email", userId: user.id, email };
  throw new NativeAuthError("access_denied");
}
export function revalidateNativeGrant(grant: NativeGrant, user: NativeUser, members: readonly FusionMembership[], allowlist: FusionAccessAllowlist): void {
  denyConflictingMembership(user, members);
  if (grant.userId !== user.id) throw new NativeAuthError("access_denied");
  if (grant.kind === "membership" && members.some((member) => member.id === grant.membershipId && member.status === "active" && member.userId === user.id)) return;
  if (grant.kind === "allowlist-user" && allowlist.userIds.has(user.id)) return;
  if (grant.kind === "allowlist-email" && user.emailVerified && user.email.toLowerCase() === grant.email && allowlist.emails.has(grant.email)) return;
  throw new NativeAuthError("access_denied");
}
