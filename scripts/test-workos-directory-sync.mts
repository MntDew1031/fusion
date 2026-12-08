import assert from "node:assert/strict";
import { createHmac } from "node:crypto";
import { readFile } from "node:fs/promises";

/**
 * WorkOS Directory Sync verification and event mapping (0.17).
 *
 * The signature is the only thing authorizing an endpoint that changes who can
 * access the deployment, so most of this suite is about rejecting requests.
 */

const SECRET = "fusion-directory-sync-webhook-secret-value";
process.env.FUSION_CONNECTION_SECRET = "fusion-directory-secret-at-least-32-characters";

const {
  DirectorySyncError,
  directoryActionFor,
  directoryEventSchema,
  directorySyncConfigured,
  parseDirectoryEventBody,
  verifyDirectorySignature,
} = await import("../src/lib/workos-directory-sync");

const environment = { ...process.env, WORKOS_WEBHOOK_SECRET: SECRET } as NodeJS.ProcessEnv;
const now = new Date("2026-08-16T12:00:00.000Z");
const body = JSON.stringify({ id: "event_1", event: "dsync.user.created", data: { email: "New.Person@Example.test" } });

const signature = (payload: string, at: Date = now, secret = SECRET) => {
  const timestamp = at.getTime();
  const digest = createHmac("sha256", secret).update(`${timestamp}.${payload}`, "utf8").digest("hex");
  return `t=${timestamp}, v1=${digest}`;
};

// Unconfigured deployments reject rather than accept unverified webhooks.
const bare = { ...process.env } as NodeJS.ProcessEnv;
delete bare.WORKOS_WEBHOOK_SECRET;
assert.equal(directorySyncConfigured(bare), false);
assert.throws(
  () => verifyDirectorySignature(body, signature(body), { environment: bare, now }),
  (error: unknown) => error instanceof DirectorySyncError && error.status === 503,
);

// A correctly signed request verifies.
assert.equal(verifyDirectorySignature(body, signature(body), { environment, now }), true);

// Every rejection path.
assert.throws(() => verifyDirectorySignature(body, null, { environment, now }), /Missing webhook signature/);
assert.throws(() => verifyDirectorySignature(body, "garbage", { environment, now }), /Malformed webhook signature/);
assert.throws(() => verifyDirectorySignature(body, "t=abc, v1=def", { environment, now }), /Malformed webhook signature/);

// A tampered body invalidates a real signature — the property that matters most.
const header = signature(body);
const tampered = JSON.stringify({ id: "event_1", event: "dsync.user.created", data: { email: "attacker@example.test" } });
assert.throws(() => verifyDirectorySignature(tampered, header, { environment, now }), /does not match/);

// A signature from the wrong secret is rejected.
assert.throws(
  () => verifyDirectorySignature(body, signature(body, now, "wrong-secret"), { environment, now }),
  /does not match/,
);

// Replay protection: a captured request goes stale in both directions.
const stale = new Date(now.getTime() - 10 * 60_000);
assert.throws(
  () => verifyDirectorySignature(body, signature(body, stale), { environment, now }),
  /outside the accepted time window/,
);
const future = new Date(now.getTime() + 10 * 60_000);
assert.throws(
  () => verifyDirectorySignature(body, signature(body, future), { environment, now }),
  /outside the accepted time window/,
);
// Inside the window it still verifies.
assert.equal(
  verifyDirectorySignature(body, signature(body, new Date(now.getTime() - 60_000)), { environment, now }),
  true,
);

// A truncated signature must not pass; length is checked before the constant-time compare.
const truncated = header.replace(/v1=(.{10}).*/, "v1=$1");
assert.throws(() => verifyDirectorySignature(body, truncated, { environment, now }), /does not match/);

// Event mapping.
const parse = (event: string, data: Record<string, unknown>) =>
  directoryEventSchema.parse({ id: "event_1", event, data });

assert.deepEqual(directoryActionFor(parse("dsync.user.created", { email: "New.Person@Example.test" })), {
  kind: "invite",
  email: "new.person@example.test",
  role: "member",
});

// A directory removal suspends rather than deletes, so revoking access never
// destroys the record or its audit trail.
assert.deepEqual(directoryActionFor(parse("dsync.user.deleted", { email: "gone@example.test" })), {
  kind: "suspend",
  email: "gone@example.test",
});
assert.equal(directoryActionFor(parse("dsync.user.updated", { email: "a@example.test", state: "inactive" })).kind, "suspend");
assert.equal(directoryActionFor(parse("dsync.user.updated", { email: "a@example.test", state: "active" })).kind, "reinstate");

// Group mapping is opt-in; without configured groups everyone lands as member.
assert.equal(
  directoryActionFor(parse("dsync.group.user_added", { email: "a@example.test", group: { name: "Engineering" } })).kind,
  "invite",
);
const asAdmin = directoryActionFor(
  parse("dsync.group.user_added", { email: "a@example.test", group: { name: "Fusion Admins" } }),
  { adminGroup: "Fusion Admins" },
);
assert.deepEqual(asAdmin, { kind: "invite", email: "a@example.test", role: "admin" });
const asViewer = directoryActionFor(
  parse("dsync.group.user_added", { email: "a@example.test", group: { name: "Readonly" } }),
  { viewerGroup: "Readonly" },
);
assert.equal(asViewer.kind === "invite" ? asViewer.role : null, "viewer");

// Losing one group is not the same as losing access.
assert.equal(directoryActionFor(parse("dsync.group.user_removed", { email: "a@example.test" })).kind, "ignore");

// The primary address wins when several are present, and a missing address is ignored.
const multiple = directoryActionFor(
  parse("dsync.user.created", { emails: [{ value: "alt@example.test" }, { value: "primary@example.test", primary: true }] }),
);
assert.equal(multiple.kind === "invite" ? multiple.email : null, "primary@example.test");
assert.equal(directoryActionFor(parse("dsync.user.created", { idp_id: "abc" })).kind, "ignore");

// An unknown event type is rejected at the schema boundary rather than guessed at.
assert.equal(directoryEventSchema.safeParse({ id: "e", event: "dsync.unknown", data: {} }).success, false);

// The webhook path must bypass session auth. Routing it through the AuthKit
// redirect would make every delivery a 307 the sender cannot follow, so
// Directory Sync would silently never run — which is exactly what shipped in
// the first 0.17.0 build and was caught against the live deployment.
const proxySource = await readFile(new URL("../src/proxy.ts", import.meta.url), "utf8");
assert.match(proxySource, /signedWebhookPaths/, "the proxy must define a signed-webhook bypass");
assert.match(proxySource, /"\/api\/webhooks\/workos"/, "the WorkOS webhook path must be in that bypass");
assert.match(proxySource, /const pathname = request\.nextUrl\.pathname;/);
const webhookBypass = proxySource.indexOf("if (signedWebhookPaths.has(pathname)) response = NextResponse.next();");
const authkitCheck = proxySource.indexOf("await authkit(request)");
assert.ok(
  webhookBypass >= 0 && authkitCheck > webhookBypass,
  "the bypass must be evaluated before the AuthKit redirect",
);

// A payload can have a valid WorkOS signature and still contain malformed
// JSON. The route must classify that as a bounded 400 response rather than
// allowing JSON.parse to escape as a 500.
const malformedBody = "{{";
assert.throws(
  () => parseDirectoryEventBody(malformedBody),
  (error: unknown) => error instanceof DirectorySyncError && error.status === 400 && /not valid JSON/.test(error.message),
);
assert.throws(
  () => parseDirectoryEventBody(JSON.stringify({ id: "event_1", event: "dsync.unknown", data: {} })),
  (error: unknown) => error instanceof DirectorySyncError && error.status === 400 && /Unrecognized/.test(error.message),
);

delete process.env.FUSION_CONNECTION_SECRET;
console.log("Fusion WorkOS Directory Sync verification and mapping regression passed.");
