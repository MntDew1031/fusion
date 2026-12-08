import assert from "node:assert/strict";
import { mkdtemp, readFile, readdir, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import type { UIMessage } from "ai";

const root = await mkdtemp(path.join(os.tmpdir(), "fusion-conversation-share-test-"));
process.env.FUSION_CHAT_SHARE_DATA_ROOT = root;
process.env.FUSION_CONNECTION_SECRET = "fusion-conversation-share-test-secret-long-enough-2026";

const {
  buildPortableConversation,
  conversationAsMarkdown,
  redactPortableCitationReferences,
  PORTABLE_CONVERSATION_SCHEMA,
} = await import("../src/lib/conversation-portability");
const {
  parsePortableConversationArchive,
  portableConversationMessages,
  previewConversationImport,
} = await import("../src/lib/conversation-import");
const {
  ConversationShareError,
  createConversationShare,
  listConversationShares,
  readSharedConversation,
  refreshConversationShare,
  revokeConversationShare,
} = await import("../src/lib/conversation-shares");

async function filesUnder(directory: string): Promise<string[]> {
  const entries = await readdir(directory, { withFileTypes: true });
  return (await Promise.all(entries.map(async (entry) => {
    const target = path.join(directory, entry.name);
    return entry.isDirectory() ? filesUnder(target) : [target];
  }))).flat();
}

const messages = [
  {
    id: "user-1",
    role: "user",
    parts: [
      { type: "text", text: "Inspect the deployment, but keep credentials private." },
      { type: "file", mediaType: "text/plain", filename: "notes.txt", url: "data:text/plain;base64,c2VjcmV0" },
    ],
  },
  {
    id: "assistant-1",
    role: "assistant",
    metadata: {
      createdAt: "2026-08-15T10:00:02.000Z",
      completedAt: "2026-08-15T10:00:03.500Z",
      modelId: "fusion-coder",
      providerKind: "litellm",
      status: "complete",
      finishReason: "stop",
      executionId: "execution-portable-1",
      recoveredApprovalCount: 1,
      tokenMetrics: { inputTokens: 20, outputTokens: 8, totalTokens: 28 },
      providerPayload: { apiKey: "NEVER_EXPORT_PROVIDER_PAYLOAD" },
    },
    parts: [
      { type: "text", text: "The deployment is healthy." },
      {
        type: "tool-workspace_read_file",
        toolCallId: "tool-call-1",
        state: "output-available",
        input: { path: ".env" },
        output: { value: "NEVER_EXPORT_THIS_TOOL_SECRET" },
      },
    ],
  },
] as unknown as UIMessage[];

try {
  const conversation = buildPortableConversation({
    threadId: "thread-owned-by-alpha",
    title: "Deployment review",
    sourceUpdatedAt: new Date("2026-08-15T10:00:00.000Z"),
    exportedAt: new Date("2026-08-15T10:01:00.000Z"),
    messages,
  });
  assert.equal(conversation.schema, PORTABLE_CONVERSATION_SCHEMA);
  assert.equal(conversation.messages[0].attachments[0].name, "notes.txt");
  assert.equal(conversation.messages[0].attachments[0].kind, "file");
  assert.equal(conversation.messages[1].omittedToolActivity, 1);
  assert.deepEqual(conversation.messages[1].metadata, {
    createdAt: "2026-08-15T10:00:02.000Z",
    completedAt: "2026-08-15T10:00:03.500Z",
    modelId: "fusion-coder",
    providerKind: "litellm",
    status: "complete",
    finishReason: "stop",
    executionId: "execution-portable-1",
    recoveredApprovalCount: 1,
    tokenMetrics: { inputTokens: 20, outputTokens: 8, totalTokens: 28 },
  });
  const portableJson = JSON.stringify(conversation);
  const markdown = conversationAsMarkdown(conversation);
  assert.equal(portableJson.includes("NEVER_EXPORT_THIS_TOOL_SECRET"), false, "tool payloads must not enter portable JSON");
  assert.equal(portableJson.includes("data:text/plain"), false, "attachment content URLs must not enter portable JSON");
  assert.equal(portableJson.includes("NEVER_EXPORT_PROVIDER_PAYLOAD"), false, "provider payloads must not enter portable JSON");
  assert.equal(markdown.includes("NEVER_EXPORT_THIS_TOOL_SECRET"), false, "tool payloads must not enter Markdown");
  assert.match(markdown, /Tool activity omitted/);

  const importPreview = previewConversationImport(JSON.parse(portableJson));
  assert.equal(importPreview.messageCount, 2);
  assert.equal(importPreview.attachmentReferences, 1);
  assert.equal(importPreview.omittedToolOperations, 1);
  assert.equal(importPreview.fingerprint.length, 64);
  let importedId = 0;
  const importedMessages = portableConversationMessages({
    conversation: parsePortableConversationArchive(JSON.parse(portableJson)),
    destinationThreadId: "fresh-destination-alpha",
    resourceId: "workos-conversation-owner-alpha",
    createId: () => `imported-${++importedId}`,
  });
  assert.equal(importedMessages.length, 2);
  assert.equal(importedMessages.every((message) => message.threadId === "fresh-destination-alpha"), true);
  assert.equal(importedMessages.every((message) => message.resourceId === "workos-conversation-owner-alpha"), true);
  assert.equal(JSON.stringify(importedMessages).includes("thread-owned-by-alpha"), false, "source ownership and thread IDs must not enter the imported messages");
  assert.equal(JSON.stringify(importedMessages).includes("data:text/plain"), false, "attachment bytes must not enter an imported chat");
  assert.deepEqual(importedMessages[1]?.content.metadata, conversation.messages[1].metadata, "safe presentation metadata must survive export and import");
  assert.match(JSON.stringify(importedMessages), /tool operation was intentionally omitted/);
  assert.throws(() => parsePortableConversationArchive({ ...conversation, version: 2 }), /fusion\.conversation v1/);

  const opaqueCitation = "cite_abcdefghijklmnopqrstuv/file_abcdefghijk";
  assert.equal(
    redactPortableCitationReferences(`Read [File: ${opaqueCitation}|src/app.tsx#L1-L3].`),
    "Read [File: src/app.tsx#L1-L3].",
    "portable conversations must not expose opaque citation references",
  );

  const owner = "workos-conversation-owner-alpha";
  const otherOwner = "workos-conversation-owner-beta";
  const share = await createConversationShare(owner, conversation, "week");
  assert.equal((await listConversationShares(owner)).length, 1);
  assert.equal((await listConversationShares(otherOwner)).length, 0, "share catalogs must be identity isolated");
  assert.equal((await readSharedConversation(share.viewerPath.split("/").at(-1)!)).conversation.title, "Deployment review");

  await assert.rejects(
    () => createConversationShare(owner, conversation, "day"),
    (error) => error instanceof ConversationShareError && error.status === 409,
  );
  await assert.rejects(
    () => revokeConversationShare(otherOwner, share.id),
    (error) => error instanceof ConversationShareError && error.status === 404,
  );

  const refreshedConversation = buildPortableConversation({
    threadId: conversation.threadId,
    title: "Deployment review updated",
    sourceUpdatedAt: new Date("2026-08-15T10:02:00.000Z"),
    exportedAt: new Date("2026-08-15T10:03:00.000Z"),
    messages,
  });
  const refreshed = await refreshConversationShare(owner, share.id, refreshedConversation, "month");
  assert.equal(refreshed.viewerPath, share.viewerPath, "refresh must preserve the capability URL");
  assert.equal((await readSharedConversation(share.viewerPath.split("/").at(-1)!)).title, "Deployment review updated");

  const encryptedFiles = await filesUnder(root);
  assert.equal(encryptedFiles.length, 2);
  const encryptedContents = (await Promise.all(encryptedFiles.map((file) => readFile(file, "utf8")))).join("\n");
  assert.equal(encryptedContents.includes("Deployment review"), false, "share metadata must be encrypted at rest");
  assert.equal(encryptedContents.includes("Inspect the deployment"), false, "conversation text must be encrypted at rest");
  assert.equal(encryptedContents.includes(share.viewerPath.split("/").at(-1)!), false, "raw capability tokens must be encrypted at rest");

  const token = share.viewerPath.split("/").at(-1)!;
  const tamperedToken = `${token.slice(0, -1)}${token.endsWith("A") ? "B" : "A"}`;
  await assert.rejects(
    () => readSharedConversation(tamperedToken),
    (error) => error instanceof ConversationShareError && error.status === 404,
  );

  await revokeConversationShare(owner, share.id);
  assert.equal((await listConversationShares(owner)).length, 0);
  await assert.rejects(
    () => readSharedConversation(token),
    (error) => error instanceof ConversationShareError && error.status === 404,
  );
  console.log("Fusion conversation portability and private-sharing regression passed.");
} finally {
  await rm(root, { recursive: true, force: true });
}
