import { NextResponse } from "next/server";
import {
  getSubscriptionRuntimeStatus,
  SubscriptionAccessError,
} from "@/lib/subscription-runtime";
import { subscriptionRuntimeSchema } from "@/lib/provider-config";
import { webCodeWorkspaceUnavailable } from "@/lib/web-code-workspace";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export async function GET(request: Request) {
  const unavailable = webCodeWorkspaceUnavailable();
  if (unavailable) return unavailable;
  const parsed = subscriptionRuntimeSchema.safeParse(
    new URL(request.url).searchParams.get("runtime"),
  );
  if (!parsed.success) {
    return NextResponse.json({ error: "Unknown subscription runtime." }, { status: 400 });
  }

  try {
    return NextResponse.json(await getSubscriptionRuntimeStatus(parsed.data));
  } catch (error) {
    return NextResponse.json(
      { error: error instanceof Error ? error.message : "Status check failed." },
      { status: error instanceof SubscriptionAccessError ? error.status : 500 },
    );
  }
}
