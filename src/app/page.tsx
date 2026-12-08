import { IdeWorkspace } from "@/components/ide-workspace";
import { withAuth } from "@workos-inc/authkit-nextjs";
import { createHash } from "node:crypto";
import { workosConfigured } from "@/lib/workos";
import { isFusionIdentityAllowed } from "@/lib/access-allowlist";
import { redirect } from "next/navigation";
import { getServerPrincipal } from "@/lib/server-identity";
import { webCodeWorkspaceEnabled } from "@/lib/web-code-workspace";

export const dynamic = "force-dynamic";

export default async function Home() {
  const authEnabled = workosConfigured();
  const auth = authEnabled ? await withAuth() : null;
  if (auth?.user && !isFusionIdentityAllowed(auth.user)) redirect("/access-denied");
  const user = auth?.user
    ? {
        firstName: auth.user.firstName,
        lastName: auth.user.lastName,
        email: auth.user.email,
        profilePictureUrl: auth.user.profilePictureUrl,
        organizationId: auth.organizationId,
        role: auth.role,
        roles: auth.roles,
      }
    : null;
  const resourceId = auth?.user
    ? `fusion-${createHash("sha256").update(auth.user.id).digest("hex").slice(0, 32)}`
    : "fusion-local-owner";
  const canAdminister = !authEnabled || Boolean(auth?.user && await getServerPrincipal()
    .then((principal) => principal.role === "admin", () => false));
  const codeWorkspaceEnabled = webCodeWorkspaceEnabled();
  return <>
    {/* eslint-disable-next-line @next/next/no-css-tags -- Select the IDE stylesheet using the runtime workspace flag. */}
    {codeWorkspaceEnabled && <link rel="stylesheet" href="/desktop-workspace.css" precedence="desktop-workspace" />}
    <IdeWorkspace authEnabled={authEnabled} identity={user} resourceId={resourceId}
      codeWorkspaceEnabled={codeWorkspaceEnabled} canAdminister={canAdminister} />
  </>;
}
