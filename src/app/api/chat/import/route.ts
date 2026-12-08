import { NextResponse } from "next/server";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import {
  ConversationImportError,
  conversationImportRequestSchema,
  parsePortableConversationArchive,
  portableConversationFingerprint,
  portableConversationMessages,
  previewConversationImport,
} from "@/lib/conversation-import";
import { getServerResourceId, serverWorkspaceAccessAllowed } from "@/lib/server-identity";
import { chatServerPresentation, withChatServerMetadata, withChatThreadWrite } from "@/lib/chat-server-assignment";
import { readChatServerCatalog } from "@/lib/connected-servers";
import { webCodeWorkspaceEnabled } from "@/lib/web-code-workspace";
import { mastra } from "@/mastra";

export const runtime = "nodejs";

function json(payload: unknown, status = 200) {
  return NextResponse.json(payload, { status, headers: { "Cache-Control": "no-store" } });
}

export async function POST(request: Request) {
  if (!(await serverWorkspaceAccessAllowed())) {
    return json({ error: "Conversation import requires a signed-in Fusion identity." }, 403);
  }
  let body: unknown;
  try {
    body = await readBoundedJson(request, 540_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? json({ error: "The conversation import request is invalid." }, 400);
  }
  const parsed = conversationImportRequestSchema.safeParse(body);
  if (!parsed.success) return json({ error: "Choose a valid conversation archive and action." }, 400);

  try {
    const preview = previewConversationImport(parsed.data.archive);
    if (parsed.data.action === "preview") return json({ preview });
    if (preview.fingerprint !== parsed.data.expectedFingerprint) {
      throw new ConversationImportError("The selected archive changed after review. Preview it again.", 409);
    }

    const { destinationThreadId } = parsed.data;
    const resourceId = await getServerResourceId();
    const memory = await mastra.getAgentById("coding-agent").getMemory();
    if (!memory) return json({ error: "Chat memory is unavailable." }, 503);
    return await withChatThreadWrite(destinationThreadId, async () => {
      if (await memory.getThreadById({ threadId: destinationThreadId })) {
        throw new ConversationImportError("That destination chat already exists. Try the import again.", 409);
      }
      const catalog = await readChatServerCatalog(resourceId);
      const selected = catalog.activeById.get(catalog.selectedId) ?? catalog.local;
      const conversation = parsePortableConversationArchive(parsed.data.archive);
      const thread = await memory.createThread({
        threadId: destinationThreadId,
        resourceId,
        title: conversation.title,
        metadata: withChatServerMetadata({
          fusionImport: {
            schema: conversation.schema,
            version: conversation.version,
            fingerprint: portableConversationFingerprint(conversation),
            sourceThreadId: conversation.threadId,
            sourceUpdatedAt: conversation.sourceUpdatedAt,
            importedAt: new Date().toISOString(),
          },
        }, { workspaceKey: webCodeWorkspaceEnabled() ? "browser-browser" : selected.workspaceKey }),
      });
      try {
        await memory.saveMessages({
          messages: portableConversationMessages({ conversation, destinationThreadId: thread.id, resourceId }),
        });
      } catch (error) {
        await memory.deleteThread(thread.id).catch(() => undefined);
        throw error;
      }

      return json({
        thread: { id: thread.id, title: thread.title ?? conversation.title, updatedAt: Date.now(), ...chatServerPresentation(thread, catalog) },
        importedMessages: conversation.messages.length,
        fingerprint: preview.fingerprint,
      }, 201);
    });
  } catch (error) {
    if (error instanceof ConversationImportError) return json({ error: error.message }, error.status);
    return json({ error: "Fusion could not import this conversation. Nothing was saved." }, 500);
  }
}

