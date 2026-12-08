import assert from "node:assert/strict";
// @ts-expect-error Node's strip-types test runner requires the explicit TypeScript extension.
import { canFormatDocument, formatDocument } from "../src/lib/document-format.ts";

assert.equal(canFormatDocument("typescript"), true);
assert.equal(canFormatDocument("shell"), false);

const typescript = await formatDocument("const value={ready:true,count:2}\n", "typescript");
assert.equal(typescript.formatter, "prettier");
assert.equal(typescript.content, "const value = { ready: true, count: 2 };\n");

const yaml = await formatDocument("apiVersion: v1\nkind: Pod\nmetadata: {name: fusion}\n", "yaml");
assert.match(yaml.content, /metadata: \{ name: fusion \}/);

await assert.rejects(() => formatDocument("echo hi", "shell"), /does not have a formatter/);

console.log("document format tests passed");
