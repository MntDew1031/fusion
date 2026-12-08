import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { DEFAULT_TRANSCRIPT_REVEAL_STEP, DEFAULT_TRANSCRIPT_WINDOW_SIZE, messageHasActiveApproval, projectChatTranscriptWindow } from "../src/lib/chat-transcript-window.ts";
import type { ChatMessage } from "../src/lib/chat-ui-types.ts";

function textMessage(index: number): ChatMessage {
  return {
    id: `message-${index}`,
    role: index % 2 === 0 ? "user" : "assistant",
    parts: [{ type: "text", text: `Turn ${index}` }],
  };
}

function approvalMessage(index: number, state: "approval-requested" | "approval-responded" = "approval-requested"): ChatMessage {
  return {
    id: `message-${index}`,
    role: "assistant",
    parts: [{
      type: "tool-applyCodeChange",
      toolCallId: `tool-${index}`,
      state,
      input: { path: "src/app.tsx" },
      ...(state === "approval-requested"
        ? { approval: { id: `approval-${index}` } }
        : { approval: { id: `approval-${index}`, approved: true } }),
    }],
  } as ChatMessage;
}

const shortThread = Array.from({ length: 12 }, (_, index) => textMessage(index));
const shortWindow = projectChatTranscriptWindow(shortThread);
assert.equal(shortWindow.hiddenMessageCount, 0);
assert.equal(shortWindow.visibleMessages.length, 12);
assert.equal(shortWindow.isFullyRevealed, true);

const longThread = Array.from({ length: 100 }, (_, index) => textMessage(index));
const tailWindow = projectChatTranscriptWindow(longThread);
assert.equal(DEFAULT_TRANSCRIPT_WINDOW_SIZE, 60);
assert.equal(DEFAULT_TRANSCRIPT_REVEAL_STEP, 60);
assert.equal(tailWindow.hiddenMessageCount, 40);
assert.deepEqual(tailWindow.visibleMessages.map(({ id }) => id), longThread.slice(40).map(({ id }) => id));
assert.equal(tailWindow.approvalSafetyExpansionCount, 0);

const expandedWindow = projectChatTranscriptWindow(longThread, 80);
assert.equal(expandedWindow.hiddenMessageCount, 20);
assert.equal(expandedWindow.visibleMessages[0]?.id, "message-20");
const fullyRevealedWindow = projectChatTranscriptWindow(longThread, Number.POSITIVE_INFINITY);
assert.equal(fullyRevealedWindow.hiddenMessageCount, 0);
assert.equal(fullyRevealedWindow.visibleMessages.length, 100);

const approvalThread = Array.from({ length: 120 }, (_, index) => (
  index === 10 ? approvalMessage(index) : textMessage(index)
));
const approvalWindow = projectChatTranscriptWindow(approvalThread);
assert.equal(messageHasActiveApproval(approvalThread[10]), true);
assert.equal(approvalWindow.activeApprovalCount, 1);
assert.equal(approvalWindow.hiddenMessageCount, 10, "the unresolved approval must remain mounted");
assert.equal(approvalWindow.visibleMessages[0]?.id, "message-10");
assert.equal(approvalWindow.approvalSafetyExpansionCount, 50);
assert.deepEqual(
  approvalWindow.visibleMessages.map(({ id }) => id),
  approvalThread.slice(10).map(({ id }) => id),
  "approval safety expansion must preserve chronological and keyboard order without duplicates",
);

const resolvedApprovalThread = approvalThread.with(10, approvalMessage(10, "approval-responded"));
const resolvedWindow = projectChatTranscriptWindow(resolvedApprovalThread);
assert.equal(messageHasActiveApproval(resolvedApprovalThread[10]), false);
assert.equal(resolvedWindow.hiddenMessageCount, 60, "resolved approvals return to the bounded tail");
assert.equal(resolvedWindow.approvalSafetyExpansionCount, 0);

const controlsSource = readFileSync(new URL("../src/components/chat/chat-history-window-controls.tsx", import.meta.url), "utf8");
const hookSource = readFileSync(new URL("../src/hooks/use-chat-transcript-window.ts", import.meta.url), "utf8");
const workspaceSource = readFileSync(new URL("../src/components/ide-workspace.tsx", import.meta.url), "utf8");
const chatRuntimeSource = readFileSync(new URL("../src/hooks/use-workspace-chat-runtime.ts", import.meta.url), "utf8");
assert.match(controlsSource, /Show all/);
assert.match(controlsSource, /include the full conversation in page search/);
assert.match(controlsSource, /Pending approvals remain visible/);
assert.match(hookSource, /const windowKey = `\$\{threadId\}\\u0000\$\{windowSize\}`/);
assert.match(hookSource, /windowState\.key === windowKey/, "switching threads must reset the expanded history window without a cascading effect");
assert.match(chatRuntimeSource, /useChatTranscriptWindow\(chat\.messages, primaryThreadId\)/);
assert.doesNotMatch(workspaceSource, /useChatTranscriptWindow\(/, "transcript lifecycle ownership must not return to the workspace coordinator");
assert.doesNotMatch(workspaceSource, /messages\.slice\(hiddenMessageCount\)/, "window policy must stay outside the workspace coordinator");

console.log("Fusion transcript window, approval visibility, and page-search access regression passed.");
