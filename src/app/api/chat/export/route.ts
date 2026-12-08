import { NextResponse } from "next/server";
import { z } from "zod";
import {
  conversationAsMarkdown,
  conversationExportFilename,
  ConversationPortabilityError,
} from "@/lib/conversation-portability";
import { loadOwnedPortableConversation } from "@/lib/conversation-source";
import { getServerResourceId } from "@/lib/server-identity";

export const runtime = "nodejs";

const exportQuerySchema = z.object({
  threadId: z.string().trim().min(1).max(160),
  format: z.enum(["markdown", "json"]).default("markdown"),
});

export async function GET(request: Request) {
  const url = new URL(request.url);
  const parsed = exportQuerySchema.safeParse({
    threadId: url.searchParams.get("threadId"),
    format: url.searchParams.get("format") ?? "markdown",
  });
  if (!parsed.success) {
    return NextResponse.json({ error: "A valid conversation and export format are required." }, { status: 400 });
  }
  try {
    const ownerId = await getServerResourceId();
    const conversation = await loadOwnedPortableConversation(ownerId, parsed.data.threadId);
    const isMarkdown = parsed.data.format === "markdown";
    const content = isMarkdown ? conversationAsMarkdown(conversation) : JSON.stringify(conversation, null, 2);
    const extension = isMarkdown ? "md" : "json";
    return new Response(content, {
      headers: {
        "Cache-Control": "no-store",
        "Content-Disposition": `attachment; filename="${conversationExportFilename(conversation, extension)}"`,
        "Content-Type": isMarkdown ? "text/markdown; charset=utf-8" : "application/json; charset=utf-8",
        "X-Content-Type-Options": "nosniff",
      },
    });
  } catch (error) {
    const known = error instanceof ConversationPortabilityError;
    return NextResponse.json(
      { error: known ? error.message : "Fusion could not export this conversation." },
      { status: known ? error.status : 500, headers: { "Cache-Control": "no-store" } },
    );
  }
}
