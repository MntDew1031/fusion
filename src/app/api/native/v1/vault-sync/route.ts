import { handleNativeRequest } from "@/lib/native-auth/runtime";
import { assertPublicRequest, publicExposureStatus } from "@/lib/public-exposure";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";
export const maxDuration = 60;
async function vaultRequest(request: Request) {
  try { assertPublicRequest(request); }
  catch {
    return Response.json({ error: "Public ingress is not ready." }, { status: 503, headers: { "Cache-Control": "no-store" } });
  }
  const response = await handleNativeRequest(request, "api");
  if (publicExposureStatus().ready) response.headers.set("Strict-Transport-Security", "max-age=31536000; includeSubDomains");
  return response;
}

export async function GET(request: Request) { return vaultRequest(request); }
export async function POST(request: Request) { return vaultRequest(request); }
