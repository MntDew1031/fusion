import assert from "node:assert/strict";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { parseChatCitations, parseChatContent, parseMemoryCitations, syntaxTokens } from "../src/lib/chat-content.ts";

const parsed = parseChatContent("Before\n```ts\nconst answer = 42;\n```\nAfter");
assert.deepEqual(parsed, [
  { kind: "text", content: "Before\n" },
  { kind: "code", language: "ts", filepath: undefined, content: "const answer = 42;" },
  { kind: "text", content: "\nAfter" },
]);

assert.deepEqual(parseChatContent("```tsx path=src/components/panel.tsx\nexport const Panel = () => null;\n```"), [
  { kind: "code", language: "tsx", filepath: "src/components/panel.tsx", content: "export const Panel = () => null;" },
]);
assert.deepEqual(parseChatContent("```sh ../../escape.sh\necho unsafe\n```"), [
  { kind: "code", language: "sh", filepath: undefined, content: "echo unsafe" },
]);

const plain = parseChatContent("No fenced code");
assert.deepEqual(plain, [{ kind: "text", content: "No fenced code" }]);

const tokens = syntaxTokens('const answer = "fusion"; // result\nreturn 42;');
assert.equal(tokens.map((token) => token.content).join(""), 'const answer = "fusion"; // result\nreturn 42;');
assert.ok(tokens.some((token) => token.kind === "keyword" && token.content === "const"));
assert.ok(tokens.some((token) => token.kind === "string" && token.content === '"fusion"'));
assert.ok(tokens.some((token) => token.kind === "comment"));
assert.ok(tokens.some((token) => token.kind === "number" && token.content === "42"));

assert.deepEqual(parseMemoryCitations("Based on [Memory: shared/preferences/editor.md] and current code."), [
  { kind: "text", content: "Based on " },
  { kind: "memory-citation", path: "shared/preferences/editor.md" },
  { kind: "text", content: " and current code." },
]);
assert.deepEqual(parseMemoryCitations("Keep [Memory: /etc/passwd] literal."), [
  { kind: "text", content: "Keep [Memory: /etc/passwd] literal." },
]);
assert.deepEqual(parseMemoryCitations("Keep [Memory: shared/../../escape.md] literal."), [
  { kind: "text", content: "Keep [Memory: shared/../../escape.md] literal." },
]);

const citationId = "cite_abcdefghijklmnopqrstuv";
const fileSourceId = "file_abcdefghijk";
const terminalSourceId = "terminal_abcdefghijk";
assert.deepEqual(parseChatCitations(`Read [File: ${citationId}/${fileSourceId}|src/app.tsx#L3-L8] then ran [Terminal: ${citationId}/${terminalSourceId}|npm test].`), [
  { kind: "text", content: "Read " },
  { kind: "artifact-citation", citationKind: "file", reference: `${citationId}/${fileSourceId}`, target: "src/app.tsx#L3-L8" },
  { kind: "text", content: " then ran " },
  { kind: "artifact-citation", citationKind: "terminal", reference: `${citationId}/${terminalSourceId}`, target: "npm test" },
  { kind: "text", content: "." },
]);
assert.deepEqual(parseChatCitations(`Never trust [File: ${citationId}/${terminalSourceId}|src/app.tsx#L1].`), [
  { kind: "text", content: `Never trust [File: ${citationId}/${terminalSourceId}|src/app.tsx#L1].` },
]);
assert.deepEqual(parseChatCitations(`Keep [Symbol: ${citationId}/${fileSourceId}|src/app.tsx#../../escape] literal.`), [
  { kind: "text", content: `Keep [Symbol: ${citationId}/${fileSourceId}|src/app.tsx#../../escape] literal.` },
]);

console.log("chat content regression passed");
