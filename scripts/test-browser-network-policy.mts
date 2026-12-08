import assert from "node:assert/strict";
import {
  assertBrowserDestinationAllowed,
  assertBrowserToolNetworkInput,
  browserDestinationBlockReason,
} from "../src/lib/browser-network-policy";

for (const destination of [
  "http://localhost:3000",
  "http://127.0.0.1",
  "http://10.0.0.4",
  "http://172.16.0.1",
  "http://10.168.1.146:31031/v1",
  "http://169.254.169.254/latest/meta-data",
  "http://[::1]",
  "http://[fd00::1]",
  "http://service.ai-stack.svc.cluster.local",
  "file:///etc/passwd",
]) {
  assert.throws(() => assertBrowserDestinationAllowed(destination), /Fusion blocked that browser destination/);
}

assert.equal(browserDestinationBlockReason(new URL("https://example.com/docs")), null);
assert.equal(assertBrowserDestinationAllowed("https://example.com/docs").hostname, "example.com");
assert.doesNotThrow(() => assertBrowserToolNetworkInput("browser_click", { target: "button" }));
assert.throws(
  () => assertBrowserToolNetworkInput("browser_tabs", { action: "new", url: "http://metadata.google.internal" }),
  /blocked/,
);

process.env.FUSION_BROWSER_PRIVATE_HOST_ALLOWLIST = "10.168.1.146:31031,devbox.local";
assert.equal(browserDestinationBlockReason(new URL("http://10.168.1.146:31031/v1")), null);
assert.equal(browserDestinationBlockReason(new URL("https://devbox.local")), null);
delete process.env.FUSION_BROWSER_PRIVATE_HOST_ALLOWLIST;

console.log("browser destination network policy regression passed");
