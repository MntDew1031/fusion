import assert from "node:assert/strict";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { stageComposerAttachments } from "../src/hooks/use-composer-controller.ts";

function mockFile(
  name: string,
  size: number,
  type: string,
  webkitRelativePath = "",
): File {
  return { name, size, type, webkitRelativePath } as File;
}

let identifier = 0;
const reads: string[] = [];
const options = {
  createId: () => `attachment-${++identifier}`,
  readDataUrl: async (file: File, mediaType: string) => {
    reads.push(`${file.name}:${mediaType}`);
    return `data:${mediaType};base64,dGVzdA==`;
  },
};

const staged = await stageComposerAttachments([], [
  mockFile("brief.md", 1_200, "text/markdown"),
  mockFile("reference.png", 2_400, "image/png"),
], options);

assert.deepEqual(staged.map((attachment) => attachment.id), ["attachment-1", "attachment-2"]);
assert.deepEqual(staged.map((attachment) => attachment.kind), ["text", "image"]);
assert.deepEqual(reads, ["brief.md:text/markdown", "reference.png:image/png"]);

await assert.rejects(
  stageComposerAttachments(staged, [mockFile("BRIEF.md", 10, "text/markdown")], options),
  /already attached/,
);
await assert.rejects(
  stageComposerAttachments([], [mockFile("archive.zip", 10, "application/zip")], options),
  /not a supported text, code, or image file/,
);
await assert.rejects(
  stageComposerAttachments([], [mockFile("oversized.ts", 160_001, "text/typescript")], options),
  /exceeds its 160 KB limit/,
);
await assert.rejects(
  stageComposerAttachments([], Array.from({ length: 4 }, (_, index) => (
    mockFile(`image-${index}.png`, 20, "image/png")
  )), options),
  /no more than 3 images/,
);
await assert.rejects(
  stageComposerAttachments([], Array.from({ length: 13 }, (_, index) => (
    mockFile(`file-${index}.txt`, 10, "text/plain")
  )), options),
  /no more than 12 files/,
);

const folderFile = await stageComposerAttachments([], [
  mockFile("notes.md", 30, "", "repo/docs/notes.md"),
], options);
assert.equal(folderFile[0].part.filename, "repo/docs/notes.md");
assert.equal(folderFile[0].part.mediaType, "text/markdown");

console.log("composer attachment staging regression passed");
