import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const helper = new URL("../../Tests/Fixtures/count-causes.cjs", import.meta.url);

function frame(bytes: Buffer) {
  const header = Buffer.alloc(4);
  header.writeUInt32BE(bytes.length);
  return Buffer.concat([header, bytes]);
}

function responseFrames(bytes: Buffer) {
  const values = [];
  for (let offset = 0; offset < bytes.length;) {
    const length = bytes.readUInt32BE(offset);
    offset += 4;
    values.push(JSON.parse(bytes.subarray(offset, offset + length).toString()));
    offset += length;
  }
  return values;
}

test("checked-in cause helper counts a synthetic Markdown vault and verifies its upload", () => {
  const root = mkdtempSync(join(tmpdir(), "fusion-galaxy-causes-"));
  try {
    mkdirSync(join(root, "one"));
    mkdirSync(join(root, "two"));
    const files = [
      ["a.md", `[[b]] [[b]] [[missing]] [[x]] [[../escape]]\n\`[[ignored]]\`\n${" ".repeat(32_768)}`],
      ["b.md", "# B\n"], ["one/x.md", "# X\n"], ["two/x.md", "# X\n"],
    ];
    for (const [path, content] of files) writeFileSync(join(root, path), content);
    const documents = files.map(([path]) => ({ path, content: readFileSync(join(root, path), "utf8") }));
    const inventory = documents.map(({ path, content }) => ({ path, size: Buffer.byteLength(content), updatedAt: 1 }));
    const snapshot = { version: 2, layout: "markdown", inventory, directories: ["one", "two"], documents };
    const bytes = Buffer.from(JSON.stringify(snapshot));
    const chunks = Array.from({ length: Math.ceil(bytes.length / 32_768) }, (_, index) => bytes.subarray(index * 32_768, (index + 1) * 32_768));
    const header = { v: 1, bytes: bytes.length, chunks: chunks.length, sha256: createHash("sha256").update(bytes).digest("hex") };
    const input = Buffer.concat([frame(Buffer.from(JSON.stringify(header))), ...chunks.map(frame)]);
    const result = spawnSync(process.execPath, [fileURLToPath(helper)], { input, cwd: fileURLToPath(new URL(".", helper)) });
    assert.equal(result.status, 0, result.stderr.toString());
    assert.deepEqual(responseFrames(result.stdout), [
      { ack: 0 }, ...chunks.map((_, index) => ({ ack: index + 1 })),
      { version: 1, notes: 4, parsed: 4, references: 1, unresolvedLinks: 3,
        reasons: { missing: 1, ambiguous: 1, unsafe: 1 } },
    ]);
    const corrupt = spawnSync(process.execPath, [fileURLToPath(helper)], { cwd: fileURLToPath(new URL(".", helper)), input: Buffer.concat([
      frame(Buffer.from(JSON.stringify({ ...header, sha256: "0".repeat(64) }))), ...chunks.map(frame),
    ]) });
    assert.equal(corrupt.status, 1);
    assert.equal(responseFrames(corrupt.stdout).length, chunks.length + 1);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
