import assert from "node:assert/strict";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { resolveFusionChatSurfaceView } from "../src/lib/fusion-chat-surface-state.ts";

assert.equal(resolveFusionChatSurfaceView("loading", 0), "loading");
assert.equal(resolveFusionChatSurfaceView("loading", 3), "loading");
assert.equal(resolveFusionChatSurfaceView("error", 0), "load-error");
assert.equal(resolveFusionChatSurfaceView("error", 3), "load-error");
assert.equal(resolveFusionChatSurfaceView("idle", 0), "empty");
assert.equal(resolveFusionChatSurfaceView("empty", 0), "empty");
assert.equal(resolveFusionChatSurfaceView("ready", 0), "empty");
assert.equal(resolveFusionChatSurfaceView("ready", 1), "transcript");

console.log("fusion chat surface tests passed");
