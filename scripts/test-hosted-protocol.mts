import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { createRequire } from "node:module";
import { createUIMessageStreamResponse, DefaultChatTransport, type UIMessageChunk } from "ai";
import { hostedChatResponse, hostedEventResponse, hostedHandshake, hostedProtocolRefusal } from "../src/lib/hosted-protocol";

const require = createRequire(import.meta.url);
const sdkRequire = createRequire(require.resolve("@modelcontextprotocol/sdk/validation/ajv"));
const Ajv = sdkRequire("ajv/dist/2020");
const schema = JSON.parse(await readFile(new URL("../docs/hosted-protocol-v1.schema.json", import.meta.url), "utf8"));
const fixtures = JSON.parse(await readFile(new URL("../tests/fixtures/hosted-protocol-v1.json", import.meta.url), "utf8")) as {
  handshake: ReturnType<typeof hostedHandshake>;
  refusals: { requestedProtocol: number; response: object }[];
  events: { protocol: number; type: string; seq: number; id: string; payload: Record<string, unknown> }[];
};
const validate = new Ajv({ strict: false }).compile(schema);
function assertContract(value: unknown) {
  assert.ok(validate(value), JSON.stringify(validate.errors));
}

function fixtureStream<T>(chunks: readonly T[]) {
  return new ReadableStream<T>({
    start(controller) {
      for (const part of chunks) controller.enqueue(part);
      controller.close();
    },
  });
}

async function events(response: Response) {
  const frames = (await response.text()).split("\n\n").filter(Boolean);
  return frames.map((frame) => {
    assert.match(frame, /^data: \{/);
    return JSON.parse(frame.slice(6)) as (typeof fixtures.events)[number];
  });
}

const req = (protocol?: string) => new Request("https://fusion.example/api/chat", {
  headers: protocol === undefined ? undefined : { "X-Fusion-Hosted-Protocol": protocol },
});
const prev = { version: process.env.FUSION_RELEASE_VERSION, workspace: process.env.FUSION_WEB_CODE_WORKSPACE };
try {
  process.env.FUSION_RELEASE_VERSION = "0.19.10";
  delete process.env.FUSION_WEB_CODE_WORKSPACE;
  assertContract(fixtures.handshake);
  assert.deepEqual(hostedHandshake(), fixtures.handshake);
  process.env.FUSION_WEB_CODE_WORKSPACE = "true";
  assertContract(hostedHandshake());
  assert.deepEqual(hostedHandshake().capabilities.slice(2), ["hosted-checkpoints", "hosted-workspace-enabled"]);
  process.env.FUSION_RELEASE_VERSION = "https://internal.example";
  assert.equal(hostedHandshake().serverVersion, "development");
} finally {
  if (prev.version === undefined) delete process.env.FUSION_RELEASE_VERSION;
  else process.env.FUSION_RELEASE_VERSION = prev.version;
  if (prev.workspace === undefined) delete process.env.FUSION_WEB_CODE_WORKSPACE;
  else process.env.FUSION_WEB_CODE_WORKSPACE = prev.workspace;
}

assert.equal(hostedProtocolRefusal(req()), undefined);
assert.equal(hostedProtocolRefusal(req("1")), undefined);
assert.deepEqual(fixtures.refusals.map(({ requestedProtocol }) => requestedProtocol), [0, 2]);
for (const { requestedProtocol, response } of fixtures.refusals) {
  assertContract(response);
  const actual = hostedProtocolRefusal(req(String(requestedProtocol)));
  assert.equal(actual?.status, 426);
  assert.match(actual.headers.get("content-type") ?? "", /^application\/json/);
  assert.deepEqual(await actual.json(), response);
}
for (const malformed of ["", "1.0", "1, 1", "future", "999999999999999999999"]) {
  assert.equal(hostedProtocolRefusal(req(malformed))?.status, 426);
}

const fixtureTypes = fixtures.events.map(({ type }) => type).sort();
assert.deepEqual(fixtureTypes, [...schema.$defs.event.properties.type.enum].sort());
for (const event of fixtures.events) assertContract(event);
const source = fixtures.events.map(({ type, payload }) => ({
  ...payload,
  type: type === "data" ? String(payload.partType) : type === "unsupported" ? String(payload.originalType) : type,
  providerMetadata: { fixture: { ignored: true } },
  futureField: "drop this field",
}));
const eventResponse = hostedEventResponse(fixtureStream(source));
assert.equal(eventResponse.headers.get("X-Fusion-Hosted-Protocol"), "1");
assert.equal(eventResponse.headers.get("X-Vercel-AI-UI-Message-Stream"), null);
const actualEvents = await events(eventResponse);
assert.equal(actualEvents.length, fixtures.events.length);
const streamId = actualEvents[0].id.split(":")[0];
for (const [index, event] of actualEvents.entries()) {
  assertContract(event);
  const expected = { ...fixtures.events[index], id: `${streamId}:${index + 1}` };
  assert.deepEqual(event, expected);
}
assertContract({ ...actualEvents[0], futureField: true, payload: { newField: 1 } });
assert.equal(validate({ ...actualEvents[0], type: "raw-future-event" }), false);
assert.equal(validate({ ...actualEvents[0], seq: 0 }), false);
const nullable = await events(hostedEventResponse(fixtureStream([
  { type: "message-metadata", messageMetadata: undefined },
  { type: "tool-input-available", toolCallId: "fixture-tool", toolName: "example", input: undefined },
  { type: "tool-output-available", toolCallId: "fixture-tool", output: undefined },
  { type: "data-fixture", data: undefined },
])));
for (const event of nullable) assertContract(event);
assert.deepEqual(nullable.map(({ payload }) => payload), [
  { messageMetadata: null }, { toolCallId: "fixture-tool", toolName: "example", input: null },
  { toolCallId: "fixture-tool", output: null }, { partType: "data-fixture", data: null }, {},
]);
assert.equal(nullable.at(-1)?.type, "finish", "a clean source EOF without a terminal event emits finish");

const legacy: UIMessageChunk[] = [
  { type: "start", messageId: "fixture-message" },
  { type: "text-start", id: "fixture-part" },
  { type: "text-delta", id: "fixture-part", delta: "Legacy chat still streams." },
  { type: "text-end", id: "fixture-part" },
  { type: "finish", finishReason: "stop" },
];
const existing = createUIMessageStreamResponse({ stream: fixtureStream(legacy) });
const unchanged = hostedChatResponse(req(), { stream: fixtureStream(legacy) });
assert.deepEqual([...unchanged.headers], [...existing.headers]);
assert.equal(await unchanged.text(), await existing.text());
const transport = new DefaultChatTransport({
  api: "https://fusion.example/api/chat",
  fetch: async () => hostedChatResponse(req(), { stream: fixtureStream(legacy) }),
});
const currentWeb = await transport.sendMessages({
  trigger: "submit-message", chatId: "fixture", messageId: undefined, messages: [], abortSignal: undefined,
});
const decoded: UIMessageChunk[] = [];
const reader = currentWeb.getReader();
for (let chunk = await reader.read(); !chunk.done; chunk = await reader.read()) decoded.push(chunk.value);
assert.deepEqual(decoded, legacy);

let detached: Promise<string> | undefined;
const wrapped = hostedChatResponse(req("1"), {
  stream: fixtureStream(legacy),
  consumeSseStream({ stream }) {
    detached = new Response(stream.pipeThrough(new TextEncoderStream())).text();
  },
});
assert.deepEqual((await events(wrapped)).map(({ type }) => type), legacy.map(({ type }) => type));
assert.equal(await detached, await createUIMessageStreamResponse({ stream: fixtureStream(legacy) }).text());

const failed = hostedEventResponse(fixtureStream([{ type: "text-delta", id: "synthetic", delta: 1n }]));
const [failure] = await events(failed);
assertContract(failure);
assert.equal(failure.type, "error");
assert.equal(failure.seq, 1);
let cancellation: unknown;
const cancellable = hostedEventResponse(new ReadableStream<{ type: string }>({
  cancel(reason) { cancellation = reason; },
}));
await cancellable.body?.cancel("test cancellation");
assert.equal(cancellation, "test cancellation");
console.log(`Hosted v1 handshake and refusals, ${fixtureTypes.length} event fixtures, cancellation, history drain and current web decoder passed.`);
