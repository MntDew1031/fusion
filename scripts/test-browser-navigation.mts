import assert from "node:assert/strict";
import { resolveBrowserNavigation } from "../src/lib/browser-navigation";

assert.deepEqual(resolveBrowserNavigation("amazon"), {
  kind: "search",
  url: "https://duckduckgo.com/?q=amazon",
});
assert.deepEqual(resolveBrowserNavigation("find TypeScript strict mode"), {
  kind: "search",
  url: "https://duckduckgo.com/?q=find+TypeScript+strict+mode",
});
assert.deepEqual(resolveBrowserNavigation("example.com/docs"), {
  kind: "address",
  url: "https://example.com/docs",
});
assert.deepEqual(resolveBrowserNavigation("http://10.168.1.146:31031/v1"), {
  kind: "address",
  url: "http://10.168.1.146:31031/v1",
});
assert.throws(() => resolveBrowserNavigation("javascript:alert(1)"), /HTTP\(S\)/);
assert.throws(() => resolveBrowserNavigation("  "), /address or search query/);

console.log("browser navigation regression passed");
