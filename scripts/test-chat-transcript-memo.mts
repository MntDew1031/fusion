import assert from "node:assert/strict";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { chatTranscriptRowSnapshotEqual } from "../src/lib/chat-transcript-memo.ts";

const stableMessage = { id: "completed-assistant" };
const stableWorkspace = { id: "workspace" };
const baseline = {
  message: stableMessage,
  messageIndex: 3,
  streaming: false,
  showStreamCursor: true,
  renderDependencies: ["ready", stableWorkspace],
};

assert.equal(chatTranscriptRowSnapshotEqual(baseline, {
  ...baseline,
  renderDependencies: ["ready", stableWorkspace],
}), true, "equal immutable messages and dependencies should skip a completed-row redraw");

assert.equal(chatTranscriptRowSnapshotEqual(baseline, {
  ...baseline,
  message: { id: "completed-assistant" },
}), false, "a replaced message must render new streamed or approval state");

assert.equal(chatTranscriptRowSnapshotEqual(baseline, {
  ...baseline,
  streaming: true,
}), false, "the active streaming row must remain live");

assert.equal(chatTranscriptRowSnapshotEqual(baseline, {
  ...baseline,
  executionRuntime: { stopped: true },
}), false, "a terminal stop or recovery state must update the active row");

assert.equal(chatTranscriptRowSnapshotEqual(baseline, {
  ...baseline,
  renderDependencies: ["ready", { id: "workspace" }],
}), false, "external renderer state must opt a completed row back into rendering");

console.log("Fusion completed transcript-row memo regression passed.");
