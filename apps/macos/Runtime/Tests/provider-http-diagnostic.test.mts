import { omitOllamaStatusRoute } from "./support/ollama-status-fixture.ts";
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { AuthenticatedCliChild } from "./support/cli-endurance";

const repositoryRoot = fileURLToPath(new URL("../../../..", import.meta.url));
const cliPath = process.env.FUSION_TEST_NATIVE_CLI_BUNDLE ?? fileURLToPath(new URL("../cli.ts", import.meta.url));
const loaderPath = fileURLToPath(new URL("../../../../scripts/register-ts-test-loader.mjs", import.meta.url));
const credential = "FIXTURE_PRIVATE_PROVIDER_KEY_311";
const privateBody = "FIXTURE_PRIVATE_PROVIDER_BODY_311";

test("authenticated runtime failures expose only safe HTTP and provider codes", { timeout: 20_000 }, async context => {
  const cases = [
    { status: 401, code: "authentication_error", type: "authentication_error", diagnostic: "provider-authentication", providerCode: "authentication_error" },
    { status: 403, code: "authentication_error", type: "authentication_error", diagnostic: "provider-authentication", providerCode: "authentication_error" },
    { status: 404, code: "model_not_found", type: "invalid_request_error", diagnostic: "provider-model-unavailable", providerCode: "model_not_found" },
    { status: 400, code: "invalid_request_error", type: "invalid_request_error", diagnostic: "provider-request-rejected", providerCode: "invalid_request_error" },
    { status: 413, code: "context_length_exceeded", type: "invalid_request_error", diagnostic: "provider-context-exceeded", providerCode: "context_length_exceeded" },
    { status: 429, code: "rate_limit_exceeded", type: "rate_limit_exceeded", diagnostic: "provider-rate-limited", providerCode: "rate_limit_exceeded" },
    { status: 500, code: "internal_server_error", type: "server_error", diagnostic: "provider-unavailable", providerCode: "internal_server_error" },
    { status: 503, code: "503", type: null, diagnostic: "provider-unavailable", providerCode: "503" },
    { status: 500, code: "unrecognized_private_code", type: "unrecognized_private_type", diagnostic: "provider-unavailable", providerCode: undefined },
  ] as const;
  let attempts = 0;
  const server = createServer((request, response) => {
    const fixture = cases[attempts++];
    assert(fixture, "unexpected provider request");
    assert.equal(request.headers.authorization, `Bearer ${credential}`);
    request.resume();
    request.on("end", () => {
      response.writeHead(fixture.status, { "content-type": "application/json",
        ...(fixture.status === 429 ? { "retry-after": "120" } : {}) });
      response.end(JSON.stringify({ error: { code: fixture.code, type: fixture.type,
        message: `Private provider response: ${privateBody} ${credential}` } }));
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(async () => {
    server.closeAllConnections();
    await new Promise<void>((resolve, reject) => server.close(error => error ? reject(error) : resolve()));
  });
  const address = server.address();
  assert(address && typeof address === "object");
  const child = await AuthenticatedCliChild.spawn({ repositoryRoot, cliPath, loaderPath });
  let joined = false;
  context.after(async () => { if (!joined) await child.terminateAndJoin(); });

  for (const [index, fixture] of cases.entries()) {
    const requestId = `http_diagnostic_${index}`;
    const { terminal, deltas } = await child.sendGenerate(requestId, "Reply briefly.",
      `http://127.0.0.1:${address.port}/v1`, credential);
    assert.equal(terminal.type, "failure");
    assert.equal(terminal.requestId, requestId);
    assert.equal(terminal.code, fixture.diagnostic);
    assert.equal(terminal.httpStatus, fixture.status);
    assert.equal(terminal.providerOutputObserved, false, "74W: rejected cold request has no provider output");
    assert.equal(terminal.providerCode, fixture.providerCode);
    assert.equal(terminal.retryAfterSeconds, fixture.status === 429 ? 120 : undefined);
    assert.deepEqual(deltas, []);
    const serialized = JSON.stringify(terminal);
    assert.equal(serialized.includes(privateBody), false);
    assert.equal(serialized.includes(credential), false);
    assert.equal(serialized.includes("unrecognized_private"), false);
    assert.equal("body" in terminal, false);
    assert.equal("content" in terminal, false);
  }
  assert.equal(attempts, cases.length);
  const exit = await child.join();
  joined = true;
  assert.equal(exit.code, 0);
  assert.equal(exit.stderr.includes(credential), false);
  assert.equal(exit.stderr.includes(privateBody), false);
  assert.equal(exit.stderr.includes("Authorization"), false);
  assert.equal(exit.stderr, "");
});

test("production CLI keeps six provider rows and eight failures out of stderr", { timeout: 60_000 }, async context => {
  const rows = [
    { kind: "ollama", endpoint: undefined },
    { kind: "llamacpp", endpoint: undefined },
    { kind: "litellm", endpoint: undefined },
    { kind: "openai", endpoint: "https://api.openai.com/v1" },
    { kind: "openrouter", endpoint: "https://openrouter.ai/api/v1" },
    { kind: "custom", endpoint: undefined },
  ] as const;
  const failures = [
    { name: "401", status: 401, code: "authentication_error", expected: "provider-authentication" },
    { name: "403", status: 403, code: "authentication_error", expected: "provider-authentication" },
    { name: "429", status: 429, code: "rate_limit_exceeded", expected: "provider-rate-limited" },
    { name: "unknown-model", status: 404, code: "model_not_found", expected: "provider-model-unavailable" },
    { name: "context-too-long", status: 413, code: "context_length_exceeded", expected: "provider-context-exceeded" },
    { name: "tools-unsupported", status: 400, code: "tools_not_supported", expected: "provider-tool-schema-rejected", param: "tools" },
    { name: "connection-drop", expected: "provider-stream-disconnected" },
    { name: "malformed-stream", expected: "provider-response-invalid" },
  ] as const;
  let attempts = 0;
  const server = createServer((request, response) => {
    if (omitOllamaStatusRoute(request, response)) return;
    const row = rows[Math.floor(attempts / failures.length)];
    const failure = failures[attempts % failures.length];
    attempts++;
    assert(row && failure, "unexpected provider request");
    assert.ok(["/v1/chat/completions", "/api/chat"].includes(request.url ?? ""), String(request.url));
    assert.equal(request.headers.authorization, `Bearer ${credential}`);
    request.resume();
    request.on("end", () => {
      if (failure.name === "connection-drop") {
        response.writeHead(200, { "content-type": "text/event-stream" });
        response.write(`data: ${JSON.stringify({ id: "partial", object: "chat.completion.chunk", created: 1,
          model: "fixture-model", choices: [{ index: 0, delta: { content: "Partial before drop" }, finish_reason: null }] })}\n\n`);
        setTimeout(() => response.destroy(), 20);
      } else if (failure.name === "malformed-stream") {
        response.writeHead(200, { "content-type": "text/event-stream" });
        response.end(`data: {malformed ${privateBody} Authorization: Bearer ${credential}}\n\n`);
      } else {
        response.writeHead(failure.status, { "content-type": "application/json",
          ...(failure.status === 429 ? { "retry-after": "120" } : {}) });
        response.end(JSON.stringify({ error: { code: failure.code,
          ...("param" in failure ? { param: failure.param } : {}),
          message: `Private provider response: ${privateBody} Authorization: Bearer ${credential}` } }));
      }
    });
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  context.after(async () => {
    server.closeAllConnections();
    await new Promise<void>((resolve, reject) => server.close(error => error ? reject(error) : resolve()));
  });
  const address = server.address();
  assert(address && typeof address === "object");
  const baseUrl = `http://127.0.0.1:${address.port}/v1`;
  const preloadPath = fileURLToPath(new URL("./support/hosted-loopback-preload.mjs", import.meta.url));
  const child = await AuthenticatedCliChild.spawn({ repositoryRoot, cliPath, loaderPath,
    preloadPath, fixturePort: address.port });
  let joined = false;
  context.after(async () => { if (!joined) await child.terminateAndJoin(); });

  const forged = await child.sendGenerate("forged_transport", "Reply briefly.", rows[3].endpoint,
    credential, 5000, "openai", { transport: { url: baseUrl } });
  assert.equal(forged.terminal.type, "failure");
  assert.equal(forged.terminal.code, "invalid-request");
  assert.equal(attempts, 0, "transport-shaped IPC must not reach the fixture");

  for (const row of rows) {
    for (const failure of failures) {
      const requestId = `diag_${row.kind}_${failure.name.replaceAll("-", "_")}`;
      const { terminal, deltas } = await child.sendGenerate(requestId, "Reply briefly.",
        row.endpoint ?? baseUrl, credential, 5000, row.kind);
      assert.equal(terminal.type, "failure", requestId);
      assert.equal(terminal.requestId, requestId);
      assert.equal(terminal.code, failure.expected, requestId);
      if ("status" in failure) assert.equal(terminal.httpStatus, failure.status, requestId);
      if (failure.name === "429") assert.equal(terminal.retryAfterSeconds, 120, requestId);
      if (failure.name === "connection-drop") {
        assert.deepEqual(deltas, ["Partial before drop"]);
        assert.equal(terminal.providerOutputObserved, true);
      }
      else assert.deepEqual(deltas, [], requestId);
      const decoded = JSON.stringify(terminal);
      for (const secret of [credential, `Bearer ${credential}`, privateBody, "authorization"]) {
        assert.equal(decoded.toLowerCase().includes(secret.toLowerCase()), false, `${requestId} decoded failure exposed ${secret === credential ? "key" : "private data"}`);
        assert.equal(child.stderr.toLowerCase().includes(secret.toLowerCase()), false, `${requestId} stderr exposed private data`);
      }
      assert.equal("body" in terminal, false, requestId);
      assert.equal("content" in terminal, false, requestId);
    }
  }
  assert.equal(attempts, rows.length * failures.length);
  const exit = await child.join();
  joined = true;
  assert.equal(exit.code, 0);
  assert.equal(exit.stderr, "");
});
