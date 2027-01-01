/** Synthetic Cloud and Node for the Mac Raven attachment tests. Run from the pinned web checkout. Binds 127.0.0.1 only and runs that checkout's real Account Raven handler over
 * a disposable database. No model, account or external service is contacted, and no content is logged.
 */
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomBytes, randomUUID } from "node:crypto";
import { mkdir, mkdtemp, realpath } from "node:fs/promises";
import * as nodeModule from "node:module";
import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import path from "node:path";
import { pathToFileURL } from "node:url";

const checkout = await realpath(process.cwd());
if (!execFileSync("git", ["rev-parse", "HEAD"], { cwd: checkout, encoding: "utf8" }).startsWith("71c9edca")) throw Error("web_pin_required");
const value = (name: string) => { const at = process.argv.indexOf(name); return at < 0 ? undefined : process.argv[at + 1]; };
const parent = path.resolve(value("--root") ?? "/");
if (parent === "/") throw Error("scratch_root_required");
await mkdir(parent, { recursive: true, mode: 0o700 });
const root = await mkdtemp(path.join(parent, "mac-attach-"));
const port = Number(value("--port") ?? 3417);
const origin = `http://127.0.0.1:${port}`, issuer = "https://fusion-mac-attach-fixture.example.test";
Object.assign(process.env, {
  FUSION_MANAGED_NODES_ENABLED: "1", FUSION_DEVICE_LINK_ENABLED: "1", FUSION_DEVICE_LINK_RAVEN_ENABLED: "1",
  FUSION_ACCOUNT_RAVEN_ENABLED: "1", FUSION_CHAT_SYNC_ENABLED: "true",
  FUSION_CONNECTION_SECRET: "synthetic-mac-attach-fixture-secret-over-32-bytes", FUSION_ENCRYPTION_PREVIOUS_KEYS: "",
});
// Cloud's picture decoder runs inside a Linux-only sandbox. On this Mac the same decoder script runs without
// it, on synthetic pictures only. Nothing in the checkout is changed, and PDFs are not covered here.
const { registerHooks } = nodeModule as typeof nodeModule & {
  registerHooks(hooks: { load(url: string, context: unknown, next: (url: string, context: unknown) => { source?: unknown }): unknown }): { deregister(): void };
};
registerHooks({ load(url, context, next) {
  const result = next(url, context);
  if (!url.endsWith("/account-raven-attachment-process.ts")) return result;
  const source = String(result.source), guard = 'if (process.platform !== "linux") fail("attachment_processor_unavailable");';
  if (!source.includes(guard)) throw Error("decoder_guard_moved");
  return { ...result, source: source.replace(guard, 'if (command[0] !== process.execPath) fail("attachment_processor_unavailable");')
    .replace("const { limits, landlock, launcher } = await ravenSandboxLayers(command, mounts, addressSpace);", "")
    .replace("const args = [...limits, ...landlock, launcher, ...command];", "const args = command.slice(1).filter((item) => item !== \"--jitless\");")
    .replace("spawn(PRLIMIT, args,", "spawn(command[0], args,") };
} });
const load = (name: string) => import(pathToFileURL(path.join(checkout, name)).href);
const { installLocalTestNetworkGuard } = await load("scripts/local-test-network.mjs");
const restoreNetwork = installLocalTestNetworkGuard([port], () => { throw Error("external_network_denied"); });
const [{ NativeAuthStore }, { challengeFor }, { createAccountRavenHandler }, contract, files] = await Promise.all([
  load("src/lib/native-auth/store.ts"), load("src/lib/native-auth/crypto.ts"), load("src/lib/account-raven-http.ts"),
  load("src/lib/account-raven-contract.ts"), load("src/lib/account-raven-attachment-contract.ts")]);
let now = Date.now();
const store = await NativeAuthStore.open({ url: pathToFileURL(path.join(root, "sessions.db")).href, issuer, now: () => now });
const same = async (item: unknown) => item;
const handler = createAccountRavenHandler({ issuer, store, browserOwner: async () => { throw Error("browser_disabled"); },
  validateIdentity: same, authorizeScoped: async () => {}, readContext: async () => ({ chats: [], projects: [], nextOffset: null }),
  attachmentProcessorReady: async () => true });
const proof = () => randomBytes(32).toString("base64url");
const owner = { user: { id: "mac-attach-owner", email: "fixture@example.test", emailVerified: true, firstName: "Synthetic", lastName: "Device" },
  workosSessionId: "fixture", workosSessionExpiresAt: Date.now() + 7_200_000, organizationId: null,
  grant: { kind: "allowlist-user", userId: "mac-attach-owner" } };
async function signIn(client: "macos") {
  const identity = { ...owner, workosSessionId: `fixture-${randomUUID()}` }, verifier = proof();
  const started = await store.start({ protocolVersion: 1, client, state: proof(), codeChallenge: challengeFor(verifier),
    codeChallengeMethod: "S256" });
  const consent = await store.prepareConsent(started.transactionId, identity);
  const callback = new URL(await store.authorize(started.transactionId, consent.nonce, identity, true));
  return store.exchange({ protocolVersion: 1, transactionId: started.transactionId,
    code: callback.searchParams.get("code"), codeVerifier: verifier }, same, true);
}
const second = await signIn("macos"), nodes = store.managedNodes();
const enrollment = await nodes.enrollment.start({ installationId: randomUUID(), name: "Fixture Raven" });
const review = await nodes.enrollment.review(enrollment.user_code, owner);
await nodes.enrollment.decide({ id: review.id, nonce: review.nonce, approve: true }, owner);
now += 5_001;
const grant = await nodes.enrollment.poll(enrollment.device_code, same);
const instanceId = randomUUID(), nodeProof = proof();
const attached = await nodes.attach(grant.node.accessToken, { instanceId, attachmentVersion: 0, attachmentProof: nodeProof });
const ownerId = await store.accountRavenOwner(second.accessToken, same, async () => {});
const enabled = await nodes.mutate(ownerId, { action: "raven", id: grant.node.nodeId, revision: 0, enabled: true });
const agentId = grant.node.nodeId;
let heartbeat = 0;
async function report() {
  now = Math.max(now, Date.now());
  await nodes.exchange(grant.node.accessToken, { instanceId, attachmentVersion: attached.attachmentVersion, attachmentProof: nodeProof,
    sequence: ++heartbeat, version: "fixture", updating: false, raven: true, appliedRevision: enabled.node.revision, appliedUpdate: 0 });
}
async function call(method: string, operation: string, token: string, body?: unknown, worker = false) {
  const response = await handler(new Request(`${issuer}/api/native/v1/account-raven/${operation}`, { method,
    headers: { authorization: `Bearer ${token}`, [files.ACCOUNT_RAVEN_ATTACHMENTS_HEADER]: files.ACCOUNT_RAVEN_ATTACHMENTS_CAPABILITY,
      ...(body === undefined ? {} : { "content-type": "application/json", origin: issuer }),
      ...(worker ? { "x-fusion-node-attachment": nodeProof } : {}),
      ...(operation === "private-register" ? { [contract.ACCOUNT_RAVEN_WORKER_CAPABILITY_HEADER]: contract.ACCOUNT_RAVEN_REVIEWED_RECIPIENT_CAPABILITY } : {}) },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }) }), "native", operation);
  return { status: response.status, body: await response.json() as any };
}
const routes = [["fixture-local", "Fixture Local", "Fixture Compute", "local"], ["fixture-remote", "Fixture Remote", "Example Inference", "remote"]]
  .map(([id, label, provider, locality]) => ({ id, label, provider, locality, destinationId: randomUUID(), routeRevision: randomUUID() }));
let registrationId = "";
async function register(capable: boolean, vision: boolean) {
  await report();
  const plain = routes.map(({ id, label, provider, locality }) => ({ id, label, provider, locality }));
  assert.equal((await call("POST", "register", grant.raven.accessToken, { models: plain, defaultModelId: "fixture-local" }, true)).status, 200);
  registrationId = randomUUID();
  const result = await call("POST", "private-register", grant.raven.accessToken, { registrationId, defaultModelId: "fixture-local",
    models: routes.map((route) => capable ? { ...route, vision } : route),
    ...(capable ? { capabilities: [files.ACCOUNT_RAVEN_ATTACHMENTS_CAPABILITY] } : {}) }, true);
  assert.equal(result.status, 200, `private-register ${result.status}`);
}
await register(true, true);

const standardReply = "A synthetic reply from Raven.";
let nextReply = standardReply, uploadMode: "pass" | "hold" | "fail" | "slow" = "pass", cancelledUploads = 0;
/** Counts and sizes only. */
let observed: { files: number; earlier: number; types: string[]; omitted: number }[] = [];
const send = (response: ServerResponse, status: number, body: unknown) =>
  response.writeHead(status, { "content-type": "application/json", "cache-control": "no-store" }).end(JSON.stringify(body));
async function read(request: IncomingMessage, limit: number) {
  const parts: Buffer[] = []; let size = 0;
  for await (const part of request) {
    // Held uploads also arrive slowly, so the app has progress to report.
    if (uploadMode === "hold") await new Promise((resolve) => setTimeout(resolve, 5));
    size += part.length; if (size > limit) throw Error("fixture_body_limit"); parts.push(Buffer.from(part)); }
  return Buffer.concat(parts);
}
/** The same bytes, too slowly for Cloud's 20 seconds. */
function trickle(bytes: Buffer) {
  let at = 0;
  return new ReadableStream<Uint8Array>({ async pull(controller) {
    if (at >= bytes.length) return controller.close();
    if (at) await new Promise((resolve) => setTimeout(resolve, 1_000));
    controller.enqueue(new Uint8Array(bytes.subarray(at, ++at)));
  } });
}
const server = createServer(async (incoming, outgoing) => {
  try {
    if (incoming.headers.host !== `127.0.0.1:${port}` || incoming.headers.origin) return send(outgoing, 403, { error: "fixture_forbidden" });
    const url = new URL(incoming.url ?? "/", issuer), operation = url.pathname.split("/").at(-1)!;
    if (url.pathname === "/__fixture/health") return send(outgoing, 200, { ready: true, revision: "71c9edca" });
    if (url.pathname === "/__fixture/observed") return send(outgoing, 200, { runs: observed, cancelledUploads });
    if (url.pathname === "/api/native/v1/capabilities") return send(outgoing, 200, { protocolVersion: 1, issuer: origin,
      supportedProtocolVersions: [1], authentication: { method: "browser-pkce-broker", refreshSupported: true },
      capabilities: ["identity.read", "capabilities.read", "session.revoke", "chat-sync-v1", "account-raven-v1", "account-raven-privacy-v1"] });
    if (url.pathname === "/__fixture/session") {
      const session = await signIn("macos");
      return send(outgoing, 200, { sessionId: session.sessionId, accessToken: session.accessToken, ownerId: session.account.ownerId });
    }
    if (url.pathname.startsWith("/__fixture/") && incoming.method === "POST") {
      const input = JSON.parse((await read(incoming, 65_536)).toString() || "{}");
      if (operation === "reset") {
        nextReply = standardReply; uploadMode = "pass"; observed = []; cancelledUploads = 0;
        await register(true, true);
        const page = await call("GET", "thread", second.accessToken);
        const cleared = await call("POST", "thread", second.accessToken, { generation: page.body.generation });
        return send(outgoing, cleared.status, {});
      }
      if (operation === "catalog") { await register(input.capable !== false, input.vision !== false); return send(outgoing, 200, {}); }
      if (operation === "reply") { nextReply = String(input.text); return send(outgoing, 200, {}); }
      if (operation === "uploads") { uploadMode = input.mode; return send(outgoing, 200, {}); }
    }
    if (!url.pathname.startsWith("/api/native/v1/account-raven/")) return send(outgoing, 404, { error: "fixture_route_forbidden" });
    const cancel = new AbortController();
    outgoing.on("close", () => { if (!outgoing.writableFinished) cancel.abort(); });
    const held = operation === "attachments" && uploadMode === "hold";
    if (held) cancel.signal.addEventListener("abort", () => { cancelledUploads++; });
    const bytes = await read(incoming, 11_000_000);
    if (operation === "attachments" && uploadMode === "fail") return send(outgoing, 503, { error: { code: "attachment_processor_unavailable" } });
    if (held) return;
    const web = await handler(new Request(url, { method: incoming.method, headers: incoming.headers as HeadersInit, signal: cancel.signal,
      ...(bytes.length ? { body: operation === "attachments" && uploadMode === "slow" ? trickle(bytes) : new Uint8Array(bytes), duplex: "half" } : {}) } as RequestInit), "native", operation);
    outgoing.writeHead(web.status, Object.fromEntries(web.headers));
    outgoing.flushHeaders();
    if (web.body) {
      const reader = web.body.getReader();
      try { for (;;) { const item = await reader.read(); if (item.done || outgoing.destroyed) break; outgoing.write(item.value); } }
      finally { await reader.cancel().catch(() => {}); }
    }
    outgoing.end();
  } catch (error) {
    if (!outgoing.headersSent) send(outgoing, 500, { error: "fixture_failed" }); else outgoing.destroy();
    process.stderr.write(`Fixture request: ${error instanceof Error ? error.message : "failed"}\n`);
  }
});
await new Promise<void>((resolve, reject) => { server.once("error", reject); server.listen(port, "127.0.0.1", resolve); });
let polling = false;
const handled = new Set<string>();
const poll = setInterval(async () => {
  if (polling) return;
  polling = true;
  try {
    await report();
    const polled = await call("POST", "private-poll", grant.raven.accessToken, { registrationId }, true);
    for (const command of polled.status === 200 ? polled.body.commands ?? [] : []) {
      if (handled.has(command.runId)) continue;
      handled.add(command.runId);
      observed.push({ files: command.attachments?.length ?? 0, earlier: command.priorAttachments?.length ?? 0,
        types: (command.attachments ?? []).map((item: any) => item.type), omitted: command.attachmentsOmitted ?? 0 });
      const event = (sequence: number, type: string, rest: object = {}) => call("POST", "private-event", grant.raven.accessToken,
        { registrationId, dispatchId: command.dispatchId, event: { runId: command.runId, sequence, type, ...rest } }, true)
        .then((result) => assert.equal(result.status, 200, `private-event ${type} ${result.status}`));
      let sequence = 1;
      await event(sequence, "started");
      for (let at = 0; at < nextReply.length; at += 200) await event(++sequence, "reply", { text: nextReply.slice(at, at + 200) });
      await event(++sequence, "finished", { reason: "complete" });
    }
  } catch (error) { process.stderr.write(`Fixture worker: ${error instanceof Error ? error.message : "failed"}\n`); }
  finally { polling = false; }
}, 200);
console.log(`Mac attachment fixture ready at ${origin}`);
process.on("SIGTERM", () => { clearInterval(poll); server.closeAllConnections(); server.close(); void store.close().finally(restoreNetwork); });
