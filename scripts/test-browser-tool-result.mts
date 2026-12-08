import assert from "node:assert/strict";
import { browserProxyResult, browserToolText } from "../src/lib/browser-tool-result";

const direct = { content: [{ type: "text", text: "### Open tabs\n- 0: current" }] };
assert.equal(browserToolText(direct), "### Open tabs\n- 0: current");

const nested = {
  content: [{ type: "text", text: JSON.stringify(direct) }],
};
assert.equal(browserToolText(nested), "### Open tabs\n- 0: current");
assert.equal(browserProxyResult(nested, false), "### Open tabs\n- 0: current");

const structured = { page: "Fusion", controls: 4 };
Object.defineProperty(structured, Symbol.for("mastra.mcp.callToolContent"), {
  value: [{ type: "text", text: "Fusion page" }],
});
assert.equal(browserToolText(structured), "Fusion page");
assert.equal(browserProxyResult(structured, true), structured);

const pageJson = { content: [{ type: "text", text: '{"ordinary":"page text"}' }] };
assert.equal(browserToolText(pageJson), '{"ordinary":"page text"}');

console.log("browser MCP result normalization tests passed");
