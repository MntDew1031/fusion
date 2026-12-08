import assert from "node:assert/strict";

/**
 * Same-origin enforcement.
 *
 * The positive cases exist because a deployment reached by IP or LAN hostname
 * was rejecting every state-changing request; the negative cases exist because
 * fixing that must not weaken the CSRF boundary. Both halves matter.
 */

const { RequestSafetyError, enforceSameOrigin, readBoundedBody } = await import("../src/lib/http-safety");
const { editorSnapshotSchema } = await import("../src/lib/editor-types");

/** Next standalone reconstructs request.url as localhost regardless of interface. */
const requestTo = (headers: Record<string, string>) =>
  new Request("http://localhost:3000/api/chat", { method: "POST", headers });

const rejects = (request: Request) =>
  assert.throws(
    () => enforceSameOrigin(request),
    (error: unknown) => error instanceof RequestSafetyError && error.status === 403,
  );

// A request with no Origin (server-to-server, curl) is not a browser CSRF risk.
assert.doesNotThrow(() => enforceSameOrigin(requestTo({ host: "127.0.0.1:3000" })));

// The reconstructed localhost origin still works.
assert.doesNotThrow(() => enforceSameOrigin(requestTo({ host: "localhost:3000", origin: "http://localhost:3000" })));

// The regression that prompted this: an IP-addressed deployment. Origin matches
// Host, so it is same-origin even though request.url says localhost.
assert.doesNotThrow(() => enforceSameOrigin(requestTo({ host: "127.0.0.1:3200", origin: "http://127.0.0.1:3200" })));
assert.doesNotThrow(() => enforceSameOrigin(requestTo({ host: "10.168.1.50:30301", origin: "http://10.168.1.50:30301" })));
assert.doesNotThrow(() => enforceSameOrigin(requestTo({ host: "example-nas.local:3000", origin: "http://example-nas.local:3000" })));

// Behind a proxy the external scheme is https while the hop is http.
assert.doesNotThrow(() =>
  enforceSameOrigin(
    requestTo({
      host: "10.0.0.5:3000",
      "x-forwarded-host": "fusion.example.com",
      "x-forwarded-proto": "https",
      origin: "https://fusion.example.com",
    }),
  ),
);

// The configured public origin is still honored.
process.env.FUSION_PUBLIC_URL = "https://fusion.example.test";
assert.doesNotThrow(() => enforceSameOrigin(requestTo({ host: "10.0.0.5:3000", origin: "https://fusion.example.test" })));
delete process.env.FUSION_PUBLIC_URL;

// CSRF is still refused. A page on another origin produces Origin != Host,
// which is exactly the case these must keep rejecting.
rejects(requestTo({ host: "127.0.0.1:3200", origin: "http://evil.example" }));
rejects(requestTo({ host: "fusion.example.com", origin: "https://fusion.example.com.evil.test" }));
rejects(requestTo({ host: "fusion.example.com", origin: "https://evil.test" }));
// A different port is a different origin.
rejects(requestTo({ host: "127.0.0.1:3200", origin: "http://127.0.0.1:4000" }));
// A forwarded host does not let a mismatched Origin through.
rejects(
  requestTo({
    host: "10.0.0.5:3000",
    "x-forwarded-host": "fusion.example.com",
    "x-forwarded-proto": "https",
    origin: "https://evil.test",
  }),
);

// Non-JSON proxy bodies use the same origin boundary and are streamed into a
// bounded buffer, so a missing Content-Length cannot bypass the payload cap.
const bounded = await readBoundedBody(new Request("https://fusion.example/upload", {
  method: "POST",
  headers: { host: "fusion.example", origin: "https://fusion.example" },
  body: "abcd",
}), 4);
assert.equal(new TextDecoder().decode(bounded), "abcd");
await assert.rejects(
  () => readBoundedBody(new Request("https://fusion.example/upload", {
    method: "POST",
    headers: { host: "fusion.example", origin: "https://fusion.example" },
    body: "abcde",
  }), 4),
  (error: unknown) => error instanceof RequestSafetyError && error.status === 413,
);
await assert.rejects(
  () => readBoundedBody(new Request("https://fusion.example/upload", {
    method: "POST",
    headers: { host: "fusion.example", origin: "https://evil.example" },
    body: "a",
  }), 4),
  (error: unknown) => error instanceof RequestSafetyError && error.status === 403,
);
// An explicit forwarded scheme is not widened to the other scheme.
rejects(
  requestTo({
    host: "10.0.0.5:3000",
    "x-forwarded-host": "fusion.example.com",
    "x-forwarded-proto": "https",
    origin: "http://fusion.example.com",
  }),
);

// A mounted/SSH directory has a short interval with no focused file while its
// listing loads. That is valid workspace context and must not reject chat.
assert.equal(editorSnapshotSchema.safeParse({ activePath: "", selection: null, files: [] }).success, true);
assert.equal(editorSnapshotSchema.safeParse({ activePath: "x".repeat(241), selection: null, files: [] }).success, false);

console.log("Fusion same-origin enforcement regression passed.");
