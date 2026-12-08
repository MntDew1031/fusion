import assert from "node:assert/strict";
import { test } from "node:test";
import { createHash, createHmac, randomBytes } from "node:crypto";
import { spawn } from "node:child_process";
import { buildMemoryGalaxy } from "../../../../src/lib/memory-galaxy";
import { buildNativeMemoryGalaxyV2, decodeMemoryGalaxySnapshotV2, parseMemoryGalaxyJSON, BoundedMemoryGalaxyFrameDecoder,
  MEMORY_GALAXY_LIMITS } from "../memory-galaxy";
import { MemoryGalaxyService } from "../memory-galaxy-protocol";
import { NATIVE_RUNTIME_PROTOCOL, NATIVE_RUNTIME_VERSION, NATIVE_RUNTIME_SECRET_ENV, createAuthenticationProof, createAuthenticatedRequestFrame,
  decodeAuthenticatedResponseFrame, deriveSessionKey, type RuntimeOutput } from "../protocol";

const id = "12345678-1234-4234-8234-123456789abc";
const skipped = () => ({ hiddenEntries: 0, nodeModules: 0, symlinks: 0,
  hardLinkedMarkdown: 0, nonMarkdownFiles: 0, unsupportedEntries: 0 });
const content = "[[Two]] and [Two](Two.md)";
const note = { path: "shared/One.md", size: Buffer.byteLength(content), updatedAt: 1 };
const second = { path: "shared/Two.md", size: 5, updatedAt: 2 };
const base = () => ({ version: 2, snapshotId: id, generatedAt: 5, layout: "fusion" as const, skipped: skipped(),
  inventory: [{ ...note }, { ...second }], directories: ["shared"],
  documents: [{ ...note, content }, { ...second, content: "plain" }],
  parse: { eligibleDocuments: 2, parsedDocuments: 2, parsedUTF8Bytes: note.size + second.size, readUTF8Bytes: note.size + second.size,
    omitted: { documentLimit: 0, byteLimit: 0, fileTooLarge: 0, invalidUTF8: 0 } }, parseOmissions: [] as {path: string; reason: string}[] });
const bytes = (value: unknown) => Buffer.from(JSON.stringify(value));

function markdown(documents: { path: string; content: string }[]) {
  const items = documents.map(({ path, content }) => ({ path, size: Buffer.byteLength(content), updatedAt: 1, content }))
    .sort((a, b) => Buffer.compare(Buffer.from(a.path), Buffer.from(b.path)));
  const directories = [...new Set(items.flatMap(item => {
    const parts = item.path.split("/").slice(0, -1);
    return parts.map((_, index) => parts.slice(0, index + 1).join("/"));
  }))].sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));
  const size = items.reduce((total, item) => total + item.size, 0);
  return { version: 2, snapshotId: id, generatedAt: 5, layout: "markdown" as const, skipped: skipped(),
    inventory: items.map(({ path, size, updatedAt }) => ({ path, size, updatedAt })), directories, documents: items,
    parse: { eligibleDocuments: items.length, parsedDocuments: items.length, parsedUTF8Bytes: size, readUTF8Bytes: size,
      omitted: { documentLimit: 0, byteLimit: 0, fileTooLarge: 0, invalidUTF8: 0 } }, parseOmissions: [] as {path: string; reason: string}[] };
}

test("V2 preserves Fusion physical inventory and reference", () => {
  const result = buildNativeMemoryGalaxyV2(decodeMemoryGalaxySnapshotV2(bytes(base())));
  assert.deepEqual(result.nodes.map(node => node.path).sort(), ["shared", "shared/One.md", "shared/Two.md"]);
  assert.equal(result.edges.filter(edge => edge.kind === "reference").length, 1);
  assert.equal(result.layout, "fusion");
  assert.equal(result.status, "complete");
});

test("Fusion snapshots include all vault text types and use web references", () => {
  const documents = [
    { path: "shared/Index.md", content: "[Data](Data.json)" },
    { path: "shared/Data.json", content: "{}" },
    { path: "shared/Readme.txt", content: "plain" },
    { path: "shared/Settings.yaml", content: "a: true" },
    { path: "shared/Short.yml", content: "b: true" },
  ];
  const ordinary = markdown(documents);
  assert.throws(() => decodeMemoryGalaxySnapshotV2(bytes(ordinary)), /invalidSnapshot/);
  const mixed = decodeMemoryGalaxySnapshotV2(bytes({ ...ordinary, layout: "fusion" }));
  const native = buildNativeMemoryGalaxyV2(mixed);
  const web = buildMemoryGalaxy({ ...mixed, workspaces: [] });
  assert.deepEqual(native.nodes.filter(node => node.kind === "note").map(node => node.path).sort(),
    documents.map(item => item.path).sort());
  const references = web.edges.filter(edge => edge.kind === "reference");
  assert.equal(references.length, 1);
  assert.deepEqual(native.edges.filter(edge => edge.kind === "reference"), references);
});

test("ordinary Markdown has physical folders, root notes, exact paths and unresolved ambiguity", () => {
  const snapshot = markdown([
    { path: "Root.md", content: "[[Name]] [[folder/Name|alias]] [[folder/Space%20Name#Heading]] ![[Embed]] [relative](folder/Name.md) [[Same]] [[missing]]" },
    { path: "folder/Name.md", content: "plain" }, { path: "other/Name.md", content: "plain" },
    { path: "folder/Space Name.md", content: "plain" }, { path: "Embed.md", content: "plain" },
    { path: "a/Same.md", content: "plain" }, { path: "b/Same.md", content: "plain" },
  ]);
  const result = buildNativeMemoryGalaxyV2(decodeMemoryGalaxySnapshotV2(bytes(snapshot)));
  const references = result.edges.filter(edge => edge.kind === "reference");
  assert.equal(references.length, 3);
  assert.equal(result.unresolvedLinks, 3); // ambiguous Name/Same and missing
  assert.equal(result.nodes.find(node => node.path === "Root.md")?.parentId, undefined);
  assert.equal(result.nodes.filter(node => node.kind === "folder").length, 4);
  assert(result.nodes.every(node => node.scope === "vault"));
});

test("native resolution ignores external and attachments and refuses root escape", () => {
  const snapshot = markdown([{ path: "Root.md", content: "[[https://site/Root]] [x](https://site/Root.md) [[image.png]] [[../Root]]" }]);
  const result = buildNativeMemoryGalaxyV2(decodeMemoryGalaxySnapshotV2(bytes(snapshot)));
  assert.equal(result.edges.filter(edge => edge.kind === "reference").length, 0);
  assert.equal(result.unresolvedLinks, 1);
});

test("native references retain composed and decomposed UTF8 path identity", () => {
  const snapshot = markdown([
    { path: "Home.md", content: "[[Café]] [[Cafe\u0301]]" },
    { path: "Café.md", content: "" },
    { path: "Cafe\u0301.md", content: "" },
  ]);
  const result = buildNativeMemoryGalaxyV2(decodeMemoryGalaxySnapshotV2(bytes(snapshot)));
  assert.deepEqual(result.edges.filter(edge => edge.kind === "reference").map(edge => edge.target).sort(),
    ["note:Cafe\u0301.md", "note:Café.md"].sort());
});

test("native normalization fallback resolves macOS decomposed names without changing identities", () => {
  const snapshot = markdown([
    { path: "Home.md", content: "[[Note]] [[Note|alias]] [[Note#Heading]] [[Notes/Note]] ![[Embed]] [space](Notes/Space%20Name.md) [[Café]] [[dup]]" },
    { path: "Notes/Note.md", content: "[Home](../Home.md)" },
    { path: "Notes/Space Name.md", content: "" }, { path: "Notes/Embed.md", content: "" },
    { path: "Notes/Cafe\u0301.md", content: "" },
    { path: "Other/dup.md", content: "" }, { path: "More/dup.md", content: "" },
  ]);
  const result = buildNativeMemoryGalaxyV2(decodeMemoryGalaxySnapshotV2(bytes(snapshot)));
  assert.equal(result.edges.filter(edge => edge.kind === "reference").length, 5);
  assert.equal(result.unresolvedLinks, 1);
  assert(result.edges.some(edge => edge.kind === "reference" && edge.target === "note:Notes/Cafe\u0301.md"));
  assert(!result.nodes.some(node => node.id === "note:Notes/Café.md"));
});

test("native normalization fallback refuses ambiguous names and preserves exact path precedence", () => {
  const snapshot = markdown([
    { path: "Home.md", content: "[[CAFÉ]] [[first/Café]] [[second/Café]]" },
    { path: "first/Café.md", content: "" }, { path: "second/Cafe\u0301.md", content: "" },
  ]);
  const result = buildNativeMemoryGalaxyV2(decodeMemoryGalaxySnapshotV2(bytes(snapshot)));
  assert.equal(result.unresolvedLinks, 1);
  assert.deepEqual(result.edges.filter(edge => edge.kind === "reference").map(edge => edge.target).sort(),
    ["note:first/Café.md", "note:second/Cafe\u0301.md"].sort());
});

test("ordinary reference syntax keeps wiki-first matches, malformed recovery and URL spaces", () => {
  const snapshot = markdown([
    { path: "Home.md", content: "[[A|alias]] [[A#Heading]] ![[Embed]] [[outer[[A]] [[bad] [[A]] [[A]][[Embed]] [[|alias]] [[ ]] [[A\n]] [A](A.md) [space](Dir/Space%20Name.md) [bad] [A](A.md) [line\nbreak](A.md) [](A.md) [x]() [broken](unterminated [[Café]]" },
    { path: "A.md", content: "" }, { path: "Embed.md", content: "" },
    { path: "Dir/Space Name.md", content: "" }, { path: "Cafe\u0301.md", content: "" },
  ]);
  const result = buildNativeMemoryGalaxyV2(decodeMemoryGalaxySnapshotV2(bytes(snapshot)));
  assert.deepEqual(result.edges.filter(edge => edge.kind === "reference").map(edge => edge.target),
    ["note:A.md", "note:Embed.md", "note:Cafe\u0301.md", "note:Dir/Space Name.md"]);
  assert.equal(result.unresolvedLinks, 1);
});

test("web excerpts remain default and the shared native option omits their calculation", () => {
  const input = {
    inventory: [{ path: "shared/A.md", size: 27, updatedAt: 1 }, { path: "shared/B.md", size: 0, updatedAt: 1 }],
    directories: ["shared"], workspaces: [],
    documents: [{ path: "shared/A.md", size: 27, updatedAt: 1, content: "# Heading\n[[B]] ordinary body" }],
  };
  const web = buildMemoryGalaxy(input);
  const omitted = buildMemoryGalaxy({ ...input, omitExcerpts: true });
  assert.equal(web.nodes.find(node => node.path === "shared/A.md")?.excerpt, "Heading [[B]] ordinary body");
  assert.equal(omitted.nodes.find(node => node.path === "shared/A.md")?.excerpt, undefined);
  assert.deepEqual(omitted.edges, web.edges);
});

test("partial keeps oversized and invalid UTF8 notes in complete inventory", () => {
  const snapshot = markdown([{ path: "Good.md", content: "ok" }, { path: "Bad.md", content: "" }, { path: "Huge.md", content: "" }]);
  snapshot.inventory.find(item => item.path === "Bad.md")!.size = 4;
  snapshot.inventory.find(item => item.path === "Huge.md")!.size = 2_097_153;
  snapshot.documents = snapshot.documents.filter(item => item.path === "Good.md");
  snapshot.parse = { eligibleDocuments: 3, parsedDocuments: 1, parsedUTF8Bytes: 2, readUTF8Bytes: 6,
    omitted: { documentLimit: 0, byteLimit: 0, fileTooLarge: 1, invalidUTF8: 1 } };
  snapshot.parseOmissions = [{ path: "Bad.md", reason: "invalidUTF8" }, { path: "Huge.md", reason: "fileTooLarge" }];
  const result = buildNativeMemoryGalaxyV2(decodeMemoryGalaxySnapshotV2(bytes(snapshot)));
  assert.equal(result.status, "partial");
  assert.equal(result.noteCount, 3);
});

test("V2 rejects hidden paths, omitted prefixes, mismatched bodies and phantom parents", () => {
  for (const change of [
    { inventory: [{ ...note, path: ".hidden/One.md" }, second] },
    { documents: [{ ...note, content: "short" }, { ...second, content: "plain" }] },
    { parse: { ...base().parse, parsedDocuments: 1 } },
    { directories: [] },
    { parse: { ...base().parse, omitted: { ...base().parse.omitted, documentLimit: 1 } } },
  ]) assert.throws(() => decodeMemoryGalaxySnapshotV2(bytes({ ...base(), ...change })));
  assert.throws(() => decodeMemoryGalaxySnapshotV2(bytes({ ...base(), version: 1 })));
});

test("native caps cover 10000 notes, 32768 nodes and 128 MiB input", () => {
  const inventory = Array.from({ length: 10_000 }, (_, index) => ({ path: `n${String(index).padStart(5, "0")}.md`, size: 0, updatedAt: 0 }));
  const snapshot = { ...base(), layout: "markdown", inventory, directories: [], documents: inventory.map(item => ({ ...item, content: "" })),
    parse: { eligibleDocuments: 10_000, parsedDocuments: 10_000, parsedUTF8Bytes: 0, readUTF8Bytes: 0,
      omitted: { documentLimit: 0, byteLimit: 0, fileTooLarge: 0, invalidUTF8: 0 } } };
  assert.equal(decodeMemoryGalaxySnapshotV2(bytes(snapshot)).inventory.length, 10_000);
  assert.throws(() => decodeMemoryGalaxySnapshotV2(bytes({ ...snapshot, inventory: [...inventory, { path: "z.md", size: 0, updatedAt: 0 }] })), { message: "tooLarge" });
  assert.throws(() => decodeMemoryGalaxySnapshotV2(bytes({ ...base(), directories: Array(32_769).fill("x") })), { message: "tooLarge" });
  assert.throws(() => decodeMemoryGalaxySnapshotV2(bytes({ ...base(), parse: { ...base().parse, readUTF8Bytes: 67_108_865 } })), { message: "tooLarge" });
  assert.throws(() => decodeMemoryGalaxySnapshotV2(Buffer.alloc(134_217_729)), { message: "tooLarge" });
});

test("raw JSON preflight rejects duplicates, invalid UTF8 and depth overflow", () => {
  for (const raw of ['{"path":1,"\\u0070ath":2}', '{"x":{"a":1,"a":2}}', '{"é":1,"e\\u0301":2}', '['.repeat(17) + ']'.repeat(17)])
    assert.throws(() => parseMemoryGalaxyJSON(Buffer.from(raw)));
  assert.throws(() => parseMemoryGalaxyJSON(Buffer.from([0xff])));
});

test("binary framing bounds length before collecting body", () => {
  const decoder = new BoundedMemoryGalaxyFrameDecoder(16);
  assert.deepEqual(decoder.feed(Buffer.from([0, 0, 0, 3, 0x7b, 0x7d, 0x20])), [Buffer.from("{} ")]);
  assert.throws(() => decoder.feed(Buffer.from([0, 0, 0, 17])));
});

function serviceHarness(generate?: ConstructorParameters<typeof MemoryGalaxyService>[2]) {
  const secret = randomBytes(32);
  const outputs: RuntimeOutput[] = [];
  const service = new MemoryGalaxyService(secret, output => { outputs.push(output); }, generate);
  service.start();
  const nonce = randomBytes(32).toString("base64url");
  const childNonce = String(outputs[0]?.childNonce);
  service.receive(bytes({ protocol: NATIVE_RUNTIME_PROTOCOL, version: NATIVE_RUNTIME_VERSION, type: "authenticate",
    requestId: "auth", clientNonce: nonce, proof: createAuthenticationProof(secret, "auth", childNonce, nonce) }));
  const key = deriveSessionKey(secret, childNonce, nonce);
  const sessionId = String(outputs[1]?.sessionId);
  const payloads = () => outputs.filter(output => output.type === "response")
    .map(output => decodeAuthenticatedResponseFrame(key, sessionId, output).payload);
  let sequence = 0;
  const send = (payload: Record<string, unknown>) => service.receive(bytes(createAuthenticatedRequestFrame(key, sessionId, ++sequence, payload)));
  const sendRaw = (raw: string) => {
    const encoded = Buffer.from(raw).toString("base64url");
    const current = ++sequence;
    service.receive(bytes({ protocol: NATIVE_RUNTIME_PROTOCOL, version: NATIVE_RUNTIME_VERSION, type: "request",
      sessionId, sequence: current, payload: encoded,
      mac: createHmac("sha256", key).update(`${NATIVE_RUNTIME_PROTOCOL}|${NATIVE_RUNTIME_VERSION}|request|${sessionId}|${current}|${encoded}`).digest("base64url") }));
  };
  return { service, outputs, payloads, send, sendRaw };
}

test("service accepts exactly 4096 input chunks and rejects one more", () => {
  assert.equal(MEMORY_GALAXY_LIMITS.inputChunks, 4_096);
  assert.equal(MEMORY_GALAXY_LIMITS.outputChunks, 683);
  const accepted = serviceHarness();
  accepted.send({ type: "memory-galaxy-begin", requestId: "begin", operationId: id, version: 2,
    byteLength: 134_217_728, chunkCount: 4_096, sha256: "0".repeat(64) });
  assert.equal(accepted.payloads().at(-1)?.type, "memory-galaxy-ack");
  accepted.service.close();
  const rejected = serviceHarness();
  rejected.send({ type: "memory-galaxy-begin", requestId: "begin", operationId: id, version: 2,
    byteLength: 134_217_729, chunkCount: 4_097, sha256: "0".repeat(64) });
  assert.equal(rejected.payloads().at(-1)?.code, "invalid-request");
  rejected.service.close();
});

test("service advertises exact narrow capabilities and transfers a complete bounded graph", async () => {
  const harness = serviceHarness();
  assert.deepEqual(harness.payloads()[0]?.capabilities, { generate: false, cancel: true, tools: false,
    filesystem: false, memoryGalaxy: { version: 2 } });
  const input = bytes(base());
  const sha256 = createHash("sha256").update(input).digest("hex");
  harness.send({ type: "memory-galaxy-begin", requestId: "begin", operationId: id, version: 2,
    byteLength: input.length, sha256, chunkCount: 1 });
  harness.send({ type: "memory-galaxy-chunk", requestId: "chunk", operationId: id, version: 2,
    index: 0, data: input.toString("base64") });
  harness.send({ type: "memory-galaxy-build", requestId: "build", operationId: id, version: 2 });
  await new Promise(resolve => setImmediate(resolve));
  const ready = harness.payloads().find(payload => payload.type === "memory-galaxy-ready");
  assert(ready);
  harness.send({ type: "memory-galaxy-read", requestId: "read", operationId: id, version: 2, index: 0 });
  const data = harness.payloads().find(payload => payload.type === "memory-galaxy-data");
  assert(data);
  assert.equal(data.last, true);
  assert.equal(JSON.parse(Buffer.from(String(data.data), "base64").toString()).noteCount, 2);
  harness.send({ type: "memory-galaxy-release", requestId: "release", operationId: id, version: 2 });
  assert.equal(harness.payloads().at(-1)?.type, "memory-galaxy-released");
  harness.service.close();
});

test("service rejects noncontiguous chunks and chat generation before provider loading", () => {
  const harness = serviceHarness();
  harness.send({ type: "generate", requestId: "generate", prompt: "x", provider: {} });
  assert.equal(harness.payloads().at(-1)?.type, "failure");
  assert.equal(harness.service.isRejected, true);
  harness.service.close();
  const other = serviceHarness();
  other.send({ type: "memory-galaxy-begin", requestId: "begin", operationId: id, version: 2,
    byteLength: 3, sha256: "0".repeat(64), chunkCount: 1 });
  other.send({ type: "memory-galaxy-chunk", requestId: "skip", operationId: id, version: 2, index: 1, data: "e30=" });
  assert.deepEqual(other.payloads().at(-1), { type: "memory-galaxy-failure", requestId: "skip", operationId: id,
    version: 2, code: "invalidSnapshot" });
  other.service.close();
});

test("service rejects workspace and browser execution messages", () => {
  for (const type of ["tool-result", "browser-tool-result", "tool-approval", "tool-execution"]) {
    const harness = serviceHarness();
    harness.send({ type, requestId: "forbidden", callId: "x", grantId: "x", success: true, output: "x" });
    assert.equal(harness.payloads().at(-1)?.code, "invalid-request");
    assert.equal(harness.service.isRejected, true);
    harness.service.close();
  }
});

test("cancel of the begin request suppresses late graph publication", async () => {
  let finish!: (value: unknown) => void;
  const delayed = new Promise<unknown>(resolve => { finish = resolve; });
  const harness = serviceHarness(() => delayed);
  const input = bytes(base());
  harness.send({ type: "memory-galaxy-begin", requestId: "begin", operationId: id, version: 2,
    byteLength: input.length, sha256: createHash("sha256").update(input).digest("hex"), chunkCount: 1 });
  harness.send({ type: "memory-galaxy-chunk", requestId: "chunk", operationId: id, version: 2, index: 0, data: input.toString("base64") });
  harness.send({ type: "memory-galaxy-build", requestId: "build", operationId: id, version: 2 });
  await new Promise(resolve => setImmediate(resolve));
  harness.send({ type: "cancel", requestId: "cancel", targetRequestId: "begin" });
  assert.equal(harness.payloads().at(-1)?.accepted, true);
  finish(buildNativeMemoryGalaxyV2(decodeMemoryGalaxySnapshotV2(input)));
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(harness.payloads().some(payload => payload.type === "memory-galaxy-ready"), false);
  harness.service.close();
});

test("authenticated decoded payload rejects escaped duplicate keys before object parsing", () => {
  const harness = serviceHarness();
  harness.sendRaw('{"type":"ping","requestId":"one","\\u0072equestId":"two"}');
  assert.equal(harness.payloads().at(-1)?.code, "invalid-request");
  assert.equal(harness.service.isRejected, true);
  harness.service.close();
});

test("authenticated outer envelope rejects duplicate keys before MAC processing", () => {
  const harness = serviceHarness();
  const frame = createAuthenticatedRequestFrame(randomBytes(32), "bad-session", 1, { type: "ping", requestId: "ping" });
  harness.service.receive(Buffer.from(JSON.stringify(frame).replace('"sequence":1,', '"sequence":1,"sequence":1,')));
  assert.equal(harness.payloads().at(-1)?.code, "invalid-request");
  assert.equal(harness.service.isRejected, true);
  harness.service.close();
});

test("501-note inventory and all 501 parsed bodies cross chunked service transport", async () => {
  const inventory = Array.from({ length: 501 }, (_, index) => ({ path: `shared/n${String(index).padStart(3, "0")}.md`, size: 0, updatedAt: 0 }));
  const snapshot = { version: 2, snapshotId: id, generatedAt: 0, layout: "fusion", skipped: skipped(), inventory, directories: ["shared"],
    documents: inventory.map(note => ({ ...note, content: "" })),
    parse: { eligibleDocuments: 501, parsedDocuments: 501, parsedUTF8Bytes: 0, readUTF8Bytes: 0,
      omitted: { documentLimit: 0, byteLimit: 0, fileTooLarge: 0, invalidUTF8: 0 } },
    parseOmissions: [] };
  const input = bytes(snapshot);
  const harness = serviceHarness();
  const chunkSize = 32_768;
  const chunks = Array.from({ length: Math.ceil(input.length / chunkSize) }, (_, index) => input.subarray(index * chunkSize, (index + 1) * chunkSize));
  harness.send({ type: "memory-galaxy-begin", requestId: "begin", operationId: id, version: 2,
    byteLength: input.length, sha256: createHash("sha256").update(input).digest("hex"), chunkCount: chunks.length });
  for (const [index, data] of chunks.entries()) harness.send({ type: "memory-galaxy-chunk", requestId: `chunk_${index}`,
    operationId: id, version: 2, index, data: data.toString("base64") });
  harness.send({ type: "memory-galaxy-build", requestId: "build", operationId: id, version: 2 });
  await new Promise(resolve => setImmediate(resolve));
  const ready = harness.payloads().find(payload => payload.type === "memory-galaxy-ready");
  assert(ready);
  const output = [];
  for (let index = 0; index < Number(ready.chunkCount); index++) {
    harness.send({ type: "memory-galaxy-read", requestId: `read_${index}`, operationId: id, version: 2, index });
    const data = harness.payloads().at(-1);
    assert.equal(data?.type, "memory-galaxy-data");
    assert.equal(data.last, index === Number(ready.chunkCount) - 1);
    output.push(Buffer.from(String(data.data), "base64"));
  }
  const result = JSON.parse(Buffer.concat(output).toString());
  assert.equal(result.noteCount, 501);
  assert.equal(result.nodes.length, 502);
  assert.equal(result.status, "complete");
  assert.equal(result.parse.parsedDocuments, 501);
  harness.service.close();
});

test("CLI service mode exchanges authenticated envelopes as four-byte binary frames", async () => {
  const secret = randomBytes(32);
  const providerGuard = `import { registerHooks } from "node:module"; registerHooks({ resolve(specifier, context, next) {
    if (specifier.includes("mastra-engine")) throw new Error("provider import forbidden in Galaxy service");
    return next(specifier, context); } });`;
  const child = spawn(process.execPath, ["--disable-warning=MODULE_TYPELESS_PACKAGE_JSON", "--experimental-strip-types",
    "--import=./scripts/register-ts-test-loader.mjs", `--import=data:text/javascript;base64,${Buffer.from(providerGuard).toString("base64")}`,
    "apps/macos/Runtime/cli.ts", "--memory-galaxy-service"],
  { cwd: new URL("../../../../", import.meta.url).pathname, env: { ...process.env, [NATIVE_RUNTIME_SECRET_ENV]: secret.toString("base64url") }, stdio: ["pipe", "pipe", "pipe"] });
  const decoder = new BoundedMemoryGalaxyFrameDecoder(262_144);
  const outputs: Record<string, unknown>[] = [];
  child.stdout.on("data", data => { for (const frame of decoder.feed(data)) outputs.push(JSON.parse(frame.toString())); });
  const wait = async (length: number) => {
    const deadline = Date.now() + 2_000;
    while (outputs.length < length && Date.now() < deadline) await new Promise(resolve => setTimeout(resolve, 5));
    assert(outputs.length >= length, "child did not return a binary service frame");
  };
  const send = (value: unknown) => {
    const payload = bytes(value);
    const frame = Buffer.alloc(4 + payload.length);
    frame.writeUInt32BE(payload.length);
    payload.copy(frame, 4);
    child.stdin.write(frame);
  };
  try {
    await wait(1);
    assert.equal(outputs[0]?.type, "challenge");
    const nonce = randomBytes(32).toString("base64url");
    send({ protocol: NATIVE_RUNTIME_PROTOCOL, version: NATIVE_RUNTIME_VERSION, type: "authenticate",
      requestId: "auth", clientNonce: nonce,
      proof: createAuthenticationProof(secret, "auth", String(outputs[0]?.childNonce), nonce) });
    await wait(2);
    const key = deriveSessionKey(secret, String(outputs[0]?.childNonce), nonce);
    const ready = decodeAuthenticatedResponseFrame(key, String(outputs[1]?.sessionId), outputs[1]);
    assert.equal(ready.payload.type, "ready");
    assert.deepEqual(ready.payload.capabilities, { generate: false, cancel: true, tools: false,
      filesystem: false, memoryGalaxy: { version: 2 } });
    send(createAuthenticatedRequestFrame(key, String(outputs[1]?.sessionId), 1,
      { type: "generate", requestId: "blocked", prompt: "x", provider: { apiKey: "never-used" } }));
    await wait(3);
    const failure = decodeAuthenticatedResponseFrame(key, String(outputs[1]?.sessionId), outputs[2]);
    assert.equal(failure.payload.code, "invalid-request");
  } finally {
    child.stdin.end();
    if (child.exitCode === null && child.signalCode === null) await new Promise(resolve => child.once("exit", resolve));
  }
});
