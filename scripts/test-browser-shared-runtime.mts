import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const [launcher, dockerfile, design] = await Promise.all([
  readFile(new URL("../browser-broker/start-shared-runtime.mjs", import.meta.url), "utf8"),
  readFile(new URL("../browser-broker/Dockerfile", import.meta.url), "utf8"),
  readFile(new URL("../docs/quality/browser-shared-cdp-runtime.md", import.meta.url), "utf8"),
]);

assert.match(launcher, /--remote-debugging-address=127\.0\.0\.1/);
assert.match(launcher, /mkdirSync\(runtimeHome/);
assert.match(launcher, /--disable-crash-reporter/);
assert.match(launcher, /--cdp-endpoint/);
assert.match(launcher, /--host", "127\.0\.0\.1"/);
assert.match(launcher, /response\.status < 500/);
assert.match(launcher, /FUSION_BROWSER_UPSTREAM_MCP_URL: `http:\/\/127\.0\.0\.1:/);
assert.match(launcher, /FUSION_BROWSER_CDP_ENDPOINT: `http:\/\/127\.0\.0\.1:/);
assert.match(launcher, /FUSION_BROWSER_BROKER_PORT: String\(brokerPort\)/);
assert.doesNotMatch(launcher, /remote-debugging-address=0\.0\.0\.0/);
assert.doesNotMatch(launcher, /--host", "0\.0\.0\.0"/);
assert.match(dockerfile, /mcr\.microsoft\.com\/playwright\/mcp:v0\.0\.78@sha256:/);
assert.match(dockerfile, /node:22\.23\.2-bookworm-slim@sha256:/);
assert.match(dockerfile, /apt-get upgrade --with-new-pkgs -y/);
assert.match(dockerfile, /rm -rf \/usr\/local\/lib\/node_modules\/npm/);
assert.match(dockerfile, /USER 1001:1001/);
assert.match(dockerfile, /EXPOSE 8932/);
assert.match(design, /Service must expose only broker port `8932`/);
assert.match(design, /two identities cannot resolve, view, or control each other's marked targets/);

console.log("Fusion shared-CDP browser runtime topology regression passed.");
