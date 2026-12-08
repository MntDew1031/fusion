import assert from "node:assert/strict";
import { createServer } from "node:http";
import { chromium } from "playwright";
import { startBrowserTestProxy } from "./local-test-network.mjs";

const listen = (server) => new Promise((resolve) => server.listen(0, "127.0.0.1", () => {
  resolve("http://127.0.0.1:" + server.address().port);
}));
let deniedHits = 0;
const blocked = createServer((request, response) => {
  deniedHits += 1;
  response.end("unexpected destination");
});
const blockedOrigin = await listen(blocked);
const app = createServer((request, response) => {
  response.writeHead(302, { Location: blockedOrigin + "/fixture-model-status" }).end();
});
const appOrigin = await listen(app);
const denied = [];
const proxy = await startBrowserTestProxy((message) => denied.push(message));
const browser = await chromium.launch();
try {
  const page = await browser.newPage({ proxy: proxy.options(appOrigin) });
  const response = await page.goto(appOrigin);
  assert.equal(response.status(), 403);
  assert.equal(deniedHits, 0);
  assert.ok(denied.some((message) => message.includes(blockedOrigin)));
} finally {
  await browser.close();
  await proxy.close();
  app.close();
  blocked.close();
}
console.log("Chromium redirect was denied before reaching the second loopback port.");
