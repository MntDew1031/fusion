import {
  applyResponseHeaders,
  authkit,
  handleAuthkitProxy,
  partitionAuthkitHeaders,
} from "@workos-inc/authkit-nextjs";
import type { NextFetchEvent, NextRequest } from "next/server";
import { NextResponse } from "next/server";
import { workosConfigured } from "@/lib/workos";
import { assertPublicRequest, publicExposureStatus } from "@/lib/public-exposure";
import { isFusionIdentityAllowed } from "@/lib/access-allowlist";
import { findMembership } from "@/lib/membership-store";
import { classifyNativeApiPath, classifyNativeBrowserPath } from "@/lib/native-auth/http";
import { isWebCodeWorkspaceApi, webCodeWorkspaceUnavailable } from "@/lib/web-code-workspace";

const unauthenticatedPaths = new Set(["/sign-in", "/sign-in/start", "/callback", "/access-denied"]);
/**
 * Signed webhooks authenticate by signature, not by session. Sending them
 * through the AuthKit redirect would make every delivery a 307 the sender
 * cannot follow, so the endpoint would silently never run. These paths verify
 * their own signature and must be reached directly.
 */
const signedWebhookPaths = new Set(["/api/webhooks/workos"]);
const deniedRecoveryPaths = new Set(["/sign-out", "/access-denied"]);

export default async function proxy(request: NextRequest, event: NextFetchEvent) {
  const exposure = publicExposureStatus();
  try {
    assertPublicRequest(request);
  } catch (error) {
    return NextResponse.json(
      { error: error instanceof Error ? error.message : "Public ingress is not ready." },
      { status: 503, headers: { "Cache-Control": "no-store" } },
    );
  }

  const pathname = request.nextUrl.pathname;
  const codeWorkspaceUnavailable = isWebCodeWorkspaceApi(pathname) ? webCodeWorkspaceUnavailable() : undefined;
  let response: Response;
  if (codeWorkspaceUnavailable) response = codeWorkspaceUnavailable;
  else if (classifyNativeApiPath(pathname)) response = NextResponse.next();
  else if (signedWebhookPaths.has(pathname)) response = NextResponse.next();
  else if (!workosConfigured()) response = NextResponse.next();
  else {
    void event;
    const { session, headers, authorizationUrl } = await authkit(request);
    if (!session.user && !unauthenticatedPaths.has(pathname) && authorizationUrl) {
      response = handleAuthkitProxy(request, headers, { redirect: pathname === "/" ? new URL("/sign-in", request.url).toString() : authorizationUrl });
    } else if (classifyNativeBrowserPath(pathname)) {
      // Preserve AuthKit's browser session but let the native-only, read-only
      // grant checker authorize consent. findMembership can claim invitations.
      response = handleAuthkitProxy(request, headers);
    } else if (session.user && !isFusionIdentityAllowed(session.user) && !(await findMembership(session.user))) {
      if (deniedRecoveryPaths.has(pathname)) {
        response = handleAuthkitProxy(request, headers);
      } else if (pathname.startsWith("/api/")) {
        const { responseHeaders } = partitionAuthkitHeaders(request, headers);
        response = applyResponseHeaders(
          NextResponse.json({ error: "Fusion access is not authorized for this identity." }, { status: 403 }),
          responseHeaders,
        );
      } else {
        response = handleAuthkitProxy(request, headers, { redirect: "/access-denied" });
      }
    } else {
      response = handleAuthkitProxy(request, headers);
    }
  }

  if (exposure.ready) {
    response.headers.set("Strict-Transport-Security", "max-age=31536000; includeSubDomains");
  }
  return response;
}

export const config = {
  // The vault route owns the same ingress check and reads bounded archives directly.
  matcher: ["/((?!_next/static|_next/image|favicon.ico|icon.svg|apple-icon.png|manifest.webmanifest|icons/|spectrum\\.css$|api/native/v1/vault-sync$).*)"],
};
