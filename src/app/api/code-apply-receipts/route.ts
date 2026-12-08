import { webCodeWorkspaceUnavailable } from "@/lib/web-code-workspace";
import { NextResponse } from "next/server";
import { z } from "zod";
import {
  buildCodeApplyReceiptEvent,
  codeApplyReceiptRequestSchema,
} from "@/lib/code-apply-receipt";
import { readBoundedJson, safetyErrorResponse } from "@/lib/http-safety";
import {
  getServerResourceId,
  serverWorkspaceAccessAllowed,
} from "@/lib/server-identity";
import { memoryWorkspaceKey } from "@/lib/memory-vault-types";
import { threadBelongsToResource } from "@/lib/chat-threads";
import { mastra } from "@/mastra";

export const runtime = "nodejs";

function noStoreJson(payload: unknown, status = 200) {
  return NextResponse.json(payload, {
    status,
    headers: { "Cache-Control": "no-store" },
  });
}

export async function POST(request: Request) {
  const unavailable = webCodeWorkspaceUnavailable();
  if (unavailable) return unavailable;
  let body: unknown;
  try {
    body = await readBoundedJson(request, 550_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? noStoreJson({ error: "Invalid Code Apply receipt." }, 400);
  }
  const parsed = codeApplyReceiptRequestSchema.safeParse(body);
  if (!parsed.success) return noStoreJson({ error: "Invalid Code Apply receipt.", issues: parsed.error.issues }, 400);

  try {
    if (!(await serverWorkspaceAccessAllowed())) {
      return noStoreJson({ error: "Code Apply receipts require a signed-in Fusion identity." }, 403);
    }
    const ownerId = await getServerResourceId();
    const agent = mastra.getAgentById("coding-agent");
    const memory = await agent.getMemory();
    const thread = await memory?.getThreadById({ threadId: parsed.data.threadId });
    if (!threadBelongsToResource(thread, ownerId)) {
      return noStoreJson({ error: "This Code Apply receipt belongs to a different Fusion identity." }, 409);
    }
    const workspaceKey = memoryWorkspaceKey(
      parsed.data.workspaceMode,
      parsed.data.workspaceConnectionId,
      parsed.data.workspaceRoot,
    );
    const event = buildCodeApplyReceiptEvent(parsed.data, workspaceKey);
    const workflow = mastra.getWorkflow("codeApplyReceiptWorkflow");
    const run = await workflow.createRun({ resourceId: ownerId });
    const result = await run.start({ inputData: event });
    if (result.status !== "success") {
      return noStoreJson({ error: `Code Apply receipt ended with status ${result.status}.` }, 500);
    }
    return noStoreJson({ receipt: result.result });
  } catch (error) {
    if (error instanceof z.ZodError) return noStoreJson({ error: "Invalid Code Apply receipt.", issues: error.issues }, 400);
    return noStoreJson({ error: error instanceof Error ? error.message : "Code Apply receipt could not be persisted." }, 500);
  }
}
