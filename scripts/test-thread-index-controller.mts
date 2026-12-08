import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { projectThreadIndex } from "../src/hooks/use-thread-index-controller.ts";

const threads = [
  { id: "recent", title: "Recent build", updatedAt: 40, pinned: false, archived: false },
  { id: "pinned-old", title: "Pinned design", updatedAt: 10, pinned: true, archived: false },
  { id: "pinned-new", title: "Pinned debug", updatedAt: 30, pinned: true, archived: false },
  { id: "archived", title: "Archived review", updatedAt: 50, pinned: false, archived: true },
];

const recent = projectThreadIndex(threads, false, "");
assert.equal(recent.archivedThreadCount, 1);
assert.deepEqual(recent.visibleThreads.map((thread) => thread.id), ["pinned-new", "pinned-old", "recent"], "pinned chats sort first, then by recency");
assert.deepEqual(projectThreadIndex(threads, false, "DEBUG").visibleThreads.map((thread) => thread.id), ["pinned-new"], "search is case-insensitive and scoped to the selected archive view");
assert.deepEqual(projectThreadIndex(threads, true, "").visibleThreads.map((thread) => thread.id), ["archived"]);
assert.deepEqual(threads.map((thread) => thread.id), ["recent", "pinned-old", "pinned-new", "archived"], "projection must not mutate durable index order");

const controllerSource = readFileSync(new URL("../src/hooks/use-thread-index-controller.ts", import.meta.url), "utf8");
const conversationActionsSource = readFileSync(new URL("../src/hooks/use-workspace-conversation-actions.ts", import.meta.url), "utf8");
const workspaceSource = readFileSync(new URL("../src/components/ide-workspace.tsx", import.meta.url), "utf8");
const actionRuntimeSource = readFileSync(new URL("../src/hooks/use-workspace-action-runtime.ts", import.meta.url), "utf8");
assert.match(controllerSource, /const toggleThreadPin = useCallback/);
assert.match(controllerSource, /const renameThread = useCallback/);
assert.match(controllerSource, /const setThreadArchived = useCallback/);
assert.match(controllerSource, /const deleteThread = useCallback/);
assert.match(controllerSource, /method: "DELETE"/);
assert.match(workspaceSource, /useWorkspaceActionRuntime\(coreRuntime\)/);
assert.match(actionRuntimeSource, /toggleThreadPin: toggleThreadPinInIndex/);
assert.match(actionRuntimeSource, /useWorkspaceConversationActions\(\{/);
assert.doesNotMatch(workspaceSource, /const newTask = useStableEvent/);
assert.match(conversationActionsSource, /const newTask = useStableEvent/);
assert.match(conversationActionsSource, /window\.localStorage\.setItem\(ownedStorageKey\("fusion-thread-id"\)/);
assert.match(conversationActionsSource, /updateClientThreadId\(thread\.id\)/);
assert.match(conversationActionsSource, /await deleteThread\(session\.id\)/);
assert.match(conversationActionsSource, /navigator\.clipboard\.writeText\(text\)/);
assert.doesNotMatch(workspaceSource, /body: JSON\.stringify\(\{ threadId: session\.id \}\)/, "durable chat deletion belongs to the thread-index controller");

console.log("Fusion thread index filtering, archive scope, stable ordering, and mutation ownership regression passed.");
