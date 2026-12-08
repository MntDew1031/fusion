import assert from "node:assert/strict";
import { shouldPresentBrowserFrame } from "../src/lib/browser-frame-revision";

assert.equal(shouldPresentBrowserFrame({
  hasCurrentFrame: false,
  currentRevision: 0,
  nextRevision: 0,
}), true, "a cold browser must paint its first raster even when the broker starts at revision zero");

assert.equal(shouldPresentBrowserFrame({
  hasCurrentFrame: true,
  currentRevision: 1,
  nextRevision: 2,
}), true, "a newer raster must replace the currently painted page");

assert.equal(shouldPresentBrowserFrame({
  hasCurrentFrame: true,
  currentRevision: 2,
  nextRevision: 2,
}), false, "a duplicate raster must not repaint the page");

assert.equal(shouldPresentBrowserFrame({
  hasCurrentFrame: true,
  currentRevision: 2,
  nextRevision: 1,
}), false, "an older raster must never roll the visible page backward");

assert.equal(shouldPresentBrowserFrame({
  hasCurrentFrame: true,
  currentRevision: 2,
  nextRevision: Number.NaN,
}), true, "legacy broker responses without a revision must remain displayable");

console.log("Fusion browser frame revision regression passed.");
