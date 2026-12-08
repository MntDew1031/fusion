import assert from "node:assert/strict";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { applyAcceptedReviewHunks, buildReviewPatch, buildSideBySideRows } from "../src/lib/review-patch.ts";

const before = [
  "export const alpha = 1;",
  "export const beta = 2;",
  "export const gamma = 3;",
  "",
  "export function total() {",
  "  return alpha + beta + gamma;",
  "}",
  "",
  "export const footer = 'stable';",
  "",
].join("\n");

const after = [
  "export const alpha = 10;",
  "export const beta = 2;",
  "export const gamma = 3;",
  "",
  "export function total() {",
  "  return alpha + beta + gamma;",
  "}",
  "",
  "export const footer = 'reviewed';",
  "",
].join("\n");

const review = buildReviewPatch("src/example.ts", before, after, "overwrite");
assert.equal(review.hunks.length, 2, "separated edits should produce two review hunks");

const [firstHunk, secondHunk] = review.hunks;
const splitRows = buildSideBySideRows(firstHunk.lines);
assert.ok(splitRows.some((row) => row.before.kind === "remove" && row.proposed.kind === "add"));
assert.ok(splitRows.some((row) => row.before.kind === "context" && row.proposed.kind === "context"));
assert.equal(
  splitRows.filter((row) => row.before.kind === "remove").length,
  firstHunk.removals,
  "side-by-side review must preserve every removed line",
);
assert.equal(
  splitRows.filter((row) => row.proposed.kind === "add").length,
  firstHunk.additions,
  "side-by-side review must preserve every added line",
);
const firstOnly = applyAcceptedReviewHunks(before, after, review, new Set([firstHunk.id]));
assert.match(firstOnly, /alpha = 10/);
assert.match(firstOnly, /footer = 'stable'/);

const secondOnly = applyAcceptedReviewHunks(before, after, review, new Set([secondHunk.id]));
assert.match(secondOnly, /alpha = 1/);
assert.match(secondOnly, /footer = 'reviewed'/);

assert.equal(applyAcceptedReviewHunks(before, after, review, new Set()), before);
assert.equal(
  applyAcceptedReviewHunks(before, after, review, new Set(review.hunks.map((hunk) => hunk.id))),
  after,
);

const emptyCreate = buildReviewPatch("empty.txt", "", "", "create");
assert.equal(emptyCreate.hunks.length, 1);
assert.equal(
  applyAcceptedReviewHunks("", "", emptyCreate, new Set([emptyCreate.hunks[0].id])),
  "",
);

console.log("review-patch regression passed: independent hunks reconstruct exact accepted content");
