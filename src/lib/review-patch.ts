import {
  applyPatch,
  structuredPatch,
  type StructuredPatch,
  type StructuredPatchHunk,
} from "diff";

export type ReviewDiffLine = {
  kind: "context" | "add" | "remove";
  text: string;
  oldLine?: number;
  newLine?: number;
};

export type ReviewDiffHunk = {
  id: string;
  oldStart: number;
  oldLines: number;
  newStart: number;
  newLines: number;
  additions: number;
  removals: number;
  lines: ReviewDiffLine[];
  hiddenLines: number;
  previewNote?: string;
  patch: StructuredPatchHunk | null;
};

export type ReviewDiff = {
  patch: StructuredPatch;
  hunks: ReviewDiffHunk[];
  additions: number;
  removals: number;
};

export type ReviewDiffSide = {
  kind: "context" | "add" | "remove" | "empty";
  text: string;
  line?: number;
};

export type ReviewDiffSideBySideRow = {
  before: ReviewDiffSide;
  proposed: ReviewDiffSide;
};

export function buildSideBySideRows(lines: readonly ReviewDiffLine[]): ReviewDiffSideBySideRow[] {
  const rows: ReviewDiffSideBySideRow[] = [];
  let removed: ReviewDiffLine[] = [];
  let added: ReviewDiffLine[] = [];

  const flushChanges = () => {
    const rowCount = Math.max(removed.length, added.length);
    for (let index = 0; index < rowCount; index += 1) {
      const before = removed[index];
      const proposed = added[index];
      rows.push({
        before: before
          ? { kind: "remove", text: before.text, line: before.oldLine }
          : { kind: "empty", text: "" },
        proposed: proposed
          ? { kind: "add", text: proposed.text, line: proposed.newLine }
          : { kind: "empty", text: "" },
      });
    }
    removed = [];
    added = [];
  };

  for (const line of lines) {
    if (line.kind === "remove") {
      removed.push(line);
      continue;
    }
    if (line.kind === "add") {
      added.push(line);
      continue;
    }
    flushChanges();
    rows.push({
      before: { kind: "context", text: line.text, line: line.oldLine },
      proposed: { kind: "context", text: line.text, line: line.newLine },
    });
  }
  flushChanges();
  return rows;
}

function hunkId(hunk: StructuredPatchHunk, index: number) {
  return `${index}:${hunk.oldStart}:${hunk.oldLines}:${hunk.newStart}:${hunk.newLines}`;
}

function reviewLines(hunk: StructuredPatchHunk) {
  let oldLine = hunk.oldStart;
  let newLine = hunk.newStart;
  const lines: ReviewDiffLine[] = [];

  for (const rawLine of hunk.lines) {
    if (rawLine.startsWith("\\")) continue;
    const marker = rawLine[0];
    const text = rawLine.slice(1);
    if (marker === "+") {
      lines.push({ kind: "add", text, newLine });
      newLine += 1;
      continue;
    }
    if (marker === "-") {
      lines.push({ kind: "remove", text, oldLine });
      oldLine += 1;
      continue;
    }
    lines.push({ kind: "context", text, oldLine, newLine });
    oldLine += 1;
    newLine += 1;
  }

  return lines;
}

export function buildReviewPatch(path: string, before: string, after: string, mode: "create" | "overwrite"): ReviewDiff {
  const generatedPatch = structuredPatch(path, path, before, after, "before", "proposed", { context: 3, timeout: 150 });
  const patch: StructuredPatch = generatedPatch ?? {
    oldFileName: path,
    newFileName: path,
    oldHeader: "before",
    newHeader: "proposed",
    hunks: [],
  };
  const hunks: ReviewDiffHunk[] = patch.hunks.map((hunk, index) => {
    const allLines = reviewLines(hunk);
    return {
      id: hunkId(hunk, index),
      oldStart: hunk.oldStart,
      oldLines: hunk.oldLines,
      newStart: hunk.newStart,
      newLines: hunk.newLines,
      additions: hunk.lines.filter((line) => line.startsWith("+")).length,
      removals: hunk.lines.filter((line) => line.startsWith("-")).length,
      lines: allLines,
      hiddenLines: 0,
      patch: hunk,
    } satisfies ReviewDiffHunk;
  });

  if (!generatedPatch && before !== after) {
    const beforeLines = before === "" ? [] : before.split("\n");
    const afterLines = after === "" ? [] : after.split("\n");
    const previewLines: ReviewDiffLine[] = [
      ...beforeLines.map((text, index) => ({ kind: "remove" as const, text, oldLine: index + 1 })),
      ...afterLines.map((text, index) => ({ kind: "add" as const, text, newLine: index + 1 })),
    ];
    hunks.push({
      id: "0:full-file-fallback",
      oldStart: beforeLines.length > 0 ? 1 : 0,
      oldLines: beforeLines.length,
      newStart: afterLines.length > 0 ? 1 : 0,
      newLines: afterLines.length,
      additions: afterLines.length,
      removals: beforeLines.length,
      lines: previewLines,
      hiddenLines: 0,
      previewNote: "Fusion uses one full-file decision for this expensive diff. Use the line-window controls to inspect every row before deciding.",
      patch: null,
    });
  }

  if (mode === "create" && hunks.length === 0) {
    hunks.push({
      id: "0:empty-create",
      oldStart: 0,
      oldLines: 0,
      newStart: 0,
      newLines: 0,
      additions: 0,
      removals: 0,
      lines: [],
      hiddenLines: 0,
      previewNote: "Create an empty file at this path.",
      patch: null,
    });
  }

  return {
    patch,
    hunks,
    additions: hunks.reduce((total, hunk) => total + hunk.additions, 0),
    removals: hunks.reduce((total, hunk) => total + hunk.removals, 0),
  };
}

export function applyAcceptedReviewHunks(
  before: string,
  after: string,
  review: ReviewDiff,
  acceptedHunkIds: ReadonlySet<string>,
) {
  const accepted = review.hunks.filter((hunk) => acceptedHunkIds.has(hunk.id));
  if (accepted.length === 0) return before;
  if (accepted.some((hunk) => hunk.patch === null)) return after;

  const patched = applyPatch(before, {
    ...review.patch,
    hunks: accepted.flatMap((hunk) => hunk.patch ? [hunk.patch] : []),
  });
  if (patched === false) throw new Error("The selected review hunks no longer match the reviewed file.");
  return patched;
}
