import assert from "node:assert/strict";
import { signBrowserRuntimeTicket, verifyBrowserRuntimeTicket } from "../src/lib/browser-runtime-ticket";

process.env.FUSION_BROWSER_RUNTIME_SECRET = "fusion-test-browser-runtime-secret-000000000000";

const now = 1_780_000_000_000;
const input = { sessionId: "a".repeat(64), ownerKey: "b".repeat(64) };
const token = signBrowserRuntimeTicket(input, now, 60_000);
const verified = verifyBrowserRuntimeTicket(token, now + 500);
assert.equal(verified.sessionId, input.sessionId);
assert.equal(verified.ownerKey, input.ownerKey);
assert.equal(verified.expiresAt, now + 60_000);

assert.throws(() => verifyBrowserRuntimeTicket(`${token.slice(0, -1)}x`, now + 500), /signature/i);
assert.throws(() => verifyBrowserRuntimeTicket(token, now + 60_000), /expired/i);

console.log("browser runtime ticket tests passed");
