import { NextResponse } from "next/server";
import { z } from "zod";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import { branchThreadTitle, chatBranchMessageIds, copyMessagesToBranch } from "@/lib/chat-branching";
import { presentChatHistory, recallChatHistory } from "@/lib/chat-history";
import { backfillChatServer, chatServerPresentation, readThreadServer, withChatServerMetadata, withChatThreadWrite } from "@/lib/chat-server-assignment";
import { readRecordedChatWorkspaces } from "@/lib/artifact-citations";
import { readChatServerCatalog } from "@/lib/connected-servers";
import { getServerResourceId } from "@/lib/server-identity";
import { mastra } from "@/mastra";

export const runtime = "nodejs";

const branchRequestSchema = z.object({
  sourceThreadId: z.string().min(1).max(160),
  newThreadId: z.string().min(1).max(160),
  boundaryMessageId: z.string().min(1).max(240),
  placement: z.enum(["before", "through"]),
});

function json(payload: unknown, status = 200) {
  return NextResponse.json(payload, {
    status,
    headers: { "Cache-Control": "no-store" },
  });
}

export async function POST(request: Request) {
  let body: unknown;
  try {
    body = await readBoundedJson(request, 20_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? json({ error: "Invalid request." }, 400);
  }

  const parsed = branchRequestSchema.safeParse(body);
  if (!parsed.success || parsed.data.sourceThreadId === parsed.data.newThreadId) {
    return json({ error: "A valid source, destination, and message boundary are required." }, 400);
  }

  const resourceId = await getServerResourceId();
  const agent = mastra.getAgentById("coding-agent");
  const memory = await agent.getMemory();
  if (!memory) return json({ error: "Chat memory is unavailable." }, 503);

  try {
    return await withChatThreadWrite(parsed.data.newThreadId, async () => {
      const [source, destination] = await Promise.all([
        memory.getThreadById({ threadId: parsed.data.sourceThreadId }),
        memory.getThreadById({ threadId: parsed.data.newThreadId }),
      ]);
      if (!source || source.resourceId !== resourceId) return json({ error: "Chat not found." }, 404);
      if (destination) return json({ error: "That branch already exists. Try again." }, 409);
      const [catalog, evidence] = await Promise.all([readChatServerCatalog(resourceId), readRecordedChatWorkspaces(resourceId)]);
      const sourceThread = await backfillChatServer(memory, resourceId, source, evidence);
      if (!sourceThread) return json({ error: "Chat not found." }, 404);
      const records = await recallChatHistory({ threadId: sourceThread.id, resourceId, perPage: 100 });
      const messageIds = chatBranchMessageIds(
        presentChatHistory(records),
        parsed.data.boundaryMessageId,
        parsed.data.placement,
      );
      const title = branchThreadTitle(sourceThread.title);
      const branchMetadata = {
        fusionBranch: {
          sourceThreadId: sourceThread.id,
          boundaryMessageId: parsed.data.boundaryMessageId,
          placement: parsed.data.placement,
        },
      };
      const assignment = readThreadServer(sourceThread.metadata);
      const thread = await memory.createThread({
        threadId: parsed.data.newThreadId,
        resourceId,
        title,
        metadata: assignment ? withChatServerMetadata(branchMetadata, {
          workspaceKey: assignment.workspaceKey,
          workspaceRoot: assignment.workspaceRoot,
        }) : branchMetadata,
      });
      if (messageIds.length > 0) {
        try {
          await memory.saveMessages({ messages: copyMessagesToBranch(records, messageIds, thread.id, resourceId) });
        } catch (error) {
          await memory.deleteThread(thread.id).catch(() => undefined);
          throw error;
        }
      }
      return json({
        thread: {
          id: thread.id,
          title: thread.title ?? title,
          updatedAt: thread.updatedAt.getTime(),
          ...chatServerPresentation(thread, catalog),
        },
        copiedMessages: messageIds.length,
      });
    });
  } catch (error) {
    const message = error instanceof Error ? error.message : "Fusion could not create this branch.";
    if (/selected message is no longer available/i.test(message)) return json({ error: message }, 409);
    return json({ error: "Fusion could not create this chat branch. Try again." }, 500);
  }
}
