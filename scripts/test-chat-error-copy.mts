import assert from "node:assert/strict";

/**
 * Chat error presentation.
 *
 * A failed request surfaces the raw response body as the error message, and
 * Fusion's own API routes answer with a JSON envelope. Rendering that verbatim
 * showed users `{"error":"..."}`, so these cases pin the unwrapping and the
 * cases where a bare message is not actionable on its own.
 */

const { friendlyChatError } = await import("../src/lib/chat-error-copy");

// An interrupted request can arrive without a transport message. The alert
// must still explain what happened and give the reader a recovery action.
assert.match(friendlyChatError(""), /could not start that model response/i);
assert.match(friendlyChatError("   "), /Retry once/i);

// The regression that prompted this: a raw JSON envelope must never reach a reader.
assert.equal(
  friendlyChatError('{"error":"Cross-origin state changes are not allowed."}').includes("{"),
  false,
  "a JSON envelope must be unwrapped",
);
assert.equal(friendlyChatError('{"error":"Something specific went wrong."}'), "Something specific went wrong.");
assert.equal(friendlyChatError('{"message":"Alternate envelope key."}'), "Alternate envelope key.");

// A validation envelope carries field issues that are noise for a reader.
const validation = friendlyChatError('{"error":"Invalid chat request","issues":[{"code":"too_small","path":["messages"]}]}');
assert.equal(validation, "Invalid chat request.");
assert.equal(validation.includes("too_small"), false, "schema internals must not be shown");

// Non-JSON messages pass through untouched.
assert.equal(friendlyChatError("Plain failure text"), "Plain failure text");
// Malformed JSON is shown as-is rather than swallowed.
assert.equal(friendlyChatError('{"error": broken'), '{"error": broken');

// Known failures gain the next step, not just a restatement.
assert.match(friendlyChatError("network error"), /Retry once/);
assert.match(friendlyChatError('{"error":"Cross-origin state changes are not allowed."}'), /FUSION_PUBLIC_URL/);
assert.match(
  friendlyChatError('{"error":"This identity reached its monthly model request limit."}'),
  /resets at the start of the next UTC month/,
);
assert.match(friendlyChatError('{"error":"model qwen3:4b not found"}'), /Choose an available model in Models/);

// An administrator's suspension already explains itself and must not be padded.
const suspended = friendlyChatError('{"error":"A Fusion administrator suspended this capability. Reason: incident 4821"}');
assert.equal(suspended, "A Fusion administrator suspended this capability. Reason: incident 4821");

console.log("Fusion chat error presentation regression passed.");
