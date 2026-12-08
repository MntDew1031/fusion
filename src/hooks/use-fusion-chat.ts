"use client";

import { DefaultChatTransport, type UIMessage } from "ai";
import { useMemo } from "react";
import { compactHistoricalAttachments } from "@/components/workspace/ide-workspace-utils";
import type { AgentAccessMode } from "@/lib/agent-access";
import { instrumentChatResponse } from "@/lib/chat-render-metrics";
import type { ChatMessage } from "@/lib/chat-ui-types";
import type { EditorRequestContext, EditorSnapshot } from "@/lib/editor-types";
import type {
  ProviderConfig,
  ProviderPreference,
  SubscriptionRuntime,
} from "@/lib/provider-config";
import type { WorkspacePreference } from "@/lib/workspace-config";

export type FusionAgentMode = NonNullable<EditorRequestContext["interaction-mode"]>;

export type FusionChatEditorState = EditorSnapshot & {
  /** Secondary panes can associate the same editor snapshot with another chat. */
  readonly threadId?: string;
};

export interface FusionChatRequestBody {
  readonly messages: UIMessage[];
  readonly editorState: FusionChatEditorState;
  readonly threadId: string;
  readonly resourceId: string;
  readonly providerConfig?: ProviderConfig;
  readonly serverModelId?: string;
  readonly subscriptionRuntime?: SubscriptionRuntime;
  readonly subscriptionModelId: string;
  readonly subscriptionReasoningEffort: ProviderPreference["reasoningEffort"];
  readonly workspaceMode?: WorkspacePreference["mode"];
  readonly workspaceConnectionId?: string;
  readonly workspaceRoot?: string;
  readonly serverId?: string;
  readonly confirmServerAssignment?: boolean;
  readonly agentMode: FusionAgentMode;
  readonly agentAccessMode: AgentAccessMode;
}

export interface FusionChatTransportOptions {
  readonly threadId: string;
  readonly resourceId: string;
  readonly providerPreference: ProviderPreference;
  readonly providerConfig?: ProviderConfig;
  readonly subscriptionRuntime?: SubscriptionRuntime;
  readonly workspacePreference: WorkspacePreference;
  readonly agentMode: FusionAgentMode;
  readonly agentAccessMode: AgentAccessMode;
  readonly getEditorState: () => FusionChatEditorState;
  readonly getServerRequest?: (threadId: string) => Pick<FusionChatRequestBody, "serverId" | "confirmServerAssignment">;
  readonly serverPickerEnabled?: boolean;
  /** Injectable only for deterministic tests; production uses the browser fetch. */
  readonly fetcher?: typeof globalThis.fetch;
}

const SUBSCRIPTION_HISTORY_WINDOW = 20;

export function fusionChatEndpoint(subscriptionRuntime?: SubscriptionRuntime) {
  return subscriptionRuntime ? "/api/subscriptions/chat" : "/api/chat";
}

export function buildFusionChatRequestBody(
  messages: UIMessage[],
  options: FusionChatTransportOptions,
): FusionChatRequestBody {
  const selectedMessages = options.subscriptionRuntime
    ? messages.slice(-SUBSCRIPTION_HISTORY_WINDOW)
    : messages.slice(-1);

  return {
    messages: options.subscriptionRuntime
      ? compactHistoricalAttachments(selectedMessages)
      : selectedMessages,
    editorState: options.getEditorState(),
    threadId: options.threadId,
    resourceId: options.resourceId,
    providerConfig: options.providerConfig,
    serverModelId: options.providerPreference.mode === "server"
      ? options.providerPreference.modelId || undefined
      : undefined,
    subscriptionRuntime: options.subscriptionRuntime,
    subscriptionModelId: options.providerPreference.modelId,
    subscriptionReasoningEffort: options.providerPreference.reasoningEffort,
    ...(!options.serverPickerEnabled && {
      workspaceMode: options.workspacePreference.mode,
      workspaceConnectionId: options.workspacePreference.connectionId ?? "mounted",
      workspaceRoot: options.workspacePreference.workspaceRoot ?? ".",
    }),
    ...options.getServerRequest?.(options.threadId),
    agentMode: options.agentMode,
    agentAccessMode: options.agentAccessMode,
  };
}

export function createFusionChatTransport(
  options: FusionChatTransportOptions,
): DefaultChatTransport<ChatMessage> {
  return new DefaultChatTransport<ChatMessage>({
    api: fusionChatEndpoint(options.subscriptionRuntime),
    fetch: async (request, init) => {
      const response = await (options.fetcher ?? globalThis.fetch)(request, init);
      return instrumentChatResponse(response, options.threadId);
    },
    prepareSendMessagesRequest: ({ messages }) => ({
      body: buildFusionChatRequestBody(messages, options),
    }),
    prepareReconnectToStreamRequest: ({ body }) => {
      const query = new URLSearchParams({ threadId: options.threadId });
      for (const name of ["lastAssistantMessageId", "lastUserMessageId", "executionId"] as const) {
        const value = body?.[name];
        if (typeof value === "string" && value.trim()) query.set(name, value);
      }
      return { api: `/api/chat/stream?${query.toString()}` };
    },
  });
}

/**
 * Keeps the AI SDK transport outside visual chat surfaces. A transport changes
 * only when a request-affecting setting changes; editor contents are read from
 * the supplied snapshot getter at send time.
 */
export function useFusionChatTransport(
  options: FusionChatTransportOptions,
): DefaultChatTransport<ChatMessage> {
  const {
    agentAccessMode,
    agentMode,
    fetcher,
    getEditorState,
    getServerRequest,
    providerConfig,
    providerPreference,
    resourceId,
    serverPickerEnabled,
    subscriptionRuntime,
    threadId,
    workspacePreference,
  } = options;

  return useMemo(
    () => createFusionChatTransport({
      agentAccessMode,
      agentMode,
      fetcher,
      getEditorState,
      getServerRequest,
      providerConfig,
      providerPreference,
      resourceId,
      serverPickerEnabled,
      subscriptionRuntime,
      threadId,
      workspacePreference,
    }),
    [
      agentAccessMode,
      agentMode,
      fetcher,
      getEditorState,
      getServerRequest,
      providerConfig,
      providerPreference,
      resourceId,
      serverPickerEnabled,
      subscriptionRuntime,
      threadId,
      workspacePreference,
    ],
  );
}
