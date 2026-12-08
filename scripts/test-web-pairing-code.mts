import assert from "node:assert/strict";
import { test } from "node:test";
import { pairWebNode, WebNodePairingError } from "../src/lib/web-node-pairing";

const address = "https://fixture.fusion.ts.net";
Object.defineProperty(globalThis, "location", { value: new URL("http://example.invalid") });

const hasReason = (reason: WebNodePairingError["reason"]) =>
  (error: unknown) => error instanceof WebNodePairingError && error.reason === reason;

test("six-character pairing inputs pass format validation", async () => {
  for (const input of ["ABC123", "abc123", "aB-C 123", "0V9WXY"]) {
    await assert.rejects(pairWebNode("fixture", address, input), hasReason("https"));
  }
});

test("invalid lengths and ambiguous characters cannot reach pairing", async () => {
  for (const input of ["", "ABC12", "ABC1234", "ABC12I", "ABC12L", "ABC12O", "ABC12U", "ABCDß", "A".repeat(22)]) {
    await assert.rejects(pairWebNode("fixture", address, input), hasReason("code"));
  }
});
