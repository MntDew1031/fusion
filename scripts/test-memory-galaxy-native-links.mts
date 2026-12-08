import assert from "node:assert/strict";
import { test } from "node:test";
import { buildMemoryGalaxy } from "../src/lib/memory-galaxy";

function graph(paths: string[], content: string, nativeMarkdown = true, reasons?: string[]) {
  let unresolved = 0;
  const result = buildMemoryGalaxy({
    inventory: paths.map(path => ({ path, size: 0, updatedAt: 0 })),
    directories: [], workspaces: [],
    documents: [{ path: paths[0]!, content, size: Buffer.byteLength(content), updatedAt: 0 }],
    nativeMarkdown,
    unresolvedReference: reason => { unresolved++; reasons?.push(reason); },
  });
  return { targets: result.edges.filter(edge => edge.kind === "reference").map(edge => edge.target), unresolved };
}

test("native unique nested path suffix resolves with byte-exact identity", () => {
  assert.deepEqual(graph([
    "claude_mem/mastra/notes/Index.md",
    "claude_mem/mastra/evidence/2026-10-11-roadmap-completion/REPORT.md",
    "other/REPORT.md",
  ], "[[evidence/2026-10-11-roadmap-completion/REPORT.md]]"), {
    targets: ["note:claude_mem/mastra/evidence/2026-10-11-roadmap-completion/REPORT.md"], unresolved: 0,
  });
});

test("native ambiguous path suffix stays unresolved", () => {
  assert.deepEqual(graph([
    "Index.md", "first/evidence/review/REPORT.md", "second/evidence/review/REPORT.md",
  ], "[[evidence/review/REPORT.md]]"), { targets: [], unresolved: 1 });
});

test("native ignores fenced and inline code while keeping nearby links", () => {
  const content = "[[Live]] `[[Inline]]`\n```sh\n[[Fenced]]\n[[ -z \"${OPEN_WEBUI_API_KEY:-}\" ]]\n```\n~~~js\n[[Tilde]]\n~~~\n[[Live]]";
  assert.deepEqual(graph([
    "Index.md", "Live.md", "Inline.md", "Fenced.md", "Tilde.md",
  ], content), { targets: ["note:Live.md"], unresolved: 0 });
});

test("native ignores multiline inline code and treats unmatched backticks as text", () => {
  assert.deepEqual(graph([
    "Index.md", "Live.md", "Hidden.md",
  ], "[[Live]] `code starts\n[[Hidden]] and closes` [[Live]]\n`unmatched [[Live]]"), {
    targets: ["note:Live.md"], unresolved: 0,
  });
  assert.deepEqual(graph([
    "Index.md", "First.md", "Second.md",
  ], "`unmatched [[First]]\n\n`unmatched [[Second]]"), {
    targets: ["note:First.md", "note:Second.md"], unresolved: 0,
  });
});

test("native suffix lookup prefers a unique exact suffix before Unicode folded fallback", () => {
  assert.deepEqual(graph([
    "Index.md", "A/evidence/REPORT.md", "B/evidence/report.md", "A/notes/Cafe\u0301.md",
  ], "[[evidence/REPORT.md]] [[notes/Café]]"), {
    targets: ["note:A/evidence/REPORT.md", "note:A/notes/Cafe\u0301.md"], unresolved: 0,
  });
});

test("native dotted note names resolve and known non Markdown extensions remain ignored", () => {
  assert.deepEqual(graph([
    "Index.md", "v1.2 plan.md", "image.png.md", "report.pdf.md",
  ], "[[v1.2 plan]] [[image.png]] [[report.pdf]] [[missing.json]]"), {
    targets: ["note:v1.2 plan.md"], unresolved: 0,
  });
});

test("native unresolved callback reports aggregate reason only", () => {
  const reasons: string[] = [];
  assert.deepEqual(graph([
    "Index.md", "first/evidence/REPORT.md", "second/evidence/REPORT.md",
  ], "[[REPORT]] [[missing]] [[../escape]] [[evidence/REPORT]] [[image.png]]", true, reasons), {
    targets: [], unresolved: 4,
  });
  assert.deepEqual(reasons, ["ambiguous", "missing", "unsafe", "ambiguous"]);
});

test("web references still include code text", () => {
  assert.deepEqual(graph(["shared/Index.md", "shared/Live.md"], "`[[Live]]`", false).targets,
    ["note:shared/Live.md"]);
});

test("native escaped literal backticks do not hide real links", () => {
  assert.deepEqual(graph(["Index.md", "Visible.md", "Hidden.md"],
    String.raw`\` [[Visible]] \` \\` + "`[[Hidden]]`"), { targets: ["note:Visible.md"], unresolved: 0 });
  assert.deepEqual(graph(["Index.md", "Hidden.md"], "`backslash \\` [[Hidden]]`"), {
    targets: ["note:Hidden.md"], unresolved: 0,
  });
});
