import { handleNativeRequest } from "@/lib/native-auth/runtime";
import { assertPublicRequest, publicExposureStatus } from "@/lib/public-exposure";
import { SHARE_DISABLED, shareEnabled } from "@/lib/share-feature";
import { noStoreJson } from "@/lib/native-auth/http";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";
export const maxDuration = 60;
async function storageRequest(request: Request) {
  try { assertPublicRequest(request); }
  catch {
    return Response.json({ error: "Public ingress is not ready." }, { status: 503, headers: { "Cache-Control": "no-store" } });
  }
  const response = shareEnabled() ? await handleNativeRequest(request, "api") : noStoreJson(SHARE_DISABLED, 404);
  if (publicExposureStatus().ready) response.headers.set("Strict-Transport-Security", "max-age=31536000; includeSubDomains");
  return response;
}

export async function GET(request: Request) { return storageRequest(request); }
export async function PATCH(request: Request) { return storageRequest(request); }
export async function DELETE(request: Request) { return storageRequest(request); }
