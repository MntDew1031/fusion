import assert from "node:assert/strict";
import { createServer, get } from "node:http";
import { fixtureModel, installLocalTestNetworkGuard, startModelStatusFixture } from "./local-test-network.mjs";

const denied = [];
const model = await startModelStatusFixture((message) => denied.push(message));
let received = 0;
const blocked = createServer((_request, response) => {
  received += 1;
  response.end();
});
await new Promise((resolve) => blocked.listen(0, "127.0.0.1", resolve));
const blockedOrigin = `http://127.0.0.1:${blocked.address().port}`;
const restore = installLocalTestNetworkGuard([model.port], (message) => denied.push(message));
try {
  const response = await fetch(`http://127.0.0.1:${model.port}/v1/models`);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { data: [{ id: fixtureModel }] });
  await assert.rejects(() => fetch(blockedOrigin), /fetch failed/);
  assert.throws(() => get(blockedOrigin), /Blocked outbound TCP connection/);
  assert.equal(received, 0, "The unapproved loopback socket must not receive a request.");
  assert.equal(denied.length, 2);
  const chat = await fetch(`http://127.0.0.1:${model.port}/v1/chat/completions`, { method: "POST" });
  assert.equal(chat.status, 405);
  assert.equal(denied.length, 3);
} finally {
  restore();
  await model.close();
  await new Promise((resolve) => blocked.close(resolve));
}
console.log("Local test network guard passed: fake model status, pre-connect rejection for fetch and http, and refusal of model sends.");
