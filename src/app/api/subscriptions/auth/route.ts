import { NextResponse } from "next/server";
import { z } from "zod";
import {
  answerSubscriptionLogin,
  logoutSubscription,
  readSubscriptionLogin,
  startSubscriptionLogin,
  SubscriptionAccessError,
} from "@/lib/subscription-runtime";
import { subscriptionRuntimeSchema } from "@/lib/provider-config";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { webCodeWorkspaceUnavailable } from "@/lib/web-code-workspace";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

const requestSchema = z.discriminatedUnion("action", [
  z.object({ action: z.literal("start"), runtime: subscriptionRuntimeSchema }),
  z.object({
    action: z.literal("answer"),
    sessionId: z.string().uuid(),
    value: z.string().trim().min(1).max(2_000),
  }),
  z.object({ action: z.literal("logout"), runtime: subscriptionRuntimeSchema }),
]);

function errorResponse(error: unknown) {
  return NextResponse.json(
    { error: error instanceof Error ? error.message : "Subscription sign-in failed." },
    { status: error instanceof SubscriptionAccessError ? error.status : 500 },
  );
}

export async function GET(request: Request) {
  const unavailable = webCodeWorkspaceUnavailable();
  if (unavailable) return unavailable;
  const sessionId = new URL(request.url).searchParams.get("sessionId");
  if (!sessionId || !z.string().uuid().safeParse(sessionId).success) {
    return NextResponse.json({ error: "A valid sign-in session is required." }, { status: 400 });
  }
  try {
    return NextResponse.json(await readSubscriptionLogin(sessionId));
  } catch (error) {
    return errorResponse(error);
  }
}

export async function POST(request: Request) {
  const unavailable = webCodeWorkspaceUnavailable();
  if (unavailable) return unavailable;
  let body: unknown;
  try {
    body = await readBoundedJson(request, 20_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? NextResponse.json({ error: "Invalid request." }, { status: 400 });
  }
  const parsed = requestSchema.safeParse(body);
  if (!parsed.success) {
    return NextResponse.json(
      { error: "Invalid subscription sign-in request.", issues: parsed.error.issues },
      { status: 400 },
    );
  }

  try {
    if (parsed.data.action === "start") {
      return NextResponse.json(await startSubscriptionLogin(parsed.data.runtime));
    }
    if (parsed.data.action === "answer") {
      return NextResponse.json(
        await answerSubscriptionLogin(parsed.data.sessionId, parsed.data.value),
      );
    }
    return NextResponse.json(await logoutSubscription(parsed.data.runtime));
  } catch (error) {
    return errorResponse(error);
  }
}
