import { NextResponse } from "next/server";
import { userToolPolicySchema } from "@/lib/agent-access";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import {
  readUserToolPolicy,
  userToolPolicyEnvelope,
  writeUserToolPolicy,
} from "@/lib/user-tool-policy-store";

export const runtime = "nodejs";

async function authorize() {
  if (!(await serverWorkspaceAccessAllowed())) {
    throw new Error("Agent policy access requires a signed-in Fusion identity.");
  }
  return getServerResourceId();
}

export async function GET() {
  try {
    const ownerId = await authorize();
    return NextResponse.json(userToolPolicyEnvelope(await readUserToolPolicy(ownerId)));
  } catch (error) {
    return NextResponse.json(
      { error: error instanceof Error ? error.message : "Agent policy could not be loaded." },
      { status: 403, headers: { "Cache-Control": "no-store" } },
    );
  }
}

export async function PUT(request: Request) {
  let body: unknown;
  try {
    body = await readBoundedJson(request, 4_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? NextResponse.json({ error: "Invalid agent policy." }, { status: 400 });
  }

  const parsed = userToolPolicySchema.safeParse(body);
  if (!parsed.success) {
    return NextResponse.json({ error: "Invalid agent policy.", issues: parsed.error.issues }, { status: 400 });
  }

  try {
    const ownerId = await authorize();
    return NextResponse.json(userToolPolicyEnvelope(await writeUserToolPolicy(ownerId, parsed.data)));
  } catch (error) {
    return NextResponse.json(
      { error: error instanceof Error ? error.message : "Agent policy could not be saved." },
      { status: 403 },
    );
  }
}
