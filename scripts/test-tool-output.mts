import assert from "node:assert/strict";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { toolOutputPresentation } from "../src/lib/tool-output.ts";

assert.deepEqual(toolOutputPresentation({ exitCode: 0, stdout: "ready\n", stderr: "" }), {
  exitCode: 0,
  channels: [{ kind: "stdout", label: "Standard output", content: "ready\n", truncated: false }],
});

assert.deepEqual(toolOutputPresentation({ result: { exitCode: 2, stdout: "partial", stderr: "failed" } }), {
  exitCode: 2,
  channels: [
    { kind: "stdout", label: "Standard output", content: "partial", truncated: false },
    { kind: "stderr", label: "Standard error", content: "failed", truncated: false },
  ],
});

assert.deepEqual(toolOutputPresentation(undefined, "runtime unavailable"), {
  exitCode: null,
  channels: [{ kind: "stderr", label: "Standard error", content: "runtime unavailable", truncated: false }],
});

const bounded = toolOutputPresentation({ stdout: "x".repeat(32_001) });
assert.equal(bounded.channels[0]?.truncated, true);
assert.match(bounded.channels[0]?.content ?? "", /output truncated by Fusion$/);

console.log("Fusion tool output presentation regression passed.");
