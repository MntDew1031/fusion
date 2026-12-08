import assert from "node:assert/strict";
import type { UIMessage } from "ai";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { projectExecutionTimeline } from "../src/lib/chat-execution-timeline.ts";

const message: UIMessage = {
  id: "assistant-1",
  role: "assistant",
  parts: [
    { type: "step-start" },
    { type: "reasoning", text: "Inspecting", state: "done" },
    { type: "tool-readFile", toolCallId: "tool-1", state: "output-available", input: { path: "src/app.tsx" }, output: "source" },
    { type: "step-start" },
    { type: "tool-verifyWorkspace", toolCallId: "tool-2", state: "input-available", input: { command: "npm test" } },
    { type: "step-start" },
    { type: "text", text: "The checks pass.", state: "streaming" },
  ],
};

const timeline = projectExecutionTimeline(message, true);
assert.equal(timeline.shouldRender, true);
assert.equal(timeline.steps.length, 3);
assert.equal(timeline.toolCount, 2);
assert.equal(timeline.phase, "running");
assert.equal(timeline.steps[0]?.entries[1]?.label, "Read file");
assert.equal(timeline.steps[0]?.entries[1]?.receipt?.result, "succeeded");
assert.equal(timeline.steps[0]?.entries[1]?.receipt?.retry, "not-needed");
assert.match(timeline.steps[0]?.entries[1]?.receipt?.id ?? "", /^run-[0-9a-f]{16}$/);
assert.equal(timeline.steps[1]?.entries[0]?.detail, "command: npm test");
assert.equal(timeline.steps[2]?.entries[0]?.label, "Response");
assert.deepEqual(
  timeline.events.map((event) => event.kind),
  ["step-start", "reasoning", "tool-output", "step-start", "tool-input", "step-start", "response"],
  "one ordered event contract must preserve step, reasoning, tool, and response order while streaming",
);
assert.equal(timeline.events.find((event) => event.kind === "tool-output")?.toolCallId, "tool-1");

const textualToolRequest: UIMessage = {
  id: "assistant-2",
  role: "assistant",
  parts: [{ type: "text", text: '<tool_call>{"name":"deleteEverything"}</tool_call>', state: "done" }],
};
const safeProjection = projectExecutionTimeline(textualToolRequest, false);
assert.equal(safeProjection.toolCount, 0);
assert.equal(safeProjection.shouldRender, false);

const failed: UIMessage = {
  id: "assistant-3",
  role: "assistant",
  parts: [
    { type: "step-start" },
    { type: "tool-terminal", toolCallId: "tool-3", state: "output-error", input: { command: "false" }, errorText: "exit 1" },
    { type: "step-start" },
    { type: "tool-readFile", toolCallId: "tool-4", state: "output-available", input: { path: "README.md" }, output: "ok" },
  ],
};
assert.equal(projectExecutionTimeline(failed).phase, "failed");
assert.equal(projectExecutionTimeline(failed).events.some((event) => event.kind === "final"), false, "a failed run must not masquerade as finalized");
assert.equal(projectExecutionTimeline(failed).steps[0]?.entries[0]?.receipt?.retry, "retry-available");

const approval: UIMessage = {
  id: "assistant-approval",
  role: "assistant",
  parts: [
    { type: "step-start" },
    { type: "tool-applyCode", toolCallId: "tool-approval", state: "approval-requested", input: { path: "src/app.tsx" }, approval: { id: "approval-1" } },
  ],
};
assert.equal(projectExecutionTimeline(approval).events[1]?.kind, "approval-requested");
assert.equal(projectExecutionTimeline(approval).phase, "approval");

const denied: UIMessage = {
  id: "assistant-denied",
  role: "assistant",
  parts: [
    { type: "step-start" },
    { type: "tool-terminal", toolCallId: "tool-denied", state: "output-denied", input: { command: "git push" }, approval: { id: "approval-2", approved: false } },
  ],
};
assert.equal(projectExecutionTimeline(denied).events[1]?.kind, "tool-denied");
assert.equal(projectExecutionTimeline(denied).phase, "denied");
assert.equal(projectExecutionTimeline(denied).steps[0]?.entries[0]?.receipt?.retry, "fresh-approval-required");

const replayedLifecycle: UIMessage = {
  id: "assistant-replayed",
  role: "assistant",
  parts: [
    { type: "step-start" },
    { type: "tool-terminal", toolCallId: "tool-replayed", state: "input-available", input: { command: "npm test" } },
    { type: "tool-terminal", toolCallId: "tool-replayed", state: "output-error", input: { command: "npm test" }, errorText: "exit 1" },
  ],
};
const replayedProjection = projectExecutionTimeline(replayedLifecycle);
assert.equal(replayedProjection.toolCount, 1, "transport replay must retain one authoritative lifecycle entry");
assert.equal(replayedProjection.steps[0]?.entries[0]?.receipt?.result, "failed");
assert.equal(replayedProjection.events.filter((event) => event.toolCallId === "tool-replayed").length, 1);

const interrupted: UIMessage = {
  id: "assistant-interrupted",
  role: "assistant",
  parts: [{ type: "text", text: "Partial response", state: "streaming" }],
};
for (const [runtime, kind, phase] of [
  [{ reconnecting: true }, "reconnect", "reconnecting"],
  [{ stopped: true }, "stopped", "stopped"],
  [{ timedOut: true }, "timeout", "timeout"],
  [{ error: "Provider disconnected" }, "error", "failed"],
] as const) {
  const projection = projectExecutionTimeline(interrupted, runtime);
  assert.equal(projection.events.at(-1)?.kind, kind);
  assert.equal(projection.phase, phase);
}

const finalized = projectExecutionTimeline({
  id: "assistant-final",
  role: "assistant",
  parts: [{ type: "text", text: "Done", state: "done" }],
});
assert.equal(finalized.events.at(-1)?.kind, "final");
assert.equal(finalized.phase, "complete");

console.log("Fusion execution timeline regression passed.");
