import "server-only";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { chmod, mkdir } from "node:fs/promises";
import { WorkOS } from "@workos-inc/node";
import { withAuth } from "@workos-inc/authkit-nextjs";
import { listMemberships } from "@/lib/membership-store";
import { readFusionAccessAllowlist } from "@/lib/access-allowlist";
import { canMutateWorkspace, principalFromAuth } from "@/lib/organization-policy";
import { nativeConfiguration } from "./config";
import { NativeAuthError, nativeBrowserErrorResponse, nativeErrorResponse } from "./errors";
import { NativeAuthStore } from "./store";
import { createNativeHandlers } from "./handlers";
import { createBrowserIdentity, validateNativeIdentity } from "./upstream";
import { createNativeWorkosFetch } from "./workos-fetch";
import { nativeOwnerId } from "./crypto";
import { revalidateNativeGrant } from "./grants";

// Pure store factory is lazy: importing/building route modules never opens a DB.
let cached: { key: string; store: Promise<NativeAuthStore> } | undefined;
async function runtimeStore(configuration: ReturnType<typeof nativeConfiguration>) {
  const key = `${configuration.issuer}\0${configuration.root}`;
  if (!cached || cached.key !== key) {
    const store = (async () => {
      await mkdir(configuration.root, { recursive: true, mode: 0o700 });
      await chmod(configuration.root, 0o700);
      const databasePath = path.join(configuration.root, "sessions.db");
      const result = await NativeAuthStore.open({ url: pathToFileURL(databasePath).href, issuer: configuration.issuer });
      try { await chmod(databasePath, 0o600); }
      catch (error) { await result.close(); throw error; }
      return result;
    })();
    cached = { key, store };
    void store.catch(() => { if (cached?.store === store) cached = undefined; });
  }
  return cached.store;
}
export async function handleNativeRequest(request: Request, kind: "api" | "browser") {
  try {
    const configuration = nativeConfiguration();
    // A private client: no timeout/retry changes to AuthKit's browser singleton.
    const workos = new WorkOS(process.env.WORKOS_API_KEY, {
      timeout: 5000, maxRetries: 0,
      fetchFn: createNativeWorkosFetch(),
      ...(process.env.WORKOS_API_HOSTNAME ? { apiHostname: process.env.WORKOS_API_HOSTNAME } : {}),
      ...(process.env.WORKOS_API_PORT ? { port: Number(process.env.WORKOS_API_PORT) } : {}),
    });
    const authority = { workos: workos.userManagement, memberships: listMemberships, allowlist: readFusionAccessAllowlist };
    const handlers = createNativeHandlers({
      issuer: configuration.issuer,
      store: await runtimeStore(configuration),
      browserIdentity: async () => {
        const auth = await withAuth();
        if (!auth.user || !auth.sessionId) throw new NativeAuthError("session_expired");
        if (auth.impersonator) throw new NativeAuthError("access_denied");
        return createBrowserIdentity({ userId: auth.user.id, sessionId: auth.sessionId, organizationId: auth.organizationId ?? null }, authority);
      },
      browserEmail: async () => (await withAuth()).user?.email ?? null,
      validateIdentity: (identity) => validateNativeIdentity(identity, authority),
      authorizeScoped: async (identity) => {
        const members = await listMemberships();
        revalidateNativeGrant(identity.grant, identity.user, members, authority.allowlist());
        const ownerId = nativeOwnerId(identity.user.id);
        const member = members.find((item) => item.status === "active" && item.userId === identity.user.id);
        if (member) {
          if (!canMutateWorkspace(principalFromAuth({ ownerId, role: member.role }))) throw new NativeAuthError("access_denied");
          return;
        }
        if (identity.grant.kind === "membership") throw new NativeAuthError("access_denied");
        if (!identity.organizationId) return;
        const page = await workos.userManagement.listOrganizationMemberships({
          userId: identity.user.id, organizationId: identity.organizationId, statuses: ["active"], limit: 2,
        });
        const [organizationMember] = page.data;
        if (page.data.length !== 1 || page.listMetadata.after || organizationMember?.status !== "active"
          || organizationMember.userId !== identity.user.id || organizationMember.organizationId !== identity.organizationId
          || !organizationMember.role?.slug
          || !canMutateWorkspace(principalFromAuth({ ownerId, role: organizationMember.role.slug, roles: organizationMember.roles?.map(({ slug }) => slug) }))) {
          throw new NativeAuthError("access_denied");
        }
      },
    });
    return kind === "api" ? handlers.api(request) : handlers.browser(request);
  } catch (error) {
    if (kind === "api") return nativeErrorResponse(error);
    const email = await withAuth().then((auth) => auth.user?.email ?? null).catch(() => null);
    return nativeBrowserErrorResponse(error, email);
  }
}
