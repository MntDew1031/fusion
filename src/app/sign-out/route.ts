import { signOut } from "@workos-inc/authkit-nextjs";
import { redirect } from "next/navigation";
import { workosConfigured } from "@/lib/workos";

export async function GET(request: Request) {
  if (!workosConfigured()) redirect("/");
  await signOut({ returnTo: new URL("/", request.url).toString() });
}

