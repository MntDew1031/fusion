import { handleAuth } from "@workos-inc/authkit-nextjs";
import type { NextRequest } from "next/server";

export function GET(request: NextRequest): Promise<Response> | Response {
  const parameters = new URL(request.url).searchParams;
  if (
    parameters.getAll("code").length !== 1 ||
    parameters.getAll("state").length !== 1 ||
    !parameters.get("code")?.trim() ||
    !parameters.get("state")?.trim()
  ) {
    return new Response("Missing auth parameters", {
      status: 400,
      headers: { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store" },
    });
  }

  return handleAuth({
    returnPathname: "/",
    baseURL: process.env.FUSION_PUBLIC_URL,
  })(request);
}

