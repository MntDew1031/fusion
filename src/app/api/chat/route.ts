import { chatSyncEnabled } from "@/lib/chat-sync-feature";
import { workosConfigured } from "@/lib/workos";
import { ChatSyncError } from "@/lib/chat-sync-contract";
import { chatSyncDeleted, deleteSyncedChat, undoSyncedChat, patchSyncedChatPresentation } from "@/lib/chat-sync-store";
import { handleChatStream } from "@mastra/ai-sdk";
import { toAISdkV5Messages } from "@mastra/ai-sdk/ui";
import { RequestContext } from "@mastra/core/request-context";
import { isToolUIPart, type UIMessage } from "ai";
import { hostedChatResponse, hostedProtocolRefusal } from "@/lib/hosted-protocol";
import { NextResponse } from "next/server";
import { z } from "zod";
import {
  editorSnapshotSchema,
  type EditorRequestContext,
} from "@/lib/editor-types";
import { providerConfigSchema } from "@/lib/provider-config";
import { getProviderModelCatalog } from "@/lib/provider-model-catalog";
import { readProviderContextOverride } from "@/lib/provider-context-overrides";
import { resolveModelContext } from "@/lib/provider-model";
import { sanitizeMessagesForMastra } from "@/lib/chat-message-safety";
import { presentChatHistory, recallChatHistory } from "@/lib/chat-history";
import { persistedChatTurnId, persistAssistantMessageMetadata, serverChatInputMessages } from "@/lib/chat-persistence";
import { normalizeChatAttachmentsForModel, validateChatAttachments } from "@/lib/chat-attachments";
import {
  readBoundedJson,
  safetyErrorResponse,
  validateChatMessages,
} from "@/lib/http-safety";
import { assertProviderAllowed, ProviderAccessError } from "@/lib/provider-security";
import {
  getServerResourceId,
  serverWorkspaceAccessAllowed,
} from "@/lib/server-identity";
import { mastra } from "@/mastra";
import { environmentProviderConfig, reportedProviderTokenUsage } from "@/mastra/model";
import { WEB_PROMPT_CONTEXT_LIMIT } from "@/mastra/web-prompt-context";
import { Memory } from "@mastra/memory";
import { agentAccessModeSchema, capAgentAccessMode, requiresAgentApproval } from "@/lib/agent-access";
import { readUserToolPolicy } from "@/lib/user-tool-policy-store";
import { buildRepositoryContext, latestUserPrompt } from "@/lib/repository-context";
import { resolveModelCapability } from "@/lib/model-capability";
import { companionApprovalAvailability, getApprovalTargets, mergeSuspendedApprovals, suspendedApprovalWorkspace } from "@/lib/suspended-approval";
import { isBrowserAgentToolName } from "@/lib/browser-tool-policy";
import { loadMemoryVaultContext } from "@/lib/memory-vault";
import { webCodeWorkspaceEnabled, webCodeWorkspaceUnavailable } from "@/lib/web-code-workspace";
import { isWebCodeWorkspaceTool } from "@/lib/web-companion-copy";
import { AdminControlError, assertCapabilityAvailable, readIncidentControls } from "@/lib/admin-observability";
import { estimateModelInputTokens, ModelBudgetError, reserveModelBudget } from "@/lib/model-budget";
import {
  createArtifactCitationEvidence,
  extractUserSuppliedUrls,
  formatCitationGuidance,
  readRecordedChatWorkspaces,
} from "@/lib/artifact-citations";
import {
  chatThreadPresentation,
  shortThreadTitle,
  threadCanBeDeletedByResource,
  titleForPersistedThread,
} from "@/lib/chat-threads";
import {
  authorizeChatServer,
  backfillChatServer,
  ChatServerError,
  chatServerPresentation,
  chatServerRequestFields,
  moveChatServer,
  readThreadServer,
  withChatThreadWrite,
} from "@/lib/chat-server-assignment";
import { readChatServerCatalog } from "@/lib/connected-servers";
import { browserAgentRunTools, readSharedBrowserPageContext, type BrowserAgentRunTools } from "@/lib/browser-mcp-runtime";
import { browserPromptNeedsPageContext, browserRunPolicy } from "@/lib/browser-intent";
import { agentRunPolicy } from "@/lib/agent-run-policy";
import {
  chatMessageMetadataForStreamPart,
  normalizeChatMessageMetadata,
  type ChatMessage,
} from "@/lib/chat-ui-types";
import {
  consumeDetachedSseStream,
  type AssistantStreamEnvelope,
} from "@/lib/chat-stream-recovery";

export const runtime = "nodejs";
export const maxDuration = 120;

const requestSchema = z.object({
  messages: z.array(z.unknown()).min(1).max(40),
  editorState: editorSnapshotSchema,
  threadId: z.string().min(1).max(160),
  resourceId: z.string().min(1).max(160).optional(),
  providerConfig: providerConfigSchema.optional(),
  serverModelId: z.string().trim().min(1).max(200).optional(),
  ...chatServerRequestFields,
  agentMode: z.enum(["auto", "plan", "build", "review"]).default("auto"),
  agentAccessMode: agentAccessModeSchema.default("ask"),
});

const deleteThreadSchema = z.object({
  threadId: z.string().min(1).max(160),
});

const updateThreadSchema = z.object({
  threadId: z.string().min(1).max(160),
  title: z.string().trim().min(1).max(160).optional(),
  pinned: z.boolean().optional(),
  archived: z.boolean().optional(),
  undoRevision: z.string().regex(/^[a-f0-9]{64}$/).optional(),
  moveToServerId: z.string().regex(/^[a-f0-9]{64}$/).optional(),
}).strict().refine((value) => {
  const hasPresentationPatch = value.title !== undefined || value.pinned !== undefined || value.archived !== undefined;
  if (value.undoRevision) return !value.moveToServerId && !hasPresentationPatch;
  return value.moveToServerId ? !hasPresentationPatch : hasPresentationPatch;
}, { message: "Choose a chat setting or a server move." });

function noStoreJson(payload: unknown, status = 200) {
  return NextResponse.json(payload, {
    status,
    headers: { "Cache-Control": "no-store" },
  });
}

function chatServerErrorResponse(error: ChatServerError) {
  return noStoreJson({ error: error.message, code: error.code, server: error.server }, error.status);
}

async function persistCompletedStreamEnvelope(
  envelope: AssistantStreamEnvelope,
  threadId: string,
  resourceId: string,
  turnId?: string,
) {
  const metadata = normalizeChatMessageMetadata(envelope.finishMetadata);
  if (!envelope.messageId || !metadata?.executionId || metadata.status !== "complete") return;
  const memoryStore = await mastra.getStorage()?.getStore("memory");
  if (!memoryStore) return;

  // Mastra and the detached response branch finish concurrently. Wait for the
  // assistant row, merge the safe final envelope, then verify our exact cursor
  // survived any trailing adapter write before making it eligible for replay.
  for (let attempt = 0; attempt < 40; attempt += 1) {
    const existing = await memoryStore.listMessagesById({ messageIds: [envelope.messageId] });
    if (existing.messages.length === 0) {
      await new Promise((resolve) => setTimeout(resolve, 250));
      continue;
    }
    const current = existing.messages[0];
    if (!current || current.role !== "assistant" || current.threadId !== threadId || current.resourceId !== resourceId) return;
    await persistAssistantMessageMetadata(memoryStore, current, metadata, turnId);
    await new Promise((resolve) => setTimeout(resolve, 250));
    const verified = await memoryStore.listMessagesById({ messageIds: [envelope.messageId] });
    const persisted = normalizeChatMessageMetadata(verified.messages[0]?.content.metadata);
    if (persisted?.executionId === metadata.executionId && persisted.status === "complete") return;
  }
}

async function persistCompletedExecution(input: {
  readonly threadId: string;
  readonly resourceId: string;
  readonly preferredAssistantIds: readonly string[];
  readonly metadata: ChatMessage["metadata"];
  readonly turnId?: string;
}) {
  const metadata = normalizeChatMessageMetadata(input.metadata);
  if (!metadata?.executionId || metadata.status !== "complete" || input.preferredAssistantIds.length === 0) return;
  const memoryStore = await mastra.getStorage()?.getStore("memory");
  if (!memoryStore) return;

  // Use this run's exact response IDs. The detached stream also has its own
  // message ID, so concurrent turns never need to guess from transcript order.
  for (let attempt = 0; attempt < 12; attempt += 1) {
    const { messages } = await memoryStore.listMessagesById({ messageIds: [...input.preferredAssistantIds] });
    const current = input.preferredAssistantIds.map((id) => messages.find((message) => message.id === id))
      .findLast((message) => message?.role === "assistant" && message.threadId === input.threadId
        && message.resourceId === input.resourceId);
    if (!current) {
      await new Promise((resolve) => setTimeout(resolve, 100));
      continue;
    }
    await persistAssistantMessageMetadata(memoryStore, current, metadata, input.turnId);
    const verified = await memoryStore.listMessagesById({ messageIds: [current.id] });
    const persisted = normalizeChatMessageMetadata(verified.messages[0]?.content.metadata);
    if (persisted?.executionId === metadata.executionId && persisted.status === "complete") return;
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  console.error("Fusion could not persist completed chat execution metadata", {
    threadId: input.threadId,
    executionId: metadata.executionId,
  });
}

export async function POST(request: Request) {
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
      { error: "Invalid chat request", issues: parsed.error.issues },
      { status: 400 },
    );
  }

  let modelMessages: ChatMessage[];
  let validatedAttachments: ReturnType<typeof validateChatAttachments> = [];
  try {
    validateChatMessages(parsed.data.messages);
    validatedAttachments = validateChatAttachments(parsed.data.messages);
    modelMessages = normalizeChatAttachmentsForModel(parsed.data.messages as ChatMessage[]);
    if (parsed.data.providerConfig) assertProviderAllowed(parsed.data.providerConfig);
  } catch (error) {
    const safetyResponse = safetyErrorResponse(error);
    if (safetyResponse) return safetyResponse;
    return NextResponse.json(
      { error: error instanceof Error ? error.message : "The provider is not allowed." },
      { status: error instanceof ProviderAccessError ? 403 : 400 },
    );
  }

  const codeWorkspaceEnabled = webCodeWorkspaceEnabled();
  const latest = modelMessages.at(-1);
  if (latest?.role === "assistant" && latest.parts.some((part) => isToolUIPart(part)
    && part.state === "approval-responded"
    && isWebCodeWorkspaceTool(part.type === "dynamic-tool" ? part.toolName : part.type))) {
    const unavailable = webCodeWorkspaceUnavailable();
    if (unavailable) return unavailable;
  }
  const mutationAuthorized = await serverWorkspaceAccessAllowed();
  if (codeWorkspaceEnabled && parsed.data.workspaceMode === "server" && !mutationAuthorized) {
    return NextResponse.json(
      { error: "Server workspace access requires WorkOS identity or explicit trusted local-owner mode." },
      { status: 403 },
    );
  }
  const resourceId = await getServerResourceId();
  const agent = mastra.getAgentById("coding-agent");
  const memory = await agent.getMemory();
  if (!memory) return noStoreJson({ error: "Chat memory is unavailable." }, 503);
  const { threadId } = parsed.data;
  const targets = getApprovalTargets(modelMessages);
  const selectedProvider = parsed.data.providerConfig ?? (parsed.data.serverModelId ? {
    ...environmentProviderConfig,
    modelId: parsed.data.serverModelId,
  } : environmentProviderConfig);
  const providerContext = await Promise.all([
    getProviderModelCatalog(resourceId, selectedProvider),
    readProviderContextOverride(resourceId, parsed.data.providerConfig, selectedProvider.modelId),
  ]).catch((error: unknown) => error instanceof ProviderAccessError ? null : undefined);
  if (providerContext === null) return noStoreJson({ error: "The model provider is not allowed." }, 403);
  if (!providerContext) return noStoreJson({ error: "Fusion could not load the model context settings. Try again." }, 503);
  const [catalog, contextOverride] = providerContext;
  if (catalog.reason === "busy" && catalog.lastUpdated === null) {
    return noStoreJson({ error: catalog.message ?? "Model discovery is busy." }, 503);
  }
  const selectedModel = catalog.catalog.find(({ id }) => id === selectedProvider.modelId);
  const modelContext = resolveModelContext(selectedModel, contextOverride);
  const toolsSupported = selectedModel?.supportsFunctionCalling !== false;
  const reasoningSupported = selectedModel?.supportsReasoning !== false;
  if (targets.size && !toolsSupported) {
    return noStoreJson({ error: "The selected model does not support tools. Switch to the model used for this approval." }, 409);
  }
  const browserApprovals: string[] = [];
  const providerMode = parsed.data.providerConfig?.kind ?? "server";
  const workspaceToolsAllowed = (scope: { canUseCodeWorkspace: boolean; workspaceMode: "browser" | "server" }) =>
    scope.canUseCodeWorkspace && (scope.workspaceMode !== "server" || mutationAuthorized);
  const scopedEditorState = (scope: Parameters<typeof workspaceToolsAllowed>[0]) =>
    workspaceToolsAllowed(scope) ? parsed.data.editorState : { activePath: "", selection: null, files: [] };
  let assignment;
  try {
    assignment = await authorizeChatServer(memory, {
      ownerId: resourceId,
      threadId,
      request: { ...parsed.data, confirmServerAssignment: latest?.role === "user" && parsed.data.confirmServerAssignment },
      codeWorkspaceEnabled,
      admit: async (scope) => {
        if (targets.size) {
          const { runs } = await agent.listSuspendedRuns({ threadId, resourceId });
          const enableTools = workspaceToolsAllowed(scope);
          const workflows = await mastra.getStorage()?.getStore("workflows");
          const origin = await suspendedApprovalWorkspace(targets, runs, {
            threadId,
            resourceId,
            workspaceKey: scope.workspaceKey,
            workspaceRoot: enableTools && scope.workspaceMode === "server" ? scope.workspaceRoot : undefined,
          }, async (runId) => await workflows?.loadWorkflowSnapshot({ workflowName: "agentic-loop", runId }) ?? null);
          if (origin === "server-changed") {
            throw new ChatServerError("approval_server_changed", "This approval belongs to the chat's previous server. Send a new message to continue.");
          }
          if (origin === "stale") {
            throw new ChatServerError("approval_stale", "This approval is no longer pending or its server cannot be verified. Send a new message to continue.");
          }
          if (!enableTools && companionApprovalAvailability(targets, runs) === "code-workspace") {
            throw new ChatServerError("approval_unavailable", "Code tools are unavailable for this chat's server.");
          }
          const approved = getApprovalTargets(modelMessages, true);
          for (const run of runs) {
            for (const call of run.toolCalls) {
              if (call.requiresApproval && call.toolName && isBrowserAgentToolName(call.toolName)
                && approved.has(`${run.runId}::${call.toolCallId}`)) browserApprovals.push(call.toolName);
            }
          }
        }
        assertCapabilityAvailable(await readIncidentControls(), "agentExecution");
        await reserveModelBudget(resourceId, providerMode, estimateModelInputTokens({
          messages: parsed.data.messages,
          editorState: scopedEditorState(scope),
        }));
      },
    });
  } catch (error) {
    if (error instanceof ChatServerError) {
      return (error.code === "approval_unavailable" ? webCodeWorkspaceUnavailable() : undefined)
        ?? chatServerErrorResponse(error);
    }
    if (error instanceof AdminControlError || error instanceof ModelBudgetError) return noStoreJson({ error: error.message }, error.status);
    return noStoreJson({ error: "Fusion could not verify this chat's server. Try again." }, 503);
  }
  const lastUserMessageId = modelMessages.findLast((message) => message.role === "user")?.id;
  const inputRoles = new Map(modelMessages.map((message) => [message.id, message.role]));
  const store = await mastra.getStorage()?.getStore("memory");
  const existing = await store?.listMessagesById({ messageIds: [...inputRoles.keys()] });
  const turnIds = new Map<string, string>();
  for (const message of existing?.messages ?? []) {
    if (message.role !== inputRoles.get(message.id) || message.threadId !== threadId || message.resourceId !== resourceId) {
      return noStoreJson({ error: "This message id is already in use." }, 409);
    }
    const existingTurnId = persistedChatTurnId(message);
    if (existingTurnId) turnIds.set(message.id, existingTurnId);
  }
  const turnId = lastUserMessageId ? turnIds.get(lastUserMessageId) ?? crypto.randomUUID() : undefined;
  if (lastUserMessageId && turnId) turnIds.set(lastUserMessageId, turnId);

  const { workspaceKey, workspaceMode, workspaceConnectionId, workspaceRoot } = assignment;
  const enableWorkspaceTools = toolsSupported && workspaceToolsAllowed(assignment);
  const editorState = toolsSupported ? scopedEditorState(assignment) : { activePath: "", selection: null, files: [] };
  const memoryVault = await loadMemoryVaultContext(resourceId, workspaceKey, {
    scopeServer: !codeWorkspaceEnabled,
    maxPreloadedBytes: modelContext.inputBudgetTokens,
  });
  if (memory instanceof Memory && process.env.FUSION_OBSERVATIONAL_MEMORY_ENABLED === "true") {
    const observer = await memory.omEngine;
    const record = await observer?.getOrCreateRecord(threadId, resourceId);
    const overrides = record?.config._overrides as { observation?: { messageTokens?: number }; reflection?: { observationTokens?: number } } | undefined;
    const reflectionBudget = Math.min(12_000, modelContext.inputBudgetTokens);
    if (observer && (overrides?.observation?.messageTokens !== modelContext.inputBudgetTokens
      || overrides?.reflection?.observationTokens !== reflectionBudget)) {
      await observer.updateRecordConfig(threadId, resourceId, {
        observation: { messageTokens: modelContext.inputBudgetTokens },
        reflection: { observationTokens: reflectionBudget },
      });
    }
  }
  const citationEvidence = await createArtifactCitationEvidence({
    ownerId: resourceId,
    threadId: parsed.data.threadId,
    workspaceKey,
    attachments: validatedAttachments,
    urls: extractUserSuppliedUrls(latestUserPrompt(parsed.data.messages)),
  }).catch(() => null);
  const effectiveAgentAccessMode = capAgentAccessMode(parsed.data.agentAccessMode);
  const userToolPolicy = await readUserToolPolicy(resourceId);
  const capability = resolveModelCapability({
    modelId: selectedProvider.modelId,
    providerConfig: selectedProvider,
  });

  const requestContext = new RequestContext<EditorRequestContext>();
  requestContext.set("editor-state", editorState);
  requestContext.set("web-code-workspace-enabled", enableWorkspaceTools);
  requestContext.set("workspace-mode", workspaceMode);
  requestContext.set("workspace-connection-id", workspaceConnectionId ?? "mounted");
  requestContext.set("workspace-root", workspaceRoot);
  requestContext.set("interaction-mode", parsed.data.agentMode);
  requestContext.set("agent-access-mode", effectiveAgentAccessMode);
  requestContext.set("user-tool-policy", userToolPolicy);
  requestContext.set("mutation-authorized", mutationAuthorized);
  requestContext.set("workflow-resource-id", `${resourceId}:${parsed.data.threadId}`);
  requestContext.set("repository-context", buildRepositoryContext(
    editorState,
    latestUserPrompt(modelMessages),
    capability.contextFiles,
  ));
  requestContext.set("model-capability", capability);
  requestContext.set("web-input-budget", modelContext.inputBudgetTokens);
  requestContext.set("web-tools-supported", toolsSupported);
  requestContext.set("web-reasoning-supported", reasoningSupported);
  requestContext.set("memory-owner-id", resourceId);
  requestContext.set("browser-thread-id", parsed.data.threadId);
  const prompt = latestUserPrompt(modelMessages);
  const browserConnection = new AbortController();
  const browserSignal = AbortSignal.any([request.signal, browserConnection.signal]);
  const browserRun: BrowserAgentRunTools = toolsSupported
    ? await browserAgentRunTools(resourceId, parsed.data.threadId, workspaceKey, browserSignal)
    : { state: "disabled", tools: {} };
  if (browserApprovals.some((name) => !Object.hasOwn(browserRun.tools, name))) {
    return NextResponse.json({ error: "This browser approval has expired. Ask Fusion to inspect the current page again." }, { status: 409 });
  }
  requestContext.set("browser-run-state", browserRun.state);
  const browserPageContext = browserRun.state === "ready"
    && modelMessages.at(-1)?.role === "user" && browserPromptNeedsPageContext(prompt)
    ? await readSharedBrowserPageContext(resourceId, parsed.data.threadId, workspaceKey, request.signal)
    : null;
  if (browserPageContext) requestContext.set("browser-page-context", browserPageContext.slice(0, 12_000));
  const browserPolicy = browserRunPolicy({
    prompt,
    strictToolProtocol: ["ollama", "llamacpp", "litellm", "custom"].includes(selectedProvider.kind),
    browserReady: browserRun.state === "ready",
    pageContextAvailable: Boolean(browserPageContext),
    browserToolNames: Object.keys(browserRun.tools),
  });
  const runPolicy = agentRunPolicy({
    prompt,
    capability,
    browserToolChoice: browserPolicy.toolChoice,
  });
  requestContext.set("direct-response-only", !toolsSupported || runPolicy.directResponseOnly);
  requestContext.set("memory-vault", memoryVault);
  requestContext.set("citation-owner-id", resourceId);
  if (citationEvidence) {
    requestContext.set("citation-evidence-id", citationEvidence.id);
    requestContext.set("citation-guidance", formatCitationGuidance(citationEvidence));
  }
  if (parsed.data.providerConfig) {
    requestContext.set("provider-config", parsed.data.providerConfig);
  } else if (parsed.data.serverModelId) {
    requestContext.set("provider-config", {
      ...environmentProviderConfig,
      modelId: parsed.data.serverModelId,
    });
  }

  const streamStartedAt = new Date().toISOString();
  const streamExecutionId = crypto.randomUUID();
  let streamTokenMetrics: ReturnType<typeof reportedProviderTokenUsage>;
  const stream = await handleChatStream<ChatMessage>({
    mastra,
    agentId: "coding-agent",
    version: "v6",
    params: {
      messages: serverChatInputMessages(sanitizeMessagesForMastra(modelMessages), turnIds, existing?.messages),
      requestContext,
      memory: {
        thread: parsed.data.threadId,
        resource: resourceId,
      },
      maxSteps: toolsSupported ? capability.maxSteps : 1,
      modelSettings: { maxOutputTokens: modelContext.replyReserveTokens },
      toolsets: browserPolicy.exposeBrowserTools && Object.keys(browserRun.tools).length > 0
        ? { browser: browserRun.tools }
        : undefined,
      toolChoice: toolsSupported ? runPolicy.toolChoice : "none",
      activeTools: toolsSupported ? browserPolicy.activeTools : [],
      onFinish: async (event) => {
        streamTokenMetrics = reportedProviderTokenUsage(event.steps);
        const finishMetadata = chatMessageMetadataForStreamPart({
          type: "finish",
          finishReason: event.finishReason,
        }, {
          startedAt: streamStartedAt,
          modelId: selectedProvider.modelId,
          providerKind: selectedProvider.kind,
          executionId: streamExecutionId,
          tokenMetrics: streamTokenMetrics,
        });
        await persistCompletedExecution({
          threadId: parsed.data.threadId,
          resourceId,
          preferredAssistantIds: event.response.dbMessages
            ?.filter((message) => message.role === "assistant")
            .map((message) => message.id) ?? [],
          metadata: finishMetadata,
          turnId,
        });
      },
    },
    defaultOptions: {
      requireToolApproval: ({ toolName }) => requiresAgentApproval(toolName, effectiveAgentAccessMode, userToolPolicy),
    },
    sendReasoning: reasoningSupported,
    messageMetadata: ({ part }) => chatMessageMetadataForStreamPart(part, {
      startedAt: streamStartedAt,
      modelId: selectedProvider.modelId,
      providerKind: selectedProvider.kind,
      executionId: streamExecutionId,
      tokenMetrics: streamTokenMetrics,
    }),
    onError: (error) => {
      const message = error instanceof Error ? error.message : String(error);
      if (message.includes(WEB_PROMPT_CONTEXT_LIMIT)) return WEB_PROMPT_CONTEXT_LIMIT;
      if (/ECONNREFUSED|fetch failed|connect/i.test(message)) {
        return "Fusion could not reach the configured model endpoint. Check the base URL and network access in Provider settings.";
      }
      if (/model.+not found|pull model/i.test(message)) {
        return "Fusion could not find the configured model. Verify the model ID or pull it on your local model server.";
      }
      if (/unauthorized|invalid api key|authentication|401/i.test(message)) {
        return "The model provider rejected the API key. Update it in Provider settings.";
      }
      if (/failed to initialize samplers[\s\S]*failed to parse grammar/i.test(message)) {
        return "The selected local model rejected Fusion's tool schema. Retry once; if it persists, choose another local model or update the model runtime.";
      }
      return "The coding agent stopped unexpectedly. Check the server logs for details.";
    },
  });

  const response = hostedChatResponse(request, {
    stream,
    // A browser can disappear mid-generation. Draining a tee'd branch keeps
    // Mastra's durable memory write alive so the authenticated reconnect route
    // can replay the authoritative completed message with identical metadata.
    consumeSseStream: ({ stream: detachedStream }) => consumeDetachedSseStream(
      detachedStream,
      (envelope) => persistCompletedStreamEnvelope(envelope, threadId, resourceId, turnId),
    ),
  });
  if (browserRun.state !== "ready" || !response.body) return response;
  const reader = response.body.getReader();
  return new Response(new ReadableStream({
    async pull(controller) {
      const next = await reader.read();
      if (next.done) controller.close();
      else controller.enqueue(next.value);
    },
    cancel(reason) {
      browserConnection.abort(reason);
      return reader.cancel(reason);
    },
  }), response);
}

export async function GET(request: Request) {
  const url = new URL(request.url);
  const threadId = url.searchParams.get("threadId");
  const resourceId = await getServerResourceId();
  const agent = mastra.getAgentById("coding-agent");
  const memory = await agent.getMemory();
  const serverOnly = url.searchParams.get("server") === "1";
  if (!memory) return noStoreJson(serverOnly ? { thread: null } : url.searchParams.get("list") === "threads" ? { threads: [] } : []);

  if (url.searchParams.get("list") === "threads") {
    try {
      const [catalog, evidence] = await Promise.all([
        readChatServerCatalog(resourceId),
        readRecordedChatWorkspaces(resourceId).catch(() => new Map<string, string | null>()),
      ]);
      const threads = [];
      for (let page = 0; ; page++) {
        const result = await memory.listThreads({
          filter: { resourceId },
          page,
          perPage: 50,
          orderBy: { field: "updatedAt", direction: "DESC" },
        });
        const projected = await Promise.all(result.threads.map(async (row) => {
          if (row.resourceId !== resourceId || chatSyncDeleted(row.metadata)) return null;
          const thread = await backfillChatServer(memory, resourceId, row, evidence);
          if (!thread) return null;
          const recalled = await memory.recall({ threadId: thread.id, resourceId, perPage: 100 }).catch(() => null);
          if (!recalled) return null;
          const messages = sanitizeMessagesForMastra(toAISdkV5Messages(recalled.messages) as UIMessage[]);
          if (messages.length === 0) return null;
          const presentation = chatThreadPresentation(thread.metadata);
          return {
            id: thread.id,
            title: titleForPersistedThread(messages, thread.title, presentation.renamed),
            updatedAt: thread.updatedAt.getTime(),
            pinned: presentation.pinned,
            archived: presentation.archived,
            ...chatServerPresentation(thread, catalog),
          };
        }));
        threads.push(...projected.filter((thread) => thread !== null));
        if (!result.hasMore) break;
      }
      return noStoreJson({ threads });
    } catch {
      return noStoreJson({ threads: [] });
    }
  }

  if (serverOnly) {
    if (!threadId || threadId.length > 160) return noStoreJson({ thread: null });
    const row = await memory.getThreadById({ threadId });
    if (!row || row.resourceId !== resourceId || chatSyncDeleted(row.metadata)) return noStoreJson({ thread: null });
    try {
      const [catalog, evidence] = await Promise.all([
        readChatServerCatalog(resourceId),
        readThreadServer(row.metadata) ? new Map<string, string | null>() : readRecordedChatWorkspaces(resourceId),
      ]);
      const thread = await backfillChatServer(memory, resourceId, row, evidence);
      return noStoreJson({ thread: thread ? { id: thread.id, ...chatServerPresentation(thread, catalog) } : null });
    } catch {
      return noStoreJson({ error: "Fusion could not verify this chat's server. Try again." }, 503);
    }
  }

  if (!threadId || threadId.length > 160) {
    return NextResponse.json([]);
  }

  try {
    const thread = await memory.getThreadById({ threadId });
    if (thread && (thread.resourceId !== resourceId || chatSyncDeleted(thread.metadata))) return noStoreJson([]);
    const records = await recallChatHistory({
      threadId,
      resourceId,
      perPage: 100,
    });
    const history = presentChatHistory(records);
    try {
      const suspended = await agent.listSuspendedRuns({
        threadId,
        resourceId,
        perPage: 100,
        page: 0,
      });
      return NextResponse.json(mergeSuspendedApprovals(history, suspended.runs));
    } catch {
      // Conversation recall remains available if snapshot discovery is
      // temporarily degraded; no stored action is executed implicitly.
      return NextResponse.json(history);
    }
  } catch {
    return NextResponse.json([]);
  }
}

export async function PATCH(request: Request) {
  let body: unknown;
  try {
    body = await readBoundedJson(request, 10_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? noStoreJson({ error: "Invalid request." }, 400);
  }

  const parsed = updateThreadSchema.safeParse(body);
  if (!parsed.success) {
    return noStoreJson({ error: "A valid chat setting is required." }, 400);
  }

  if (parsed.data.undoRevision) {
    if (!chatSyncEnabled() || !workosConfigured()) return noStoreJson({ error: "Chat undo is unavailable." }, 404);
    if (!await serverWorkspaceAccessAllowed()) return noStoreJson({ error: "Chat undo is not permitted." }, 403);
  }

  const resourceId = await getServerResourceId();
  const agent = mastra.getAgentById("coding-agent");
  const memory = await agent.getMemory();
  if (!memory) return noStoreJson({ error: "Chat memory is unavailable." }, 503);

  try {
    const catalog = await readChatServerCatalog(resourceId);
    const updated = parsed.data.undoRevision
      ? await withChatThreadWrite(parsed.data.threadId, async () => {
        await undoSyncedChat(resourceId, parsed.data.threadId, parsed.data.undoRevision!);
        const restored = await memory.getThreadById({ threadId: parsed.data.threadId });
        if (!restored) throw new ChatSyncError(404, "chat_unavailable", "Chat is unavailable.");
        return restored;
      })
      : parsed.data.moveToServerId
      ? await moveChatServer(memory, resourceId, parsed.data.threadId, parsed.data.moveToServerId, catalog)
      : await withChatThreadWrite(parsed.data.threadId, () => patchSyncedChatPresentation(resourceId, parsed.data.threadId, {
        ...(parsed.data.title === undefined ? {} : { title: shortThreadTitle(parsed.data.title) }),
        ...(parsed.data.pinned === undefined ? {} : { pinned: parsed.data.pinned }),
        ...(parsed.data.archived === undefined ? {} : { archived: parsed.data.archived }),
      }));
    const presentation = chatThreadPresentation(updated.metadata);
    return noStoreJson({
      thread: {
        id: updated.id,
        title: updated.title ?? "Fusion session",
        updatedAt: updated.updatedAt.getTime(),
        pinned: presentation.pinned,
        archived: presentation.archived,
        ...chatServerPresentation(updated, catalog),
      },
    });
  } catch (error) {
    if (error instanceof ChatServerError) return chatServerErrorResponse(error);
    if (error instanceof ChatSyncError) return noStoreJson({ error: "Fusion could not save this chat setting. Refresh and try again.", code: error.code }, error.status);
    return noStoreJson({ error: "Fusion could not save this chat setting. Try again." }, 500);
  }
}

export async function DELETE(request: Request) {
  let body: unknown;
  try {
    body = await readBoundedJson(request, 10_000);
  } catch (error) {
    return safetyErrorResponse(error) ?? NextResponse.json({ error: "Invalid request." }, { status: 400 });
  }

  const parsed = deleteThreadSchema.safeParse(body);
  if (!parsed.success) {
    return NextResponse.json({ error: "A valid thread ID is required." }, { status: 400 });
  }

  const resourceId = await getServerResourceId();
  const agent = mastra.getAgentById("coding-agent");
  const memory = await agent.getMemory();
  if (!memory) {
    return NextResponse.json({ error: "Chat memory is unavailable." }, { status: 503 });
  }

  try {
    return await withChatThreadWrite(parsed.data.threadId, async () => {
      const thread = await memory.getThreadById({ threadId: parsed.data.threadId });
      if (!thread) return new NextResponse(null, { status: 204 });
      if (!threadCanBeDeletedByResource(thread, resourceId)) return noStoreJson({ error: "Chat not found." }, 404);
      const canUndo = chatSyncEnabled() && workosConfigured() && await serverWorkspaceAccessAllowed();
      const deleted = await deleteSyncedChat(resourceId, parsed.data.threadId);
      if (canUndo && deleted?.revision) return noStoreJson({ undo: { threadId: parsed.data.threadId, revision: deleted.revision } });
      return new NextResponse(null, { status: 204 });
    });
  } catch {
    return NextResponse.json(
      { error: "Fusion could not delete this chat. Try again." },
      { status: 500 },
    );
  }
}
