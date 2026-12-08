import { withAuth } from "@workos-inc/authkit-nextjs";
import { createHash } from "node:crypto";
import { workosConfigured } from "@/lib/workos";
import { isFusionIdentityAllowed } from "@/lib/access-allowlist";
import { canMutateWorkspace, principalFromAuth, type FusionPrincipal } from "@/lib/organization-policy";
import { findMembership } from "@/lib/membership-store";

async function authorizedMembership(user: { id: string; email: string }) {
  const managed = await findMembership(user);
  if (managed) return managed;
  if (isFusionIdentityAllowed(user)) return null;
  throw new Error("Fusion access is not authorized for this identity.");
}

function enabled(value: string | undefined) {
  return /^(1|true|yes|on)$/i.test(value ?? "");
}

function resourceKey(value: string) {
  return `fusion-${createHash("sha256").update(value).digest("hex").slice(0, 32)}`;
}

export async function getServerResourceId() {
  if (!workosConfigured()) return "fusion-local-owner";
  const auth = await withAuth({ ensureSignedIn: true });
  await authorizedMembership(auth.user);
  return resourceKey(auth.user.id);
}

export async function getServerPrincipal(): Promise<FusionPrincipal> {
  if (!workosConfigured()) return principalFromAuth({ ownerId: "fusion-local-owner", role: "admin" });
  const auth = await withAuth({ ensureSignedIn: true });
  const membership = await authorizedMembership(auth.user);
  return principalFromAuth({ ownerId: resourceKey(auth.user.id), organizationId: auth.organizationId, role: membership?.role ?? auth.role, roles: membership ? [membership.role] : auth.roles, permissions: auth.permissions });
}

export async function serverWorkspaceAccessAllowed() {
  if (workosConfigured()) {
    const auth = await withAuth({ ensureSignedIn: true });
    try { const membership = await authorizedMembership(auth.user); return canMutateWorkspace(principalFromAuth({ ownerId: resourceKey(auth.user.id), organizationId: auth.organizationId, role: membership?.role ?? auth.role, roles: membership ? [membership.role] : auth.roles, permissions: auth.permissions })); } catch { return false; }
  }

  return enabled(process.env.FUSION_ALLOW_LOCAL_OWNER_MUTATIONS);
}
