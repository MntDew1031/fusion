import assert from "node:assert/strict";
import { registerHooks } from "node:module";

const calls = [];
globalThis.callbackCalls = calls;

const mock = `export function handleAuth(options) {
  return async request => {
    globalThis.callbackCalls.push({ options, url: request.url });
    return new Response("delegated", { status: 202 });
  };
}`;
registerHooks({
  resolve(specifier, context, nextResolve) {
    if (specifier === "@workos-inc/authkit-nextjs") {
      return { url: `data:text/javascript,${encodeURIComponent(mock)}`, shortCircuit: true };
    }
    return nextResolve(specifier, context);
  },
});

const { GET } = await import("../src/app/callback/route.ts");

for (const query of ["", "?code=only", "?state=only", "?code=&state=present", "?code=present&state=", "?code=%20&state=present", "?code=one&code=two&state=present", "?code=present&state=one&state=two"]) {
  const response = await GET(new Request(`https://fusion.example.test/callback${query}`));
  assert.equal(response.status, 400, query);
  assert.match(response.headers.get("content-type") ?? "", /^text\/plain/i, query);
  assert.doesNotMatch(await response.text(), /stack|at GET|authkit|Error:/i, query);
  assert.equal(calls.length, 0, query);
}

const validUrl = "https://fusion.example.test/callback?code=opaque-code&state=opaque-state";
const valid = await GET(new Request(validUrl));
assert.equal(valid.status, 202);
assert.equal(await valid.text(), "delegated");
assert.deepEqual(calls, [{ options: { returnPathname: "/", baseURL: process.env.FUSION_PUBLIC_URL }, url: validUrl }]);

console.log("Callback route regression passed: malformed requests stop before AuthKit and valid callbacks delegate unchanged.");
