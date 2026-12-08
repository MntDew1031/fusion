import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { projectLineWindow, splitTextLines } from "../src/lib/line-window.ts";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { buildReviewPatch, buildSideBySideRows } from "../src/lib/review-patch.ts";

const sourceLines = Array.from({ length: 12_000 }, (_, index) => `line-${index + 1}`);
const first = projectLineWindow(sourceLines);
assert.equal(first.items.length, 160);
assert.equal(first.startIndex, 0);
assert.equal(first.endIndex, 160);
assert.equal(first.pageCount, 75);
assert.equal(first.canPrevious, false);
assert.equal(first.canNext, true);
assert.deepEqual(first.items, sourceLines.slice(0, 160));

const middle = projectLineWindow(sourceLines, 37);
assert.equal(middle.items.length, 160);
assert.equal(middle.startIndex, 5_920);
assert.equal(middle.hiddenBefore, 5_920);
assert.equal(middle.hiddenAfter, 5_920);
assert.deepEqual(middle.items, sourceLines.slice(5_920, 6_080));

const clampedLast = projectLineWindow(sourceLines, 9_999);
assert.equal(clampedLast.pageIndex, 74);
assert.equal(clampedLast.endIndex, 12_000);
assert.equal(clampedLast.canNext, false);
assert.deepEqual(clampedLast.items, sourceLines.slice(11_840));
assert.deepEqual(splitTextLines("one\ntwo\n"), ["one", "two", ""]);

const before = Array.from({ length: 2_000 }, (_, index) => `before-${index}`).join("\n");
const after = Array.from({ length: 2_000 }, (_, index) => `after-${index}`).join("\n");
const review = buildReviewPatch("src/large.ts", before, after, "overwrite");
const largestHunk = review.hunks.toSorted((left, right) => right.lines.length - left.lines.length)[0];
assert.ok(largestHunk && largestHunk.lines.length > 160, "review data keeps the full oversized hunk");
assert.equal(largestHunk.hiddenLines, 0, "the data contract no longer silently discards review lines");
assert.ok(projectLineWindow(largestHunk.lines).items.length <= 160, "inline rendering mounts one bounded window");
assert.ok(projectLineWindow(buildSideBySideRows(largestHunk.lines)).items.length <= 160, "split rendering mounts one bounded row window");

const controlsSource = await readFile(new URL("../src/components/line-window-controls.tsx", import.meta.url), "utf8");
const codeSource = await readFile(new URL("../src/components/chat-message-content.tsx", import.meta.url), "utf8");
const reviewSource = await readFile(new URL("../src/components/workspace/review-diff-code.tsx", import.meta.url), "utf8");
const gitDiffSource = await readFile(new URL("../src/components/workspace/git-diff-viewer.tsx", import.meta.url), "utf8");
assert.match(controlsSource, /Only this window is mounted for responsive selection/);
assert.match(controlsSource, /aria-live="polite"/);
assert.match(controlsSource, /Show previous \$\{unit\}/);
assert.match(controlsSource, /Show next \$\{unit\}/);
assert.match(codeSource, /navigator\.clipboard\.writeText\(content\)/, "code Copy retains the complete raw source");
assert.match(codeSource, /projectLineWindow\(lines, requestedPage\)/, "code cards use a bounded line projection");
assert.match(codeSource, /onRunShell\(segment\.content\.trim\(\)\)/, "Run retains the complete source");
assert.match(codeSource, /content: segment\.content/, "Apply retains the complete source");
assert.match(reviewSource, /navigator\.clipboard\.writeText\(rawHunkText\(hunk\.lines\)\)/, "diff Copy uses every preserved hunk line");
assert.match(reviewSource, /decisionAppliesToAll/, "paged review copy states that hunk decisions apply to every line");
assert.match(gitDiffSource, /navigator\.clipboard\.writeText\(payload\.diff\)/, "source-control Copy retains the complete response");

console.log("Fusion large code and diff line-window regression passed.");
