import { NextResponse } from "next/server";
import { z } from "zod";
import {
  ConversationShareError,
  conversationShareExpirationSchema,
  createConversationShare,
  listConversationShares,
  refreshConversationShare,
  revokeConversationShare,
} from "@/lib/conversation-shares";
import { ConversationPortabilityError } from "@/lib/conversation-portability";
import { loadOwnedPortableConversation } from "@/lib/conversation-source";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { getServerResourceId } from "@/lib/server-identity";

export const runtime = "nodejs";

const threadQuerySchema = z.string().trim().min(1).max(160);
const createShareSchema = z.object({
  threadId: threadQuerySchema,
  expiration: conversationShareExpirationSchema,
});
const updateShareSchema = createShareSchema.extend({ id: z.string().uuid() });
const revokeShareSchema = z.object({ id: z.string().uuid() });

function errorResponse(error: unknown) {
  if (error instanceof ConversationShareError || error instanceof ConversationPortabilityError) {
    return NextResponse.json({ error: error.message }, { status: error.status, headers: { "Cache-Control": "no-store" } });
  }
  if (error instanceof z.ZodError) {
    return NextResponse.json({ error: "The conversation-sharing request is invalid." }, { status: 400, headers: { "Cache-Control": "no-store" } });
  }
  return NextResponse.json({ error: "Fusion could not update conversation sharing." }, { status: 500, headers: { "Cache-Control": "no-store" } });
}

async function boundedBody(request: Request) {
  return await readBoundedJson(request, 12_000);
}

export async function GET(request: Request) {
  const threadId = threadQuerySchema.safeParse(new URL(request.url).searchParams.get("threadId"));
  if (!threadId.success) return NextResponse.json({ error: "A valid conversation is required." }, { status: 400 });
  try {
    const ownerId = await getServerResourceId();
    // Verify ownership even when no share exists so another identity cannot
    // probe whether a thread has active links.
    await loadOwnedPortableConversation(ownerId, threadId.data);
    return NextResponse.json(
      { shares: await listConversationShares(ownerId, threadId.data) },
      { headers: { "Cache-Control": "no-store" } },
    );
  } catch (error) {
    return errorResponse(error);
  }
}

export async function POST(request: Request) {
  let body: unknown;
  try {
    body = await boundedBody(request);
  } catch (error) {
    return safetyErrorResponse(error) ?? errorResponse(error);
  }
  try {
    const parsed = createShareSchema.parse(body);
    const ownerId = await getServerResourceId();
    const conversation = await loadOwnedPortableConversation(ownerId, parsed.threadId);
    const share = await createConversationShare(ownerId, conversation, parsed.expiration);
    return NextResponse.json({ share }, { status: 201, headers: { "Cache-Control": "no-store" } });
  } catch (error) {
    return errorResponse(error);
  }
}

export async function PUT(request: Request) {
  let body: unknown;
  try {
    body = await boundedBody(request);
  } catch (error) {
    return safetyErrorResponse(error) ?? errorResponse(error);
  }
  try {
    const parsed = updateShareSchema.parse(body);
    const ownerId = await getServerResourceId();
    const conversation = await loadOwnedPortableConversation(ownerId, parsed.threadId);
    const share = await refreshConversationShare(ownerId, parsed.id, conversation, parsed.expiration);
    return NextResponse.json({ share }, { headers: { "Cache-Control": "no-store" } });
  } catch (error) {
    return errorResponse(error);
  }
}

export async function DELETE(request: Request) {
  let body: unknown;
  try {
    body = await boundedBody(request);
  } catch (error) {
    return safetyErrorResponse(error) ?? errorResponse(error);
  }
  try {
    const parsed = revokeShareSchema.parse(body);
    const ownerId = await getServerResourceId();
    await revokeConversationShare(ownerId, parsed.id);
    return new NextResponse(null, { status: 204, headers: { "Cache-Control": "no-store" } });
  } catch (error) {
    return errorResponse(error);
  }
}
