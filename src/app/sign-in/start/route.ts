import { getSignInUrl } from "@workos-inc/authkit-nextjs";
import { redirect } from "next/navigation";
import { workosConfigured } from "@/lib/workos";

export async function GET() {
  if (!workosConfigured()) redirect("/?auth=not-configured");
  redirect(await getSignInUrl());
}

