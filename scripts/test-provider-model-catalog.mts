import assert from "node:assert/strict";
import { once } from "node:events";
import { createServer } from "node:http";
import { gzipSync } from "node:zlib";
import { test } from "node:test";
import { getProviderModelCatalog } from "../src/lib/provider-model-catalog";
import { installLocalTestNetworkGuard } from "./local-test-network.mjs";

test("owner-scoped provider catalog loads, refreshes and refuses unsafe responses", async (t) => {
  const key = "fixture-provider-catalog-secret";
  let mode = "good";
  let listReads = 0;
  let infoReads = 0;
  let redirectReads = 0;
  const heldStarted = Promise.withResolvers<void>();
  const releaseHeld = Promise.withResolvers<void>();
  const fake = createServer((request, response) => {
    const json = (status: number, body: unknown) => {
      response.writeHead(status, { "Content-Type": "application/json" });
      response.end(JSON.stringify(body));
    };
    if (request.headers.authorization !== `Bearer ${key}`) return json(401, {});
    if (request.url === "/v1/model/info") {
      infoReads++;
      if (mode === "partial") return json(403, { error: key });
      return json(200, { data: [
        { model_name: "fixture-chat", model_info: {
          display_name: "Fixture Chat", max_input_tokens: 131_072, max_output_tokens: 8_192,
          supports_reasoning: false, supports_function_calling: false, supports_vision: true,
        }, litellm_params: { api_key: key } },
        { model_name: "private-model", model_info: { max_input_tokens: 8_192 } },
      ] });
    }
    if (request.url === "/redirect-target") {
      redirectReads++;
      return json(200, { data: [] });
    }
    if (request.url === "/held/v1/models") {
      heldStarted.resolve();
      void releaseHeld.promise.then(() => json(200, { data: [{ id: "held-model" }] }));
      return;
    }
    assert.match(request.url ?? "", /^\/(?:variant-\d+\/)?v1\/models$/);
    listReads++;
    if (mode === "error") return json(500, { error: { message: key } });
    if (mode === "timeout") {
      response.writeHead(200, { "Content-Type": "application/json" });
      response.write('{"data":[');
      return;
    }
    if (mode === "redirect") {
      response.writeHead(307, { Location: "/redirect-target" });
      return response.end();
    }
    if (mode === "oversized") {
      response.writeHead(200, { "Content-Type": "application/json", "Content-Encoding": "gzip" });
      return response.end(gzipSync(JSON.stringify({ data: [], padding: "x".repeat(2_000_000) })));
    }
    if (mode === "many") {
      return json(200, { data: Array.from({ length: 501 }, (_, index) => ({ id: `fixture-${index}` })) });
    }
    return json(200, { data: [
      { id: "fixture-chat", name: "Fixture list name" },
      { id: "fixture-unknown" },
      { id: "fixture-safe", name: key },
      { id: key },
    ] });
  });
  fake.listen(0, "127.0.0.1");
  await once(fake, "listening");
  const address = fake.address();
  assert.ok(address && typeof address === "object");
  const port = address.port;
  const restoreNetwork = installLocalTestNetworkGuard([port]);
  const allowlist = process.env.FUSION_PROVIDER_HOST_ALLOWLIST;
  process.env.FUSION_PROVIDER_HOST_ALLOWLIST = `127.0.0.1:${port}`;
  const config = { kind: "litellm" as const, providerId: "fixture", modelId: "fixture-chat", baseUrl: `http://127.0.0.1:${port}/v1`, apiKey: key };
  try {
    const good = await getProviderModelCatalog("first-owner", config);
    assert.equal(good.online, true);
    assert.equal(good.stale, false);
    assert.ok(good.lastUpdated);
    assert.deepEqual(good.catalog, [
      { id: "fixture-chat", name: "Fixture Chat", contextWindow: 131_072, maxOutputTokens: 8_192, supportsReasoning: false, supportsFunctionCalling: false, supportsVision: true },
      { id: "fixture-unknown", name: "fixture-unknown", contextWindow: null, maxOutputTokens: null, supportsReasoning: null, supportsFunctionCalling: null, supportsVision: null },
      { id: "fixture-safe", name: "fixture-safe", contextWindow: null, maxOutputTokens: null, supportsReasoning: null, supportsFunctionCalling: null, supportsVision: null },
    ]);
    const switched = await getProviderModelCatalog("first-owner", { ...config, modelId: "fixture-unknown" });
    assert.deepEqual(switched, good);
    assert.deepEqual([listReads, infoReads], [1, 1]);

    mode = "error";
    const failed = await getProviderModelCatalog("first-owner", config, { force: true });
    assert.equal(failed.stale, true);
    assert.equal(failed.online, false);
    assert.equal(failed.lastUpdated, good.lastUpdated);
    assert.deepEqual(failed.catalog, good.catalog);
    assert.equal(failed.statusCode, 500);
    assert.ok(!JSON.stringify(failed).includes(key));
    const isolated = await getProviderModelCatalog("second-owner", config);
    assert.equal(isolated.lastUpdated, null);
    assert.deepEqual(isolated.catalog, []);

    mode = "partial";
    const partial = await getProviderModelCatalog("first-owner", config, { force: true });
    assert.equal(partial.online, true);
    assert.equal(partial.stale, true);
    assert.equal(partial.lastUpdated, good.lastUpdated);
    assert.deepEqual(partial.catalog, good.catalog);

    const compatible = { ...config, kind: "custom" as const };
    mode = "timeout";
    const started = performance.now();
    const timeout = await getProviderModelCatalog("timeout", compatible);
    assert.equal(timeout.online, false);
    assert.equal(timeout.reason, "network");
    assert.match(timeout.message ?? "", /5 seconds/);
    assert.ok(performance.now() - started < 6_500);

    for (const failure of ["redirect", "oversized"]) {
      mode = failure;
      const blocked = await getProviderModelCatalog(failure, compatible);
      assert.equal(blocked.online, false);
      assert.equal(blocked.catalog.length, 0);
      assert.ok(!JSON.stringify(blocked).includes(key));
    }
    assert.equal(redirectReads, 0);
    mode = "good";
    await getProviderModelCatalog("background", compatible);
    const beforeRefresh = listReads;
    const clock = Date.now();
    const timer = t.mock.method(Date, "now", () => clock + 181_000);
    try {
      const stale = await getProviderModelCatalog("background", compatible);
      assert.equal(stale.stale, true);
      assert.equal(stale.catalog.length, 3);
      const refreshed = await getProviderModelCatalog("background", compatible, { force: true });
      assert.equal(refreshed.stale, false);
      assert.equal(listReads, beforeRefresh + 1);
    } finally {
      timer.mock.restore();
    }

    const held = getProviderModelCatalog("concurrent-owner", { ...compatible, baseUrl: config.baseUrl.replace("/v1", "/held/v1") });
    await heldStarted.promise;
    const anotherOwner = await getProviderModelCatalog("independent-owner", compatible);
    assert.equal(anotherOwner.online, true);
    const busy = await getProviderModelCatalog("concurrent-owner", compatible);
    assert.equal(busy.reason, "busy");
    releaseHeld.resolve();
    assert.equal((await held).online, true);
    assert.equal((await getProviderModelCatalog("concurrent-owner", compatible)).online, true);

    // A new configuration reuses this owner's cache space.
    for (let index = 0; index < 8; index++) {
      const baseUrl = config.baseUrl.replace("/v1", `/variant-${index}/v1`);
      await getProviderModelCatalog("concurrent-owner", { ...compatible, baseUrl });
    }
    const beforeOwnRead = listReads;
    await getProviderModelCatalog("concurrent-owner", compatible);
    assert.equal(listReads, beforeOwnRead + 1);
    await getProviderModelCatalog("independent-owner", compatible);
    assert.equal(listReads, beforeOwnRead + 1);

    mode = "many";
    const capped = await getProviderModelCatalog("many", compatible);
    assert.equal(capped.catalog.length, 500);
    const beforeBlocked = listReads;
    await assert.rejects(getProviderModelCatalog("blocked", { ...compatible, baseUrl: "http://127.0.0.2:1/v1" }), /not allowed/);
    await assert.rejects(getProviderModelCatalog("blocked", { ...compatible, baseUrl: config.baseUrl + "?unsafe=1" }), /query|fragment/);
    assert.equal(listReads, beforeBlocked);
  } finally {
    if (allowlist === undefined) delete process.env.FUSION_PROVIDER_HOST_ALLOWLIST;
    else process.env.FUSION_PROVIDER_HOST_ALLOWLIST = allowlist;
    releaseHeld.resolve();
    fake.closeAllConnections();
    await new Promise<void>((resolve) => fake.close(() => resolve()));
    restoreNetwork();
  }
});
