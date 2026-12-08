import type { NativeUser } from "./contracts";
import { nativeUserSchema, type NativeIdentity } from "./contracts";
import type { FusionMembership } from "@/lib/membership-store";
import type { FusionAccessAllowlist } from "@/lib/access-allowlist";
import { NativeAuthError } from "./errors";
import { revalidateNativeGrant, selectNativeGrant } from "./grants";

export interface NativeWorkosClient {
  getUser: (userId: string) => Promise<{ id: string; email: string; emailVerified: boolean; firstName: string | null; lastName: string | null }>;
  listSessions: (userId: string, options: { limit: number; after?: string }) => Promise<{ data: Array<{ id: string; userId: string; status: string; expiresAt: string; organizationId?: string }>; listMetadata: { after?: string | null } }>;
}
export interface NativeAuthorityDependencies { workos: NativeWorkosClient; memberships: () => Promise<FusionMembership[]>; allowlist: () => FusionAccessAllowlist; now?: () => number; }
async function currentAuthority(userId: string, sessionId: string, organizationId: string | null, dependencies: NativeAuthorityDependencies) {
  const now = dependencies.now ?? Date.now;
  const currentUser = await dependencies.workos.getUser(userId);
  const user: NativeUser = nativeUserSchema.parse({ id: currentUser.id, email: currentUser.email, emailVerified: currentUser.emailVerified, firstName: currentUser.firstName, lastName: currentUser.lastName });
  if (user.id !== userId) throw new NativeAuthError("access_denied");
  let after: string | undefined;
  for (let page = 0; page < 2; page++) {
    const sessions = await dependencies.workos.listSessions(userId, { limit: 100, ...(after ? { after } : {}) });
    if (sessions.data.length > 100) throw new NativeAuthError("backend_unavailable");
    const session = sessions.data.find((candidate) => candidate.id === sessionId);
    if (session) {
      const expiresAt = Date.parse(session.expiresAt);
      if (session.userId !== userId || session.status !== "active" || !Number.isFinite(expiresAt) || expiresAt <= now() || (session.organizationId ?? null) !== organizationId) throw new NativeAuthError("session_revoked");
      return { user, workosSessionExpiresAt: expiresAt };
    }
    const next = sessions.listMetadata.after;
    if (!next) throw new NativeAuthError("session_revoked");
    if (next.length > 200 || next === after) throw new NativeAuthError("backend_unavailable");
    after = next;
  }
  throw new NativeAuthError("backend_unavailable");
}
export async function createBrowserIdentity(input: { userId: string; sessionId: string; organizationId: string | null }, dependencies: NativeAuthorityDependencies): Promise<NativeIdentity> {
  const authority = await currentAuthority(input.userId, input.sessionId, input.organizationId, dependencies);
  const grant = selectNativeGrant(authority.user, await dependencies.memberships(), dependencies.allowlist());
  return { ...authority, workosSessionId: input.sessionId, organizationId: input.organizationId, grant };
}
export async function validateNativeIdentity(identity: NativeIdentity, dependencies: NativeAuthorityDependencies): Promise<NativeIdentity> {
  const authority = await currentAuthority(identity.user.id, identity.workosSessionId, identity.organizationId, dependencies);
  revalidateNativeGrant(identity.grant, authority.user, await dependencies.memberships(), dependencies.allowlist());
  return { ...identity, ...authority };
}
