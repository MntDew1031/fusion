import type { UIMessageChunk } from "ai";
import { hostedChatResponse, hostedProtocolRefusal } from "@/lib/hosted-protocol";
import { NextResponse } from "next/server";
import { presentChatHistory, recallChatHistory } from "@/lib/chat-history";
import {
  recoveredAssistantChunks,
  recoverableAssistantMessage,
  type ChatRecoveryCursor,
} from "@/lib/chat-stream-recovery";
import { threadBelongsToResource } from "@/lib/chat-threads";
import { getServerResourceId } from "@/lib/server-identity";
import { mastra } from "@/mastra";

export const runtime = "nodejs";
export const maxDuration = 120;

const POLL_INTERVAL_MS = 250;
const RECOVERY_TIMEOUT_MS = 110_000;

function boundedQueryValue(url: URL, name: string, maxLength = 200) {
  const value = url.searchParams.get(name)?.trim();
  return value && value.length <= maxLength ? value : undefined;
}

function chunksToStream(chunks: readonly UIMessageChunk[]) {
  return new ReadableStream<UIMessageChunk>({
    start(controller) {
      for (const chunk of chunks) controller.enqueue(chunk);
      controller.close();
    },
  });
}

export async function GET(request: Request) {
  const unsupported = hostedProtocolRefusal(request);
  if (unsupported) return unsupported;
  const url = new URL(request.url);
  const threadId = boundedQueryValue(url, "threadId", 160);
  if (!threadId) return NextResponse.json({ error: "A valid chat is required." }, { status: 400 });

  const resourceId = await getServerResourceId();
  const memory = await mastra.getAgentById("coding-agent").getMemory();
  if (!memory) return NextResponse.json({ error: "Chat memory is unavailable." }, { status: 503 });
  const thread = await memory.getThreadById({ threadId });
  if (!threadBelongsToResource(thread, resourceId)) {
    return NextResponse.json({ error: "This chat belongs to a different Fusion identity." }, { status: 403 });
  }

  const cursor: ChatRecoveryCursor = {
    lastAssistantMessageId: boundedQueryValue(url, "lastAssistantMessageId", 200),
    lastUserMessageId: boundedQueryValue(url, "lastUserMessageId", 200),
    executionId: boundedQueryValue(url, "executionId", 160),
  };
  const deadline = Date.now() + RECOVERY_TIMEOUT_MS;

  while (Date.now() < deadline) {
    const messages = presentChatHistory(await recallChatHistory({ threadId, resourceId, perPage: 100 }));
    const recovered = recoverableAssistantMessage(messages, cursor);
    if (recovered) {
      return hostedChatResponse(request, {
        stream: chunksToStream(recoveredAssistantChunks(recovered)),
        headers: { "Cache-Control": "no-store" },
      });
    }
    await new Promise((resolve) => setTimeout(resolve, POLL_INTERVAL_MS));
  }

  return new Response(null, { status: 204, headers: { "Cache-Control": "no-store" } });
}
