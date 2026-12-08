import {
  createUIMessageStream,
  isToolUIPart,
} from "ai";
import { hostedChatResponse, hostedProtocolRefusal } from "@/lib/hosted-protocol";
import { MessageList } from "@mastra/core/agent/message-list";
import { NextResponse } from "next/server";
import { z } from "zod";
import { editorSnapshotSchema, fileChangeSchema } from "@/lib/editor-types";
import { validateChatAttachments } from "@/lib/chat-attachments";
import { persistedChatTurnId, serverChatInputMessages } from "@/lib/chat-persistence";
import {
  readBoundedJson,
  safetyErrorResponse,
  validateChatMessages,
} from "@/lib/http-safety";
import {
  subscriptionReasoningEffortSchema,
  subscriptionRuntimeSchema,
} from "@/lib/provider-config";
import {
  getSubscriptionPrincipal,
  getSubscriptionRuntimeStatus,
  runSubscriptionCodingTask,
  SubscriptionAccessError,
  subscriptionRuntimeLabel,
} from "@/lib/subscription-runtime";
import { getServerResourceId } from "@/lib/server-identity";
import { mastra } from "@/mastra";
import { agentAccessModeSchema, capAgentAccessMode, requiresAgentApproval } from "@/lib/agent-access";
import { readUserToolPolicy } from "@/lib/user-tool-policy-store";
import { loadMemoryVaultContext } from "@/lib/memory-vault";
import { AdminControlError, assertCapabilityAvailable, readIncidentControls } from "@/lib/admin-observability";
import { estimateModelInputTokens, ModelBudgetError, reserveModelBudget } from "@/lib/model-budget";
import { authorizeChatServer, ChatServerError, chatServerRequestFields, withChatThreadWrite } from "@/lib/chat-server-assignment";
import { enabledUserSkills } from "@/lib/user-skills";
import { readSharedBrowserPageContext } from "@/lib/browser-mcp-runtime";
import { latestUserPrompt } from "@/lib/repository-context";
import { browserPromptNeedsPageContext } from "@/lib/browser-intent";
import { webCodeWorkspaceUnavailable } from "@/lib/web-code-workspace";
import {
  chatMessageMetadataForStreamPart,
  type ChatMessage,
} from "@/lib/chat-ui-types";

export const runtime = "nodejs";
export const maxDuration = 150;

const requestSchema = z.object({
  messages: z.array(z.unknown()).min(1).max(40),
  editorState: editorSnapshotSchema,
  threadId: z.string().min(1).max(160),
  resourceId: z.string().min(1).max(160).optional(),
  subscriptionRuntime: subscriptionRuntimeSchema,
  subscriptionModelId: z.string().trim().min(1).max(200).default("codex-auto"),
  subscriptionReasoningEffort: subscriptionReasoningEffortSchema.default("medium"),
  ...chatServerRequestFields,
  agentMode: z.enum(["auto", "plan", "build", "review"]).default("auto"),
  agentAccessMode: agentAccessModeSchema.default("ask"),
});

function approvalResponses(messages: ChatMessage[]) {
  const latest = messages.at(-1);
  if (!latest || latest.role !== "assistant") return [];
  return latest.parts.flatMap((part) => {
    if (!isToolUIPart(part) || part.state !== "approval-responded") return [];
    if (part.type !== "tool-applyCodeChange") return [];
    const change = fileChangeSchema.safeParse(part.input);
    if (!change.success) return [];
    return [
      {
        toolCallId: part.toolCallId,
        approved: part.approval.approved,
        change: change.data,
      },
    ];
  });
}

async function persistSubscriptionMessages(
  messages: ChatMessage[],
  threadId: string,
  resourceId: string,
  responseMessageId: string,
  startedAt: string,
  userMessageId?: string,
) {
  const memory = await mastra.getAgentById("coding-agent").getMemory();
  if (!memory || messages.length === 0) return;

  await withChatThreadWrite(threadId, async () => {
    const thread = await memory.getThreadById({ threadId });
    if (thread?.resourceId !== resourceId) return;
    const store = await mastra.getStorage()?.getStore("memory");
    if (!store) return;
    const existing = await store.listMessagesById({ messageIds: messages.map(({ id }) => id) });
    if (existing.messages.some((message) => message.threadId !== threadId || message.resourceId !== resourceId)) return;
    const existingIds = new Set(existing.messages.map(({ id }) => id));
    const turnIds = new Map<string, string>();
    for (const message of existing.messages) {
      const turnId = persistedChatTurnId(message);
      if (turnId) turnIds.set(message.id, turnId);
    }
    if (userMessageId) {
      const turnId = turnIds.get(userMessageId) ?? crypto.randomUUID();
      turnIds.set(userMessageId, turnId);
      turnIds.set(responseMessageId, turnId);
    }
    const pending = messages.filter(({ id }) => !existingIds.has(id) || id === responseMessageId || id === userMessageId);
    const serverMessages = serverChatInputMessages(pending, turnIds, existing.messages).map((message) =>
      message.id === responseMessageId
        ? { ...message, metadata: { ...message.metadata, startedAt } }
        : message,
    );
    const dbMessages = new MessageList({ threadId, resourceId })
      .add(serverMessages, "input")
      .get.all.db();
    await memory.saveMessages({ messages: dbMessages });
  });
}

export async function POST(request: Request) {
  const unavailable = webCodeWorkspaceUnavailable();
  if (unavailable) return unavailable;
  const unsupported = hostedProtocolRefusal(request);
  if (unsupported) return unsupported;
  let body: unknown;
  try {
    body = await readBoundedJson(request);
  } catch (error) {
    return safetyErrorResponse(error) ?? NextResponse.json({ error: "Invalid request." }, { status: 400 });
  }
  const parsed = requestSchema.safeParse(body);
  if (!parsed.success) {
    return NextResponse.json(
      { error: "Invalid subscription chat request.", issues: parsed.error.issues },
      { status: 400 },
    );
  }
  try {
    validateChatMessages(parsed.data.messages);
    validateChatAttachments(parsed.data.messages);
  } catch (error) {
    return safetyErrorResponse(error) ?? NextResponse.json({ error: "Invalid chat messages." }, { status: 400 });
  }

  let principal;
  try {
    principal = await getSubscriptionPrincipal();
    const status = await getSubscriptionRuntimeStatus(parsed.data.subscriptionRuntime);
    if (!status.installed) {
      return NextResponse.json({ error: status.message }, { status: 503 });
    }
    if (!status.authenticated) {
      return NextResponse.json(
        { error: `Sign in to ${subscriptionRuntimeLabel(parsed.data.subscriptionRuntime)} in Provider settings first.` },
        { status: 401 },
      );
    }
  } catch (error) {
    return NextResponse.json(
      { error: error instanceof Error ? error.message : "Subscription access is unavailable." },
      { status: error instanceof SubscriptionAccessError ? error.status : 500 },
    );
  }

  const originalMessages = parsed.data.messages as ChatMessage[];
  const latestMessage = originalMessages.at(-1);
  const effectiveAgentAccessMode = capAgentAccessMode(parsed.data.agentAccessMode);
  const responses = approvalResponses(originalMessages);
  const resourceId = await getServerResourceId();
  const memory = await mastra.getAgentById("coding-agent").getMemory();
  if (!memory) return NextResponse.json({ error: "Chat memory is unavailable." }, { status: 503 });
  let workspaceKey: string;
  try {
    const scope = await authorizeChatServer(memory, {
      ownerId: resourceId,
      threadId: parsed.data.threadId,
      request: { ...parsed.data, confirmServerAssignment: originalMessages.at(-1)?.role === "user" && parsed.data.confirmServerAssignment },
      codeWorkspaceEnabled: true,
      admit: async (scope) => {
        if (!scope.canUseCodeWorkspace) throw new ChatServerError("server_unavailable", "Code tools are unavailable for this chat's server.");
        const controls = await readIncidentControls();
        assertCapabilityAvailable(controls, "agentExecution");
        assertCapabilityAvailable(controls, "subscriptionRuntimes");
        await reserveModelBudget(resourceId, parsed.data.subscriptionRuntime, estimateModelInputTokens({
          messages: parsed.data.messages,
          editorState: parsed.data.editorState,
        }));
      },
    });
    workspaceKey = scope.workspaceKey;
  } catch (error) {
    if (error instanceof ChatServerError) return NextResponse.json({ error: error.message, code: error.code, server: error.server }, { status: error.status });
    if (error instanceof AdminControlError || error instanceof ModelBudgetError) return NextResponse.json({ error: error.message }, { status: error.status });
    return NextResponse.json({ error: "Fusion could not verify this chat's server. Try again." }, { status: 503 });
  }
  const memoryVault = await loadMemoryVaultContext(
    resourceId,
    workspaceKey,
  );
  const userSkills = await enabledUserSkills(
    resourceId,
    workspaceKey,
  );
  const browserPageContext = originalMessages.at(-1)?.role === "user"
    && browserPromptNeedsPageContext(latestUserPrompt(originalMessages))
    ? await readSharedBrowserPageContext(resourceId, parsed.data.threadId, workspaceKey, request.signal)
    : null;
  const userToolPolicy = await readUserToolPolicy(resourceId);
  const streamStartedAt = new Date().toISOString();
  const streamExecutionId = crypto.randomUUID();
  const streamMetadata = (type: "start" | "finish" | "error") => {
    const metadata = chatMessageMetadataForStreamPart(
      { type, finishReason: type === "finish" ? "stop" : undefined },
      {
        startedAt: streamStartedAt,
        modelId: parsed.data.subscriptionModelId,
        providerKind: parsed.data.subscriptionRuntime,
        executionId: streamExecutionId,
      },
    );
    if (!metadata) throw new Error(`Unsupported subscription stream metadata part: ${type}`);
    return metadata;
  };
  const stream = createUIMessageStream<ChatMessage>({
    originalMessages,
    execute: async ({ writer }) => {
      writer.write({ type: "message-metadata", messageMetadata: streamMetadata("start") });
      try {
        if (responses.length > 0) {
          for (const response of responses) {
            if (response.approved) {
              writer.write({
                type: "tool-output-available",
                toolCallId: response.toolCallId,
                output: {
                  ...response.change,
                  applied: true,
                  version:
                    (parsed.data.editorState.files.find(
                      (file) => file.path === response.change.path,
                    )?.version ?? 0) + 1,
                },
              });
            } else {
              writer.write({ type: "tool-output-denied", toolCallId: response.toolCallId });
            }
          }
          writer.write({ type: "message-metadata", messageMetadata: streamMetadata("finish") });
          return;
        }

        const textId = `subscription-text-${crypto.randomUUID()}`;
        writer.write({ type: "text-start", id: textId });
        let wroteText = false;
        const result = await runSubscriptionCodingTask({
          runtime: parsed.data.subscriptionRuntime,
          principal,
          messages: parsed.data.messages,
          editorState: parsed.data.editorState,
          agentMode: parsed.data.agentMode,
          agentAccessMode: effectiveAgentAccessMode,
          modelId: parsed.data.subscriptionModelId,
          reasoningEffort: parsed.data.subscriptionReasoningEffort,
          memoryVault,
          userSkills,
          browserPageContext,
          onText: (text) => {
            writer.write({
              type: "text-delta",
              id: textId,
              delta: `${wroteText ? "\n\n" : ""}${text}`,
            });
            wroteText = true;
          },
        });
        if (!wroteText) {
          writer.write({ type: "text-delta", id: textId, delta: result.text });
        }
        writer.write({ type: "text-end", id: textId });

        for (const change of result.changes) {
          const toolCallId = `subscription-change-${crypto.randomUUID()}`;
          writer.write({
            type: "tool-input-available",
            toolCallId,
            toolName: "applyCodeChange",
            input: change,
            title: `${change.mode === "create" ? "Create" : "Update"} ${change.path}`,
          });
          if (requiresAgentApproval("applyCodeChange", effectiveAgentAccessMode, userToolPolicy)) {
            writer.write({
              type: "tool-approval-request",
              approvalId: `approval-${crypto.randomUUID()}`,
              toolCallId,
            });
          } else {
            writer.write({
              type: "tool-output-available",
              toolCallId,
              output: {
                ...change,
                applied: true,
                version:
                  (parsed.data.editorState.files.find((file) => file.path === change.path)?.version ?? 0) + 1,
              },
            });
          }
        }
        writer.write({ type: "message-metadata", messageMetadata: streamMetadata("finish") });
      } catch (error) {
        writer.write({ type: "message-metadata", messageMetadata: streamMetadata("error") });
        throw error;
      }
    },
    onError: () =>
      "The subscription-backed coding runtime stopped unexpectedly. Check the Fusion server logs for details.",
    onFinish: async ({ messages, responseMessage }) => {
      try {
        await persistSubscriptionMessages(
          messages,
          parsed.data.threadId,
          resourceId,
          responseMessage.id,
          streamStartedAt,
          latestMessage?.role === "user" ? latestMessage.id : undefined,
        );
      } catch (error) {
        console.error("Subscription chat history could not be persisted.", error);
      }
    },
  });

  return hostedChatResponse(request, { stream });
}
