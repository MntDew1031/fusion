import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { createClient } from "@libsql/client";
import { Mastra } from "@mastra/core/mastra";
import { LibSQLStore } from "@mastra/libsql";
import { PinoLogger } from "@mastra/loggers";
import { codingAgent } from "./agents/coding-agent";
import { nativeLocalChatAgent } from "./agents/native-local-chat-agent";
import { nativeContextSummaryAgent } from "./agents/native-context-summary-agent";
import { nativeFileProposalTool, nativeCreateFileProposalTool } from "./tools/native-file-proposal-tool";
import { nativeWorkspaceTools } from "./tools/native-workspace-tools";
import { nativeBrowserTools } from "./tools/native-browser-tools";
import {
  applyCodeChangeTool,
  readEditorTool,
  runTerminalCommandTool,
} from "./tools/editor-tools";
import { multiFileImplementationTool, verifyWorkspaceTool } from "./tools/workflow-tools";
import { multiFileWorkflow } from "./workflows/multi-file-workflow";
import { verificationWorkflow } from "./workflows/verification-workflow";
import { userRunbookWorkflow } from "./workflows/user-runbook-workflow";
import { codeApplyReceiptWorkflow } from "./workflows/code-apply-receipt-workflow";
import { fusionWorkspace } from "./workspace";
import { getRepositoryContextTool } from "./tools/context-tools";
import { fusionAgentScorers } from "./scorers/agent-evals";
import { inspectMemoryVaultTool, writeMemoryVaultTool } from "./tools/memory-tools";

const localDatabaseUrl = pathToFileURL(
  path.join(process.cwd(), "mastra.db"),
).href;
const storageUrl = process.env.MASTRA_DB_URL
  ?? (process.env.NEXT_PHASE === "phase-production-build" ? ":memory:" : localDatabaseUrl);
const storageConfig = { url: storageUrl, authToken: process.env.MASTRA_DB_AUTH_TOKEN };
const memoryClient = /^(?:file:)?:memory:(?:\?|$)/.test(storageUrl) ? createClient(storageConfig) : undefined;

export function localChatSyncStorageURL() {
  const path = /^file:(?:\/\/(?:localhost)?)?(\/[^?#]*)$/i.exec(storageUrl)?.[1];
  if (!path) return undefined;
  try {
    const url = new URL(storageUrl);
    // libSQL decodes the original path without the URL class's dot-segment normalization.
    if (fileURLToPath(url) === decodeURIComponent(path)) return url;
  } catch { return undefined; }
}

export async function withStorageReadClient<T>(read: (client: ReturnType<typeof createClient>) => Promise<T>) {
  if (memoryClient) return read(memoryClient);
  const client = createClient({ ...storageConfig, timeout: 5_000 });
  try {
    return await read(client);
  } finally {
    client.close();
  }
}

export const mastra = new Mastra({
  agents: { codingAgent, nativeLocalChatAgent, nativeContextSummaryAgent },
  tools: {
    ...nativeWorkspaceTools,
    ...nativeBrowserTools,
    nativeFileProposalTool,
    nativeCreateFileProposalTool,
    getRepositoryContextTool,
    readEditorTool,
    applyCodeChangeTool,
    runTerminalCommandTool,
    multiFileImplementationTool,
    verifyWorkspaceTool,
    inspectMemoryVaultTool,
    writeMemoryVaultTool,
  },
  workflows: { multiFileWorkflow, verificationWorkflow, userRunbookWorkflow, codeApplyReceiptWorkflow },
  scorers: fusionAgentScorers,
  workspace: fusionWorkspace,
  storage: new LibSQLStore({
    id: "fusion-storage",
    // Next.js evaluates route modules in parallel while collecting build data.
    // Each worker gets an isolated ephemeral store unless an operator supplied
    // an explicit database URL; runtime processes keep the durable local URL.
    ...(memoryClient ? { client: memoryClient } : storageConfig),
  }),
  logger: new PinoLogger({
    name: "Fusion",
    level: process.env.NODE_ENV === "production" ? "info" : "debug",
  }),
});
